# cni-images

把 Calico 和 Cilium 的镜像预装进节点镜像，新节点不必先从镜像仓库拉取就能 Ready。

CNI 代理是节点启动时要拉的最大的镜像。仓库慢的时候，这一步用过几分钟，也超时过；
节点 NotReady 超过 5 分钟还会被健康检查替换。

## 版本从哪里来

`DIB_CNI_IMAGES` 是以空格分隔的镜像引用，由 `hack/cni-images.sh` 从驱动仓库的
`magnum_cluster_api/manifests/cni-images.txt` 读取。版本必须和驱动部署的完全一致：
预装一个更新的版本，节点照样会去拉驱动清单里写的那个。驱动的单元测试会拿这份
列表和实际渲染出的清单比对。

要换版本，先改驱动，再重建节点镜像。

没有预装 Hubble Relay 和 Hubble UI，它们默认不启用。

## 为什么用 crictl 拉

kubelet 通过 CRI 查镜像。引用带摘要时（Cilium 的清单就是这样），CRI 会去掉标签，
按 `仓库@摘要` 查找。用 `ctr` 按标签拉下来的镜像，节点会当作不存在。

## 校验

- 构建时：拉完后用 `crictl inspecti` 逐个按原引用查询，查不到就让构建失败；
  通过后才写 `/etc/cni-images.txt`。
- 验收时：`hack/gate.sh` 在启动起来的节点上再逐个查询一次。
- Glance 镜像属性 `calico_version` 和 `cilium_version` 记录预装的版本。
