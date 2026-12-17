# Kubernetes Resources Expiration TTL aka kret

`kret` deletes Kubernetes resources whose **time to live** has expired.
It runs as a **CronJob** and only touches resources that explicitly opt in
with a label, so nothing is deleted by accident.

Typical use cases:

1. **Preview environments** — a namespace per pull request, deleted a few days
   after the last deployment.
2. **Temporary resources** — debug deployments, one-off jobs, test secrets or
   volumes that should not outlive a given date.

## Features

* Opt-in by label: a TTL relative to creation, or an expiration date
* TTL extension: the CI resets the start of the TTL on every deployment
* **Dry-run by default**: nothing is deleted until `KRET_DRY_RUN=false`
* Protected namespaces (system namespaces by default), never deleted nor emptied
* Namespace scoping, configurable resource types
* Optional webhook summary (Slack-compatible)
* Minimal, non-root, multi-arch (`linux/amd64`, `linux/arm64`), see [Security](#security)

## Labels & annotation

With the default domain `kret.slash-mnt.com`:

| Key | Kind | Value | Meaning |
|---|---|---|---|
| `kret.slash-mnt.com/ttl` | label | `<n>s`, `<n>m`, `<n>h`, `<n>d`, `<n>w` | Expires `<n>` units after the start time |
| `kret.slash-mnt.com/expires` | label | `YYYY-MM-DD` | Expires on that date at 00:00 UTC |
| `kret.slash-mnt.com/ttl-start` | annotation | RFC 3339 date | Start time of the TTL (default: `creationTimestamp`) |

* If both labels are set, the **earliest** expiration wins.
* An invalid value is reported as `INVALID` and the resource is kept.
* Deleting a **Namespace** deletes everything inside it.

```bash
# Delete this namespace 3 days after its creation
kubectl label namespace pr-42 kret.slash-mnt.com/ttl=3d

# Delete this deployment on January 31st
kubectl label deployment debug-shell kret.slash-mnt.com/expires=2027-01-31
```

## Environment Variables

| Variable | Default | Description |
|---|---|---|
| `KRET_RESOURCES` | `namespaces,deployments,statefulsets,daemonsets,services,ingresses,configmaps,secrets,persistentvolumeclaims,jobs,cronjobs` | Resource types to check |
| `KRET_LABEL_DOMAIN` | `kret.slash-mnt.com` | Domain of the labels and annotation |
| `KRET_NAMESPACES_ALL` | `true` | `false` restricts to `KRET_NAMESPACES` (cluster-scoped resources other than these Namespace objects are then ignored) |
| `KRET_NAMESPACES` | | Comma-separated namespaces, required when `KRET_NAMESPACES_ALL=false` |
| `KRET_PROTECTED_NAMESPACES` | `default,kube-system,kube-public,kube-node-lease` | Namespaces never deleted, nor any resource inside them |
| `KRET_DRY_RUN` | `true` | `false` to actually delete |
| `KRET_WEBHOOK_URL` | | URL receiving a JSON summary when resources expired |

Options `--dry-run` and `--no-dry-run` override `KRET_DRY_RUN`.

Exit codes: `0` success, `1` a deletion failed, `2` invalid configuration or
evaluation error.

## CLI Usage

```bash
# Report what would be deleted, with your current kubeconfig
docker run --rm -v ~/.kube:/home/kret/.kube:ro slashmnt/kret:<version>

# Show help
docker run --rm slashmnt/kret:<version> --help
```

## Preview environments from CI

Create the namespace with a TTL, and reset its start on every deployment:
the environment is deleted 3 days after the **last** deployment.

```bash
kubectl create namespace "pr-${PR_NUMBER}" --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace "pr-${PR_NUMBER}" kret.slash-mnt.com/ttl=3d --overwrite
kubectl annotate namespace "pr-${PR_NUMBER}" \
  kret.slash-mnt.com/ttl-start="$(date -u +%Y-%m-%dT%H:%M:%SZ)" --overwrite
```

## Kubernetes deployment

`rbac.yaml`:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: kret
  namespace: kret
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: kret
rules:
  - apiGroups: [""]
    resources: ["namespaces", "services", "configmaps", "secrets", "persistentvolumeclaims"]
    verbs: ["list", "delete"]
  - apiGroups: ["apps"]
    resources: ["deployments", "statefulsets", "daemonsets"]
    verbs: ["list", "delete"]
  - apiGroups: ["networking.k8s.io"]
    resources: ["ingresses"]
    verbs: ["list", "delete"]
  - apiGroups: ["batch"]
    resources: ["jobs", "cronjobs"]
    verbs: ["list", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: kret
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: kret
subjects:
  - kind: ServiceAccount
    name: kret
    namespace: kret
```

Grant only the resource types listed in `KRET_RESOURCES`: listing `secrets`
cluster-wide gives read access to their content. Remove them from both if you
do not need them. To restrict kret to some namespaces, use `RoleBinding`s in
those namespaces instead of the `ClusterRoleBinding`.

`cronjob.yaml`:

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: kret
  namespace: kret
spec:
  schedule: "*/15 * * * *"
  concurrencyPolicy: Forbid
  jobTemplate:
    spec:
      backoffLimit: 0
      template:
        spec:
          restartPolicy: Never
          serviceAccountName: kret
          securityContext:
            runAsNonRoot: true
            seccompProfile:
              type: RuntimeDefault
          containers:
            - name: kret
              image: docker.io/slashmnt/kret:<version>
              env:
                - name: KRET_DRY_RUN
                  value: "false"
                - name: KRET_PROTECTED_NAMESPACES
                  value: "default,kube-system,kube-public,kube-node-lease,kret"
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities:
                  drop: ["ALL"]
              volumeMounts:
                - name: tmp
                  mountPath: /tmp
          volumes:
            - name: tmp
              emptyDir: {}
```

Start with `KRET_DRY_RUN=true` and read the job logs before enabling deletion.

## Output

```
[2027-01-01T00:00:00Z] kret starting (dry-run: true, domain: kret.slash-mnt.com)
[2027-01-01T00:00:00Z] ACTIVE    team-a/deployments/preview-b (expires 2027-01-06T00:00:00Z, kret.slash-mnt.com/ttl=7d)
[2027-01-01T00:00:00Z] EXPIRED   namespaces/pr-42 (expired 2026-12-31T01:00:00Z, kret.slash-mnt.com/ttl=1h) - dry-run, not deleted
[2027-01-01T00:00:00Z] INVALID   team-a/deployments/bad-ttl: invalid kret.slash-mnt.com/ttl=3x or kret.slash-mnt.com/ttl-start
[2027-01-01T00:00:00Z] PROTECTED kube-system/deployments/system: protected namespace
[2027-01-01T00:00:00Z] Summary: 1 expired (dry-run), 0 failed, 1 active
```

## Security

* `kubectl` is copied from the Docker Hardened Image `dhi.io/kubectl`
  (`KUBECTL_IMAGE` in the `Containerfile`). Each rebuild takes its latest patch
  release. Building the image requires `docker login dhi.io` with a Docker
  account.
* No package manager and no curl in the final image: busybox, bash, jq,
  CA certificates, `ssl_client` (HTTPS for the webhook) and kubectl.
* Runs as the numeric user `65532`. Image files, including the script, are
  owned by root and read-only. `/tmp` (also `HOME`) is the only path written.

## Development & Testing

The tests mock `kubectl` and `wget`, no cluster is needed:

```bash
./tests/run.sh
```

The CI runs them inside the built image, with the image checks of
`tests/image.sh`, before scanning and publishing it.

## License

GPL-3.0, see the repository's `LICENSE` file.
