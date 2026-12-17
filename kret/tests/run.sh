#!/usr/bin/env bash
# kret tests with mocked kubectl and wget.
# Usage: tests/run.sh [path/to/run.sh]
# Assertions are eval'd: single quotes are intended.
# shellcheck disable=SC2016,SC2034
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
KRET="${1:-${HERE}/../run.sh}"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# Inside the image: check it before mocking its tools.
if [[ "${KRET}" == /src/run.sh ]]; then
  bash "${HERE}/image.sh" "${KRET}" || { echo "Image checks failed."; exit 1; }
fi

export FIXTURES="${HERE}/fixtures"
export CALLS="${WORK}/calls"
export WEBHOOK_BODY="${WORK}/webhook"
mkdir -p "${WORK}/bin"

cat >"${WORK}/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
# get <res> --all-namespaces -l <label> -o json | delete <res> <name> [...]
case "$1" in
  get)
    file="${FIXTURES}/$2.json"
    [[ -f "${file}" ]] || { echo "error: the server doesn't have a resource type \"$2\"" >&2; exit 1; }
    jq --arg l "$5" '{items: [.items[] | select(.metadata.labels[$l] != null)]}' "${file}"
    ;;
  delete)
    echo "delete ${*:2}" >>"${CALLS}"
    [[ "$3" != "fail-me" ]] || { echo "error: forbidden" >&2; exit 1; }
    ;;
esac
EOF

cat >"${WORK}/bin/wget" <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  [[ "$1" == "--post-data" ]] && printf '%s' "$2" >"${WEBHOOK_BODY}"
  shift
done
EOF
chmod +x "${WORK}/bin/"*
export PATH="${WORK}/bin:${PATH}"

export KRET_NOW=1798761600 # 2027-01-01T00:00:00Z
export KRET_RESOURCES="namespaces,deployments,unknownthings"

FAILURES=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILURES=$((FAILURES + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

run() {
  rm -f "${CALLS}" "${WEBHOOK_BODY}"
  touch "${CALLS}"
  set +e
  OUT=$(env "$@" bash "${KRET}" 2>&1)
  RC=$?
  set -e
}

# Dry-run (default)
run
check "dry-run exits 0" '[[ ${RC} -eq 0 ]]'
check "dry-run deletes nothing" '[[ ! -s "${CALLS}" ]]'
check "ttl expired" 'grep -q "EXPIRED   team-a/deployments/preview-a" <<<"${OUT}"'
check "ttl active" 'grep -q "ACTIVE    team-a/deployments/preview-b" <<<"${OUT}"'
check "ttl-start extends ttl" 'grep -q "ACTIVE    team-a/deployments/extended (expires 2027-01-01T12:00:00Z" <<<"${OUT}"'
check "earliest of ttl and expires wins" 'grep -q "EXPIRED   team-b/deployments/both (expired 2026-12-31T00:00:00Z" <<<"${OUT}"'
check "invalid ttl reported" 'grep -q "INVALID   team-a/deployments/bad-ttl" <<<"${OUT}"'
check "invalid date reported" 'grep -q "INVALID   team-a/deployments/bad-date" <<<"${OUT}"'
check "protected namespace content" 'grep -q "PROTECTED kube-system/deployments/system" <<<"${OUT}"'
check "protected namespace object" 'grep -q "PROTECTED namespaces/default" <<<"${OUT}"'
check "namespace expired" 'grep -q "EXPIRED   namespaces/pr-42" <<<"${OUT}"'
check "unknown resource type is a warning" 'grep -q "WARN: cannot list unknownthings" <<<"${OUT}"'
check "unlabeled resource ignored" '! grep -q "unlabeled" <<<"${OUT}"'

# Deletion
run KRET_DRY_RUN=false
check "failed deletion exits 1" '[[ ${RC} -eq 1 ]]'
check "deletes namespaced resource" 'grep -qx "delete deployments preview-a --wait=false --namespace team-a" "${CALLS}"'
check "deletes cluster-scoped resource" 'grep -qx "delete namespaces pr-42 --wait=false" "${CALLS}"'
check "deletes exactly the expired resources" '[[ $(wc -l <"${CALLS}") -eq 4 ]]'
check "failure reported" 'grep -q "ERROR     team-b/deployments/fail-me" <<<"${OUT}"'

# Namespace filter
run KRET_NAMESPACES_ALL=false KRET_NAMESPACES="team-a"
check "filter keeps listed namespace" 'grep -q "team-a/deployments/preview-a" <<<"${OUT}"'
check "filter drops other namespaces" '! grep -q "team-b/" <<<"${OUT}" && ! grep -q "namespaces/pr-42" <<<"${OUT}"'

# Webhook
run KRET_WEBHOOK_URL=https://hooks.example.invalid/x
check "webhook payload is valid JSON" 'jq -e ".dry_run == true and (.expired | length) == 4 and (.text | startswith(\"kret: 4 expired (dry-run)\"))" "${WEBHOOK_BODY}" >/dev/null'

# Invalid configuration
run KRET_DRY_RUN=maybe
check "invalid boolean exits 2" '[[ ${RC} -eq 2 ]]'
run KRET_NAMESPACES_ALL=false
check "missing KRET_NAMESPACES exits 2" '[[ ${RC} -eq 2 ]]'
check "--help works" 'bash "${KRET}" --help | grep -q "Usage:"'

if [[ ${FAILURES} -gt 0 ]]; then
  echo "${FAILURES} test(s) failed. Last output:"
  echo "${OUT}"
  exit 1
fi
echo "All tests passed."
