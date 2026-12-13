# Security Policy

## Supported versions

For each image, only the **latest release** (highest `<image>-<version>` tag,
also published as `latest`) receives security updates.

| Image tag                        | Supported          |
| -------------------------------- | ------------------ |
| `latest` / highest `X.Y.Z`       | :white_check_mark: |
| older `X.Y.Z`                    | :x:                |

Older version tags stay available in the registry but are never rebuilt:
upgrade to the latest release to receive fixes.

## How images are kept free of known vulnerabilities

1. **Gate before publishing** — every build is scanned with
   [Trivy](https://trivy.dev) *before* being pushed. A build is rejected if a
   `CRITICAL` or `HIGH` vulnerability with an available fix is found
   (`.github/workflows/build-and-push-images.yml`).
2. **Daily re-scan** — the latest published release of every image is
   re-scanned every day against the current vulnerability database
   (`.github/workflows/scheduled-security-scan.yml`). Results are visible in
   the repository's *Security → Code scanning* tab.
3. **Automatic rebuild** — when a fix is available for a `CRITICAL` or `HIGH`
   vulnerability, the release is rebuilt from its tag with up-to-date packages
   and republished under the **same version tag** (`X.Y.Z`, and `latest`) and
   an immutable dated tag (`X.Y.Z-YYYYMMDD`). Use a digest or the dated tag if
   you need a frozen image; use [krar](krar/README.md) to roll out rebuilt tags
   automatically.
4. **Dependency updates** — Dependabot proposes base image (pinned by digest)
   and GitHub Actions (pinned by commit SHA) updates.

Vulnerabilities without an upstream fix are reported but do not block
releases. A vulnerability can be accepted explicitly by listing its ID, with a
justification comment, in `<image>/.trivyignore`.

## Reporting a vulnerability

Please **do not open a public issue** for a vulnerability.
Report it privately through GitHub:
*Security → Report a vulnerability* on this repository.

We aim to acknowledge reports within 5 working days and to publish a fixed
image as soon as a fix is available.
