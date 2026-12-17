#!/usr/bin/env bash
# Image checks, run by tests/run.sh inside the built image.
# Assertions are eval'd: single quotes are intended.
# shellcheck disable=SC2016,SC2034
set -uo pipefail

KRET="${1:-/src/run.sh}"
FAILURES=0
check() {
  if eval "$2" >/dev/null 2>&1; then echo "ok   - $1"; else echo "FAIL - $1"; FAILURES=$((FAILURES + 1)); fi
}

check "runs as UID 65532" '[[ "$(id -u):$(id -g)" == "65532:65532" ]]'
check "script not writable" '[[ ! -w "${KRET}" ]]'
check "image files not writable" '! touch /usr/local/bin/kubectl'
check "/tmp writable" 'f=$(mktemp) && rm -f "${f}"'
for tool in apk openssl curl; do
  check "no ${tool}" '! command -v '"${tool}"
done
check "kubectl works" 'kubectl version --client'
check "wget supports HTTPS" 'wget -q -O /dev/null https://github.com'

[[ ${FAILURES} -eq 0 ]]
