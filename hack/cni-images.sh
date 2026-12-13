#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
#
# Resolve the CNI images to preload.
#
#   hack/cni-images.sh
#
# Emits DIB_CNI_IMAGES=<references separated by spaces>.
#
# Unlike hack/versions.sh this does not look for the newest release. What a
# node asks for is decided by the manifests in the Cluster API driver for
# Magnum, so a newer image in the node image would only take up space while the
# node still pulls the other one. The driver keeps the list, and its tests
# compare the list with the manifests it renders.
#
# Environment:
#   MAGNUM_CLUSTER_API_REPO   owner/repo (default fivetime/magnum-cluster-api)
#   MAGNUM_CLUSTER_API_REF    branch or tag (default main)

set -Eeuo pipefail

REPO=${MAGNUM_CLUSTER_API_REPO:-fivetime/magnum-cluster-api}
REF=${MAGNUM_CLUSTER_API_REF:-main}
URL="https://raw.githubusercontent.com/${REPO}/${REF}/magnum_cluster_api/manifests/cni-images.txt"

die() { printf '[cni-images] %s\n' "$*" >&2; exit 1; }

list=$(curl -fsSL --retry 5 --retry-all-errors "$URL") || die "cannot read ${URL}"
[[ -n "$list" ]] || die "empty list: ${URL}"
while read -r image; do
    # host/path:tag, optionally with a digest. Nothing else may get into
    # $GITHUB_ENV or the build.
    [[ "$image" =~ ^[a-z0-9.-]+/[a-z0-9./_-]+:[A-Za-z0-9._-]+(@sha256:[0-9a-f]{64})?$ ]] ||
        die "not an image reference: ${image}"
done <<<"$list"
for plugin in calico/node cilium/cilium; do
    grep -q "/${plugin}:" <<<"$list" || die "no ${plugin} image in ${URL}"
done

line="DIB_CNI_IMAGES=$(paste -sd' ' <<<"$list")"
if [[ -n "${GITHUB_ENV:-}" ]]; then printf '%s\n' "$line" >>"$GITHUB_ENV"; fi
printf '%s\n' "$line"
