#!/usr/bin/env bash
set -euo pipefail

log() {
  echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $*"
}

print_help() {
  cat <<EOF
Usage: $0 [options]

Description:
  kret deletes Kubernetes resources whose time to live has expired.
  Resources opt in with one of these labels (<domain> = KRET_LABEL_DOMAIN):

    <domain>/ttl=<duration>       Expires <duration> after creation.
                                  Units: s, m, h, d, w. Example: "72h", "7d".
    <domain>/expires=<YYYY-MM-DD> Expires on that date at 00:00 UTC.

  Optional annotation:

    <domain>/ttl-start=<RFC3339>  Start of the TTL instead of the creation time.
                                  Overwrite it to extend a resource's life.

  When both labels are set, the earliest expiration wins.

Options:
  -h, --help       Show this help.
  --dry-run        Only report expired resources (same as KRET_DRY_RUN=true).
  --no-dry-run     Delete expired resources (same as KRET_DRY_RUN=false).

Environment variables:

  KRET_RESOURCES
      Comma-separated resource types to check.
      Default: "${DEFAULT_RESOURCES}"

  KRET_LABEL_DOMAIN
      Label and annotation domain.
      Default: "kret.slash-mnt.com"

  KRET_NAMESPACES_ALL
      "true" to check all namespaces, "false" to restrict to KRET_NAMESPACES.
      With "false", cluster-scoped resources other than the listed
      Namespace objects are ignored.
      Default: "true"

  KRET_NAMESPACES
      Comma-separated namespaces checked when KRET_NAMESPACES_ALL is "false".

  KRET_PROTECTED_NAMESPACES
      Comma-separated namespaces never deleted, nor any resource inside them.
      Default: "${DEFAULT_PROTECTED}"

  KRET_DRY_RUN
      "true" to only report, "false" to delete.
      Default: "true"

  KRET_WEBHOOK_URL
      Optional URL receiving a JSON summary when resources expired
      (Slack-compatible "text" field).

Exit code:
  0 on success, 1 if a deletion failed, 2 on invalid configuration.
EOF
}

###############################################################################
# Configuration
###############################################################################

DEFAULT_RESOURCES="namespaces,deployments,statefulsets,daemonsets,services,ingresses,configmaps,secrets,persistentvolumeclaims,jobs,cronjobs"
DEFAULT_PROTECTED="default,kube-system,kube-public,kube-node-lease"

KRET_RESOURCES="${KRET_RESOURCES:-${DEFAULT_RESOURCES}}"
KRET_LABEL_DOMAIN="${KRET_LABEL_DOMAIN:-kret.slash-mnt.com}"
KRET_NAMESPACES_ALL="${KRET_NAMESPACES_ALL:-true}"
KRET_NAMESPACES="${KRET_NAMESPACES:-}"
KRET_PROTECTED_NAMESPACES="${KRET_PROTECTED_NAMESPACES-${DEFAULT_PROTECTED}}"
KRET_DRY_RUN="${KRET_DRY_RUN:-true}"
KRET_WEBHOOK_URL="${KRET_WEBHOOK_URL:-}"
# Current time as Unix epoch; for tests only.
KRET_NOW="${KRET_NOW:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) print_help; exit 0 ;;
    --dry-run) KRET_DRY_RUN=true ;;
    --no-dry-run) KRET_DRY_RUN=false ;;
    *) echo "Unknown option: $1" >&2; print_help >&2; exit 2 ;;
  esac
  shift
done

for var in KRET_NAMESPACES_ALL KRET_DRY_RUN; do
  if [[ "${!var}" != "true" && "${!var}" != "false" ]]; then
    echo "ERROR: ${var} must be \"true\" or \"false\" (got \"${!var}\")." >&2
    exit 2
  fi
done

if [[ "${KRET_NAMESPACES_ALL}" == "false" && -z "${KRET_NAMESPACES}" ]]; then
  echo "ERROR: KRET_NAMESPACES is required when KRET_NAMESPACES_ALL is \"false\"." >&2
  exit 2
fi

if [[ -n "${KRET_NOW}" && ! "${KRET_NOW}" =~ ^[0-9]+$ ]]; then
  echo "ERROR: KRET_NOW must be a Unix timestamp." >&2
  exit 2
fi

TTL_LABEL="${KRET_LABEL_DOMAIN}/ttl"
EXPIRES_LABEL="${KRET_LABEL_DOMAIN}/expires"
START_ANNOTATION="${KRET_LABEL_DOMAIN}/ttl-start"

# CSV to JSON array, blanks removed.
csv_json() {
  jq -cn --arg csv "$1" '$csv | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))'
}

###############################################################################
# Discovery
###############################################################################

log "kret starting (dry-run: ${KRET_DRY_RUN}, domain: ${KRET_LABEL_DOMAIN})"

ITEMS_FILE="$(mktemp)"
trap 'rm -f "${ITEMS_FILE}"' EXIT

IFS=',' read -r -a RESOURCES <<<"${KRET_RESOURCES}"
for res in "${RESOURCES[@]}"; do
  res="${res// /}"
  [[ -z "${res}" ]] && continue
  for label in "${TTL_LABEL}" "${EXPIRES_LABEL}"; do
    if ! out=$(kubectl get "${res}" --all-namespaces -l "${label}" -o json 2>&1); then
      log "WARN: cannot list ${res} with label ${label}: ${out}"
      continue
    fi
    # Tag each item with the resource type used to delete it.
    jq -c --arg res "${res}" '.items[] | . + {_resource: $res}' <<<"${out}" >>"${ITEMS_FILE}"
  done
done

###############################################################################
# Evaluation
###############################################################################

# Output (TSV): status, resource, namespace, name, expiration, detail
# status: expired | active | invalid | protected | skipped
evaluate() {
  jq -rs \
    --arg ttl "${TTL_LABEL}" \
    --arg exp "${EXPIRES_LABEL}" \
    --arg start "${START_ANNOTATION}" \
    --arg now "${KRET_NOW}" \
    --argjson all "${KRET_NAMESPACES_ALL}" \
    --argjson namespaces "$(csv_json "${KRET_NAMESPACES}")" \
    --argjson protected "$(csv_json "${KRET_PROTECTED_NAMESPACES}")" '
    def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    def duration:
      (capture("^(?<n>[0-9]+)(?<u>[smhdw])$") // null)
      | if . == null then null
        else (.n | tonumber) * {"s":1, "m":60, "h":3600, "d":86400, "w":604800}[.u] end;
    def fmt: todateiso8601;

    (if $now == "" then now | floor else $now | tonumber end) as $now
    | unique_by(.metadata.uid)[]
    | .metadata as $m
    | (if .kind == "Namespace" then $m.name else ($m.namespace // "") end) as $ns
    | ($m.labels // {}) as $labels
    | ($m.annotations // {}) as $annotations
    | [._resource, ($m.namespace // "-"), $m.name] as $id
    | if ($ns != "" and ($protected | index($ns))) then
        ["protected"] + $id + ["-", "protected namespace"]
      elif ($all | not) and ($ns == "" or ($namespaces | index($ns) | not)) then
        ["skipped"] + $id + ["-", "outside KRET_NAMESPACES"]
      else
        [
          (if $labels[$ttl] then
             (try (($annotations[$start] // $m.creationTimestamp) | ts) catch null) as $from
             | (try ($labels[$ttl] | duration) catch null) as $d
             | if $from == null or $d == null
               then {error: "invalid \($ttl)=\($labels[$ttl]) or \($start)"}
               else {at: ($from + $d), why: "\($ttl)=\($labels[$ttl])"} end
           else empty end),
          (if $labels[$exp] then
             (try (if ($labels[$exp] | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$"))
                   then ($labels[$exp] + "T00:00:00Z") | ts else null end) catch null) as $at
             | if $at == null
               then {error: "invalid \($exp)=\($labels[$exp])"}
               else {at: $at, why: "\($exp)=\($labels[$exp])"} end
           else empty end)
        ] as $rules
        | ($rules | map(select(.error)) | first) as $err
        | if $err then
            ["invalid"] + $id + ["-", $err.error]
          elif ($rules | length) == 0 then
            ["invalid"] + $id + ["-", "no expiration rule"]
          else
            ($rules | min_by(.at)) as $r
            | [(if $r.at <= $now then "expired" else "active" end)] + $id + [($r.at | fmt), $r.why]
          end
      end
    | @tsv
  ' "${ITEMS_FILE}"
}

###############################################################################
# Actions
###############################################################################

# Evaluate first: an error must stop kret, not look like "nothing expired".
if ! RESULTS=$(evaluate); then
  log "ERROR: evaluation failed."
  exit 2
fi

EXPIRED=()
FAILED=()
counts_active=0

while IFS=$'\t' read -r status res ns name at why; do
  ref="${res}/${name}"
  [[ "${ns}" != "-" ]] && ref="${ns}/${ref}"
  case "${status}" in
    active)
      counts_active=$((counts_active + 1))
      log "ACTIVE    ${ref} (expires ${at}, ${why})"
      ;;
    invalid)   log "INVALID   ${ref}: ${why}" ;;
    protected) log "PROTECTED ${ref}: ${why}" ;;
    skipped)   ;;
    expired)
      if [[ "${KRET_DRY_RUN}" == "true" ]]; then
        log "EXPIRED   ${ref} (expired ${at}, ${why}) - dry-run, not deleted"
        EXPIRED+=("${ref}")
        continue
      fi
      args=("${res}" "${name}" --wait=false)
      [[ "${ns}" != "-" ]] && args+=(--namespace "${ns}")
      if out=$(kubectl delete "${args[@]}" 2>&1); then
        log "DELETED   ${ref} (expired ${at}, ${why})"
        EXPIRED+=("${ref}")
      else
        log "ERROR     ${ref}: ${out}"
        FAILED+=("${ref}")
      fi
      ;;
  esac
done <<<"${RESULTS}"

log "Summary: ${#EXPIRED[@]} expired$( [[ "${KRET_DRY_RUN}" == "true" ]] && echo " (dry-run)" ), ${#FAILED[@]} failed, ${counts_active} active"

###############################################################################
# Notification
###############################################################################

if [[ -n "${KRET_WEBHOOK_URL}" && $(( ${#EXPIRED[@]} + ${#FAILED[@]} )) -gt 0 ]]; then
  to_json() { if [[ $# -gt 0 ]]; then printf '%s\n' "$@" | jq -R . | jq -cs .; else echo '[]'; fi; }
  payload=$(jq -cn \
    --argjson dry "${KRET_DRY_RUN}" \
    --argjson expired "$(to_json "${EXPIRED[@]}")" \
    --argjson failed "$(to_json "${FAILED[@]}")" '
    {dry_run: $dry, expired: $expired, failed: $failed,
     text: ("kret: \($expired | length) expired" + (if $dry then " (dry-run)" else "" end)
            + ", \($failed | length) failed"
            + (if ($expired | length) > 0 then "\n- " + ($expired | join("\n- ")) else "" end)
            + (if ($failed | length) > 0 then "\nFailed:\n- " + ($failed | join("\n- ")) else "" end))}')
  if wget -q -O /dev/null --header "Content-Type: application/json" --post-data "${payload}" "${KRET_WEBHOOK_URL}"; then
    log "Webhook notified."
  else
    log "WARN: webhook notification failed."
  fi
fi

[[ ${#FAILED[@]} -eq 0 ]]
