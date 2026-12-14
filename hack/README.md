# 自动发布流水线（fork 私有）

上游 `vexxhost/capo-image-elements` 只到「构建并发 GitHub release」为止，
且版本靠 bump PR 等人合并。本目录是 fork 侧新增的一层，把链路补成
**发现 → 构建 → 验证 → 推 Glance → 真集群门禁 → 发布**，全程无人工。

**本目录全部是新增文件，没有改动任何上游文件**，因此从上游 merge 永远不会冲突。
`ci.yaml` 原样保留，仍是上游那套 PR 门禁。

## 为什么不用 GitHub API 取版本

```bash
# ❌ 会静默给出错误答案
curl -s .../kubernetes/kubernetes/releases/latest | jq -r .tag_name
```

`/releases/latest` 按 **tag 的 `created_at`** 排序，不是 semver。Kubernetes
每个补丁日同时为所有受支持分支发版（例：2026-08-20 同天发了 `v1.36.4`、
`v1.35.8`、`v1.34.11`），只要老 minor 的 tag 建得晚一点，这个接口就返回老
minor。它不报错，就是错。

权威指针由 Kubernetes 自己发布：

| URL | 含义 |
|---|---|
| `dl.k8s.io/release/stable.txt` | 全局最新稳定版 |
| `dl.k8s.io/release/stable-1.36.txt` | 该 minor 的最新补丁 |
| `dl.k8s.io/release/latest.txt` | 含 alpha/rc，**不要用** |

「哪些 minor 还在维护」则来自 `endoflife.date`——这也是上游 `hack/bump/`
在用的源，区别只是我们在运行时查，不生成 PR。

上游"仍在维护"比我们提供的宽：这套云从 **1.36 起步**（平台集群是 1.36，Cilium
还不支持 1.37；1.37 提前构建备用），更早的 minor 不出镜像也不出集群模板。
`discover.sh` 用 `K8S_MIN_MINOR`（默认 `1.36`，手动触发可用 `min_k8s` 覆盖）把
endoflife.date 返回的老 minor 扣掉；`K8S_LIST` 显式指定的版本不受此限。以后再
淘汰一个系列就抬这个值。

## 脚本

| 脚本 | 职责 |
|---|---|
| `discover.sh` | 运行时算出构建矩阵：维护中的 minor × OS × 架构，扣掉已发布的组合。输出 GitHub matrix JSON。OS 列表在脚本顶部 `OS_LIST`：Debian 13、Ubuntu 24.04/26.04、Rocky 9/10、AlmaLinux 9/10 |
| `verify-image.sh` | loop 挂载刚构建的 raw，**从文件系统里读回**二进制是否存在、kubelet 版本是否真等于声称的版本、containerd 是否 `SystemdCgroup = true`，写 manifest |
| `glance/push.sh` | 按 manifest 打属性传 Glance，`copy-image` 路由进 RBD store 并轮询确认。**传上去是 private** |
| `glance/retire.sh` | 门禁成功（或 `SKIP_GATE` 跳过）后才删掉 `push.sh` 上传前记在 `old-image-ids.txt` 里的同名旧镜像；还有 CoW 克隆删不掉的改名为 `<名字>-superseded-<时间>`。门禁失败或云跑不了门禁时旧镜像原样保留（2026-10-14 RabbitMQ 故障期间，旧流程在门禁前就删了旧镜像，debian-13-v1.36.5 的公开镜像因此消失，只剩一张没验过的 private 新镜像） |
| `gate.sh` | 用该镜像在一张无路由的临时网络上开**一台** VM，user-data 里 `kubeadm init`（`imagePullPolicy: Never`）、去污点、等节点 Ready、用节点自己配置的 sandbox 镜像**按每个运行时 handler 各跑一个 Pod**（先跑默认 handler 并用 `crun state` 确认它真的是 crun，再把 containerd 里注册的 gvisor/kata* 逐个跑到 Ready，一次一个，免得小 flavor 同时起几个 2 GB 的 guest），结果经串口 `GATE_RESULT` 回报。运行时每次构建都取上游最新稳定版，所以"新版在这里起不起得来"只能在这里拦住，不能留给租户；核对 kubelet 版本，通过才 `--public` 并发布集群模板；无论成败都拆干净。退出码 0=镜像好、1=镜像坏、2=云跑不了这个测试。**user-data 实际是经计算节点上的 OVN 元数据服务送达的**（虽然请求了 config drive、Nova 也挂了 IDE 光驱，但 UEFI 客户机里看不见它，cloud-init 落到 `DataSourceOpenStackLocal`）——所以某台计算节点元数据命名空间坏了时，VM 会以 `DataSourceNone` 跑完、测试根本没开始；gate 见到这行按退出码 2 处理，不判镜像。2026-09-11 就有五张 1.36.4 镜像这样被误判（全落在被 OVS 劫持的 kvm-worker4 上），本地重跑 gate 全过 |

## 大文件不过墙

一个成品镜像 3.3 GB。**实测数据中心与 GitHub 之间约 0.6 MB/s —— 单个镜像
25 分钟**，比构建本身还久；整个矩阵下来比其余所有环节加起来都贵。所以镜像
根本不跨这条边界：**构建、传 Glance、开机验证全在同一个 job、同一台 runner 上
完成**，镜像从生成到使用都在数据中心内。

跨出去的只有 manifest 和 sha256，几百字节。

## 为什么是"一个 job 全包"而不是拆开

RaaS 的 runner 是**一次性**的：一个 job 一台全新 VM，跑完即销毁。所以
job 之间没有可用的本地磁盘交接，缓存也留不住。

而**构建只要约 4 分钟**（实测 3m43s）。原本想用缓存避免的"重跑要从头再来"，
在传输被消掉之后只剩这 4 分钟——比任何跨 job 交接机制都便宜。

```
discover ──→ build ×N  (RaaS runner,每个矩阵项一台新 VM)
              │  构建 → 挂载验证 → 传 Glance → 开机门禁
              │  upload-artifact: 只有 manifest + sha256
              ↓
           release  (单个 job,非矩阵,ubuntu-latest)
              download-artifact(全部) → 按 k8s 版本分组 → 建/更新 Release
```

**矩阵各跑各的机器，怎么发 Release？** 这是 Actions 的标准解法：矩阵各自
`upload-artifact`，再由一个**非矩阵**的汇总 job 全部下载后统一发布。好处是
多台 runner 不会竞争创建同一个 tag，也不需要 `max-parallel: 1` 来回避竞态。
因为传的只是元数据，这个汇总 job 跑在 GitHub 托管 runner 上就行。

## runner 不需要任何改造

GitHub 官方 runner 镜像（RaaS 用的就是它）已经满足 dib 的全部要求：免密
sudo、loop device、`bindep.txt` 里那两个包（`debootstrap`、`qemu-utils`）由
workflow 自己 `apt-get` 装。

唯一缺的是 OpenStack 客户端，**装在 job 里的临时 venv**，不动机器：

```yaml
python3 -m venv "$RUNNER_TEMP/osc"
"$RUNNER_TEMP/osc/bin/pip" -q install python-openstackclient python-magnumclient
echo "$RUNNER_TEMP/osc/bin" >> "$GITHUB_PATH"
```

⚠️ arm64 没有自建 runner（本地没有 arm64 硬件），走 GitHub 的 `ubuntu-24.04-arm`，
**只发 Release 不进 Glance** —— 没有 arm64 计算节点，传上去也开不起来。

## 两个上传都是可选的

- 手动触发勾 `release=true` / `glance=true`
- 仓库变量 `RELEASE_ENABLED=true` / `GLANCE_ENABLED=true` 让定时任务也带上

## "已构建"由谁记录

Release 变成可选之后，就不能只靠它了。`discover.sh` 认三处：

1. **Glance 里有没有这个镜像**（`inventory` job 在数据中心内列出来交给它）——
   对要进 Glance 的组合这是**唯一判据**：在就跳过，不在就构建，Release 怎么说都不算。
   两个方向的漂移都靠它治：Release 记着但 Glance 里被手删了 → 重建；Glance 里有但
   从没发过 Release（`RELEASE_ENABLED` 一直没开、runner 又是一次性 VM 没缓存）→ 跳过。
   后者曾让每晚把整个矩阵重建、重门禁、重推一遍。
2. **本地缓存** `$IMAGE_CACHE/<name>.manifest.json`（常驻 runner 时才有意义）
3. **Release 资产** —— 跨机器、跨缓存清空仍然有效

2、3 只在拿不到 Glance 答案时（inventory 跳过、API 不通）或对不进 Glance 的
arm64 组合起作用。判据是 **manifest 名**而不是 `.raw.gz`（Release 里已经没有
镜像本体了）。它回答的只是"这个组合构建过没有"，不是"这个镜像好不好"，所以
prerelease 也算数。要重新构建一个已有的组合，用 `force=true`。

`prerelease` 标记承载的是**门禁有没有用这个镜像启动过节点**。汇总 job 只在
该版本的**每一个** manifest 都 `boot_verified: true` 时才转正 —— 一个含 arm64
的版本因此会一直是 prerelease，这是诚实的状态。

## 三条不肯让步的判据

**① 构建完成不等于构建正确。** `verify-image.sh` 的每一条断言都是把镜像挂起来
读出来的，不是复述构建时传进去的变量。装错 kubelet 的镜像不能自称正确。

**② 没验过的镜像不冒充验过的。** 门禁没跑或没过，镜像就停在 `private` +
`boot_verified=false`。本集群没有 arm64 计算节点，所以 arm64 镜像**必然**走
这条路——记录能力收窄，而不是假装通过。要放开，先有 arm64 compute。

**③ 必须是 raw，必须进 RBD store。** Cinder 只能 CoW 克隆与自己同一个 Ceph
集群里的 raw 镜像。落进别的 store 或存成 qcow2，每开一个节点都要全量拷贝一遍
——这条流水线存在的意义就是省掉它。所以 `push.sh` 在 `IMAGE_STORE` 为空时会
显式告警。

## 部署前置（一次性）

1. **自建 runner**：GitHub 托管 runner 到不了私网 Keystone/Glance。仓库变量
   `GLANCE_RUNNER` 填 ARC scale set 的标签。注意个人账号下 **1 个 scale set
   只能绑 1 个 repo**，现有的 `kubebrain` 绑的是别的仓库，需要新建一个。
2. **Secrets**：`OS_AUTH_URL` `OS_PROJECT_NAME` `OS_PROJECT_DOMAIN_NAME`
   `OS_USERNAME` `OS_USER_DOMAIN_NAME` `OS_PASSWORD` `OS_REGION_NAME`。
   该用户要能建 Magnum 集群、传公共镜像、建集群模板。
3. **仓库变量**（都有默认值）：`GLANCE_IMAGE_STORE`（默认 `rbd`）、
   `GATE_FLAVOR`（默认 `magnum-medium`）、`GATE_DNS`（默认 `192.168.4.254`）。
   **生产设的是 `GATE_FLAVOR=magnum-gate-kvm`**（2026-10-15）：admin 项目私有，2 核/4G/40G，
   带 `trait:CUSTOM_NESTED_VIRT=required`（只有 kvm-worker4/5 两台物理机有）。门禁要跑 kata 的 Pod，
   kata 每个 Pod 是一台轻量虚拟机，需要门禁 VM 里能用 KVM；kvm-worker1–3 本身是虚拟机，落在上面
   kata 就成了第三层虚拟化，Pod 起不来。2026-10-14 那轮 ubuntu 22.04/24.04/26.04 三张门禁失败的
   VM 正好分别落在 kvm-worker3/2/1，历史上所有通过的门禁 VM 都在 kvm-worker4/5。
4. **flavor 必须存在**且带 `trait:CUSTOM_INCUS_SYSTEM_CONTAINER=forbidden`
   ——否则节点可能调度到 incus 计算节点，QCOW2/RAW 镜像在那里会
   `pylxd Image alias not found` 直接 ERROR。
5. **arm64 构建**用 GitHub 托管的 `ubuntu-24.04-arm`，私有仓库按分钟计费。
   不想要就把 `ARCH_LIST` 设成 `amd64`。

## 手动跑一次

```bash
./hack/discover.sh                      # 只看矩阵，不构建
FORCE=true ./hack/discover.sh           # 忽略已发布

# 构建（需要 root + loop device，不能在普通容器里）
export ELEMENTS_PATH=$PWD/elements DIB_RELEASE=noble DIB_KUBERNETES_VERSION=1.37.0
export DIB_CLOUD_INIT_GROWPART_DEVICES='["/"]' DIB_SKIP_BASE_PACKAGE_INSTALL=1
uv run disk-image-create -t raw -o ubuntu-24.04-v1.37.0-amd64 \
    vm ubuntu-minimal block-device-kubernetes kubernetes

sudo ./hack/verify-image.sh ubuntu-24.04-v1.37.0-amd64.raw \
    ubuntu-24.04-v1.37.0-amd64.manifest.json ubuntu 24.04 1.37.0 amd64

source /etc/openstack/admin-openrc
IMAGE_STORE=rbd ./hack/glance/push.sh ubuntu-24.04-v1.37.0-amd64.raw \
    ubuntu-24.04-v1.37.0-amd64.manifest.json
./hack/gate.sh "$(cat image-id.txt)" ubuntu-24.04-v1.37.0-amd64.manifest.json \
  && ./hack/glance/retire.sh "$(cat image-id.txt)" old-image-ids.txt
```

`GATE_KEEP=true` 会在门禁结束后把 VM 和临时网络留着供排查。门禁在流水线外也能单独重跑：
manifest 只需要 `k8s_version`/`arch`/`os_name`/`os_version` 四个字段，`GITHUB_RUN_ID` 不设时用时间戳做后缀，
所以几张镜像可以并行各跑一份（2026-09-11 五张 1.36.4 镜像就是这样在 control1 上补验通过的）。

## 发行版矩阵与加新发行版要动的地方

当前 `OS_LIST`（`discover.sh`）：Debian 13 trixie · Ubuntu 24.04 noble /
26.04 resolute · Rocky Linux 9 / 10 · AlmaLinux 9 / 10。`ci.yaml` 只跑其中几个，
那是上游的 PR 门禁，不必跟。

Ubuntu 22.04 从 2026-12-15 起不再提供：默认内核 5.15 不支持 NFS 的 `xprtsec` 挂载选项，
多节点共享卷（RWX）挂不上。合并上游时不要把它加回来。

一个发行版能不能进矩阵由四道闸决定，加新发行版就是把这四处都过一遍：

1. **Magnum 按 `os_distro` 精确匹配 driver**。镜像的 `os_distro` 必须逐字等于
   magnum-cluster-api 某个 driver 的 `provides.os`（`ubuntu`/`debian`/`rockylinux`/
   `almalinux`）。`push.sh` 直接用 `os_name` 当 `os_distro`，所以 `OS_LIST` 里的第一段
   必须按 driver 的拼法写。曾经把 Rocky 写成 `rocky`，模板创建静默失败了四天——门禁
   是直接开机跑 kubeadm 的，不经过 Magnum，发现不了这种错。
2. **元素只认 apt 和 dnf**。EL 系用 `NODE_OS_FAMILY=redhat`
   （`elements/kubernetes/environment.d/50-os-family.bash`）统一处理，
   `package-installs.yaml` 的 `when:` 只能比较一个变量、YAML 键不能重复，
   所以不要再按发行版名逐个写 `when:`。
3. **EL10 没有 legacy 防火墙包**：EPEL 10 不再提供 `ebtables-legacy`/`iptables-legacy`，
   `kubelet`/`cni-plugins` 的 `pkg-map` 对 rocky/almalinux 10 单独映射到 `iptables-nft`、
   跳过 ebtables。
4. **DIB 基础元素与 runner 工具链**。Ubuntu 新版本要 runner 的 debootstrap 认识那个
   代号；noble 的 debootstrap 不认识 resolute，`publish.yaml` 在构建前补一个
   `scripts/<release> -> gutsy` 的符号链接。EL 的 elrepo 内核按 `DIB_RELEASE` 选
   `el9`/`el10`。EL 基底由 podman 从容器镜像导出：RaaS runner 是服务不是登录会话，
   rootless podman 找不到 systemd 用户会话、crun 报 "sd-bus call: Interactive
   authentication required"，所以 `publish.yaml` 设 `DIB_CONTAINERFILE_PODMAN_ROOT=1`
   走 `sudo podman`。Rocky 9 以前能过只是因为 Actions cache 里有基底 tarball，没真跑 podman。
