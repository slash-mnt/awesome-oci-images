#!/bin/sh
# Static skopeo without gpgme, from the latest patch release of SKOPEO_SERIES.
set -eu
: "${SKOPEO_SERIES:?}" "${OUT:?}"
REPO=https://github.com/containers/skopeo.git

TAG=$(git ls-remote --tags --refs --sort=-v:refname "${REPO}" "v${SKOPEO_SERIES}.*" \
  | sed 's#.*refs/tags/##' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -n1)
[ -n "${TAG}" ] || { echo "No skopeo release for ${SKOPEO_SERIES}" >&2; exit 1; }
echo "Building skopeo ${TAG}"

git -c advice.detachedHead=false clone -q --depth 1 --branch "${TAG}" "${REPO}" skopeo
cd skopeo

# Latest fixes of dependencies that often carry CVEs.
for mod in ${GO_UPGRADES:-}; do go get "${mod}@latest"; done
go mod tidy
go mod vendor

CGO_ENABLED=0 go build -mod=vendor -trimpath -ldflags "-s -w" \
  -tags "exclude_graphdriver_btrfs containers_image_openpgp" \
  -o "${OUT}" ./cmd/skopeo
