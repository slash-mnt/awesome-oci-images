#!/bin/sh
# Static kubectl from the latest patch release of KUBECTL_SERIES.
set -eu
: "${KUBECTL_SERIES:?}" "${OUT:?}"
REPO=https://github.com/kubernetes/kubernetes.git

TAG=$(git ls-remote --tags --refs --sort=-v:refname "${REPO}" "v${KUBECTL_SERIES}.*" \
  | sed 's#.*refs/tags/##' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n1)
[ -n "${TAG}" ] || { echo "No Kubernetes release for ${KUBECTL_SERIES}" >&2; exit 1; }
echo "Building kubectl ${TAG}"

git -c advice.detachedHead=false clone -q --depth 1 --branch "${TAG}" "${REPO}" kubernetes
cd kubernetes

# Latest fixes of dependencies that often carry CVEs (go.work workspace).
for mod in ${GO_UPGRADES:-}; do go get "${mod}@latest"; done
go work sync
go work vendor

VERSION_FLAGS=""
for pkg in k8s.io/client-go/pkg/version k8s.io/component-base/version; do
  VERSION_FLAGS="${VERSION_FLAGS} -X ${pkg}.gitVersion=${TAG} -X ${pkg}.gitCommit=$(git rev-parse HEAD)"
  VERSION_FLAGS="${VERSION_FLAGS} -X ${pkg}.gitTreeState=clean"
  VERSION_FLAGS="${VERSION_FLAGS} -X ${pkg}.gitMajor=${KUBECTL_SERIES%%.*} -X ${pkg}.gitMinor=${KUBECTL_SERIES#*.}"
done

CGO_ENABLED=0 go build -trimpath -ldflags "-s -w ${VERSION_FLAGS}" \
  -o "${OUT}" ./cmd/kubectl
