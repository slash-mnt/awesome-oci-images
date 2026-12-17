#!/usr/bin/env bash
# Smoke tests, run inside the built image by the CI.
# Usage: tests/run.sh [path/to/run.sh]
# Assertions are eval'd: single quotes are intended.
# shellcheck disable=SC2016,SC2034
set -uo pipefail

KRAR="${1:-/src/run.sh}"
FAILURES=0
check() {
  if eval "$2" >/dev/null 2>&1; then echo "ok   - $1"; else echo "FAIL - $1"; FAILURES=$((FAILURES + 1)); fi
}

# Hardening
check "runs as UID 65532" '[[ "$(id -u):$(id -g)" == "65532:65532" ]]'
check "script not writable" '[[ ! -w "${KRAR}" ]]'
check "image files not writable" '! touch /usr/local/bin/kubectl'
check "/tmp writable" 'f=$(mktemp) && rm -f "${f}"'
for tool in apk openssl curl gpg ssl_client; do
  check "no ${tool}" '! command -v '"${tool}"
done

# Tools
check "kubectl works" 'kubectl version --client'
check "skopeo works" 'skopeo --version'
check "jq works" '[[ "$(jq -n 1+1)" == 2 ]]'
check "busybox tools available" 'command -v awk date xargs tr head cat'
check "krar help" '"${KRAR}" --help | grep -q "Usage:"'
check "skopeo inspects a public image" \
  'skopeo inspect --retry-times 3 docker://docker.io/library/alpine:latest | jq -e ".Digest | startswith(\"sha256:\")"'

if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed."
  exit 1
fi
echo "All tests passed."
