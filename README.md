# platform-gitops

A Kubernetes platform managed entirely from Git: Argo CD deploys it, Kyverno enforces the rules, Sealed Secrets keeps credentials encrypted, and Prometheus and Grafana watch it.

## The problem

When people change a cluster by hand with `kubectl`, the live state drifts away from what anyone wrote down. Nobody can say who changed what, or why, and the next person to touch the cluster is working from a description that is no longer true. In a regulated environment that is not just untidy: auditors expect every change to be reviewed and traceable, and the platform should refuse unsafe configurations instead of relying on people to remember the rules.

I built this repo so that Git is the only way to change the cluster. Every change is a commit, so the history is the audit trail. Argo CD reverts manual edits, Kyverno rejects non-compliant workloads at admission, and CI checks each change before Argo CD ever sees it.

## Architecture

```mermaid
flowchart LR
  dev[Pull request] --> gh[(GitHub<br/>platform-gitops)]
  gh -- validate.yml<br/>no cluster credentials --> ci[GitHub Actions<br/>kubeconform + Kyverno CLI]
  helm[(prometheus-community<br/>Helm repo)]

  subgraph cluster[kind cluster]
    argo[Argo CD]
    root[root<br/>app of apps]
    argo --> root
    root --> demo[demo]
    root --> wo[workorders]
    root --> ss[sealed-secrets]
    root --> ky[kyverno]
    root --> pol[policies]
    root --> mon[monitoring]
    root --> monc[monitoring-config]
  end

  gh -- Argo CD pulls --> argo
  helm -- chart 94.1.0 --> mon
```

Argo CD pulls from GitHub, so nothing outside the cluster holds credentials that can change it. `bootstrap/root.yaml` is the only Application applied by hand. It points at `argocd/apps/`, and each file there is an Application for one folder under `apps/` (or, for monitoring, a pinned Helm chart).

## Components

| Component | Path | What it does |
|---|---|---|
| Root application | `bootstrap/root.yaml` | App of apps: syncs every Application in `argocd/apps/` |
| Bootstrap | `bootstrap/` | kind cluster config, pinned Argo CD install, `bootstrap.sh` |
| Applications | `argocd/apps/` | One Argo CD Application per component, all with automated sync, prune and self-heal |
| Work-order API | `apps/workorders/` | Kustomize app: Deployment (3 replicas, non-root), Service, NetworkPolicies, ServiceMonitor, SealedSecret |
| Demo | `apps/demo/` | Unprivileged nginx, the simplest target for testing self-heal and policies |
| Sealed Secrets | `apps/sealed-secrets/` | Controller v0.41.2, vendored release manifest |
| Kyverno | `apps/kyverno/` | Policy engine v1.20.0, vendored release manifest |
| Policies | `apps/policies/` | Three `ValidatingPolicy` rules: no `:latest`, non-root, requests and limits |
| Monitoring | `argocd/apps/monitoring.yaml` | kube-prometheus-stack 94.1.0 (Prometheus, Grafana, Alertmanager) |
| Monitoring config | `apps/monitoring/` | Grafana admin SealedSecret, Work Orders dashboard, alert rules |
| CI | `.github/workflows/`, `scripts/validate.sh` | `validate.yml` renders every app, validates schemas and checks policies; `lint-workflows.yml` lints the workflow files |
| Policy tests | `tests/policies/` | Kyverno CLI tests with compliant, non-compliant and excluded pods |

## Design decisions and trade-offs

**Pull-based GitOps.** Argo CD runs inside the cluster and pulls from Git. CI only reads the repo and holds no cluster credentials, so a compromised workflow can't deploy anything. The cost is that CI can't see the live cluster, so it validates rendered manifests offline.

**App of apps.** One root Application manages the others, so adding a component is a commit to `argocd/apps/`, not a manual `kubectl apply`. Bootstrapping comes down to applying one file.

**Vendored manifests vs Helm.** I vendored the Sealed Secrets v0.41.2 and Kyverno v1.20.0 release manifests, so every resource they create is visible in Git and reviewed in diffs. For kube-prometheus-stack I used the Helm chart, pinned to 94.1.0, because the rendered output is thousands of lines and is configured almost entirely through values. Vendoring makes upgrades a large diff. Helm makes them a version bump, but the rendered resources aren't in the repo.

**Sealed Secrets.** Secrets are encrypted with the controller's public key and committed as SealedSecrets. Only the controller in the cluster can decrypt them. The trade-off is that the controller's private key becomes the master key. It must be backed up securely outside Git, or every SealedSecret has to be re-sealed after a rebuild.

**Kyverno ValidatingPolicy with CEL.** The policies use Kyverno's `ValidatingPolicy` with CEL expressions, the same language as Kubernetes' built-in admission policies, rather than Kyverno's older pattern syntax. Autogen applies each pod rule to Deployments, StatefulSets, Jobs and CronJobs.

**Audit before Deny.** I ran each policy in Audit mode first to see what it would block, then switched to Deny. Turning on Deny straight away risks blocking workloads nobody had checked.

**Platform namespaces excluded.** Workload policies skip `kube-system`, `kyverno`, `argocd`, `local-path-storage` and `monitoring`. Those components come from upstream releases I don't control, and blocking them could take down the policy engine or the GitOps controller itself.

**Default-deny NetworkPolicies.** The workorders namespace denies all ingress. Every allowed caller is an explicit rule: pods labeled `role=frontend`, and Prometheus from the `monitoring` namespace. Egress is limited to DNS.

**ServerSideApply for large CRDs.** The Kyverno, Sealed Secrets and monitoring Applications sync with `ServerSideApply=true`. Their CRDs are too large for the `last-applied-configuration` annotation that client-side apply writes.

**CI checks before Argo CD syncs.** `validate.yml` renders every app, validates it with kubeconform against the Kubernetes and CRD schemas, and runs the Kyverno CLI v1.20.0 against the same policy files the cluster enforces. A separate workflow lints the workflow files with actionlint. Every tool is pinned to a version and verified against its sha256.

## What I verified

- **Self-heal reverts manual changes.** I deleted the `allow-prometheus` NetworkPolicy with `kubectl`. Argo CD recreated it from Git before Prometheus's next 15-second scrape, so the scrape targets never went down.
- **Kyverno enforces in both paths.** A non-compliant pod was denied when applied with `kubectl`, and again when it arrived through a GitOps sync. The denial named all three violations.
- **Enforcement doesn't hide existing problems.** Background scans reported violations in a namespace Argo CD doesn't manage, in resources created before the policies existed.
- **Monitoring works.** Prometheus scrapes all three api pods through the ServiceMonitor. The Work Orders dashboard and both alert rules loaded.
- **Alerts:** `WorkordersAuthFailures` was verified as loaded and inactive. It has not yet been triggered in a test.
- **CI catches bad changes.** Locally, changing the demo image to `nginx:latest` failed the policy step, and misspelling `replicas` failed the schema step. The policy tests fail when an expected result is wrong.

## Lessons from operating it

- **Kyverno v1.20 removed `ClusterPolicy`.** My first policies used it, so I rewrote them as `ValidatingPolicy` with CEL.
- **A failed sync keeps retrying.** Twice, on the policies and demo Applications, a failed automated sync kept retrying an old commit even after I had pushed a fix. Each time I had to terminate the running operation and sync again before Argo CD picked up the new commit.
- **Grafana kept redeploying with no Git change.** A new Grafana pod appeared and the chart's setup Job ran again, though nothing had changed in Git. That matched the chart's known behavior of generating a random admin password on every render, which Argo CD sees as a change. I provided the credentials from a SealedSecret instead, and the redeploys stopped.
- **A push is not a deploy.** Until Argo CD has synced the commit and the rollout has finished, the change isn't live. I check both before calling a change done.
- **Enforcement doesn't remove existing violations.** Admission policies only block new requests. Workloads created earlier keep running until background scans and cleanup catch them.
- **Default-deny blocked Prometheus.** The ServiceMonitor was correct, but scrapes were dropped until I added an explicit allow from the `monitoring` namespace.
- **Test that an alert fires for the reason in its name.** My first auth-failure test sent an invalid request body. FastAPI rejected it with 422 before the API key was ever checked. To produce real 401s, the test had to send a valid body with a wrong key.
- **A broken workflow can't report itself.** My first workflow used the `runner` context in job-level `env`. GitHub rejected the file before any job started, with only a vague error. A lint step inside that workflow would never run, so actionlint now runs in its own small workflow, `lint-workflows.yml`, which reports exactly what is wrong when `validate.yml` is broken.

## Rebuilding from scratch

> **Status:** `bootstrap/bootstrap.sh` has not been tested end to end yet. Each piece has been checked on its own: the Argo CD kustomization renders and passes schema validation, and the script passes a syntax check. A full rebuild on a new cluster has not been run.

Prerequisites: Docker, kind, kubectl, and the `workorders:2.1.1` image built locally from the work-order API source.

1. **Back up the Sealed Secrets key** from the existing cluster, before you need it:

   ```bash
   kubectl get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > /tmp/sealed-secrets-key.yaml
   ```

   This file decrypts every SealedSecret in the repo, so treat it as a master key. Store it in a password manager, or encrypt it with `gpg -c`, then delete the plain copy. Never commit it.

2. **Create a fine-grained GitHub token** with read-only *Contents* access to this repo. Argo CD needs nothing more. The token is never committed: the script reads it from a prompt, or from `GITHUB_TOKEN`.

3. **Run the bootstrap:**

   ```bash
   SEALED_SECRETS_KEY=/path/to/sealed-secrets-key.yaml bootstrap/bootstrap.sh
   ```

   The script then:
   1. Creates the kind cluster from `bootstrap/kind/cluster.yaml` (one control plane, two workers).
   2. Loads the app image into kind.
   3. Restores the Sealed Secrets key, so the controller adopts it instead of generating a new one.
   4. Installs Argo CD v3.6.3 with server-side apply.
   5. Creates the repo credentials Secret from the token, passing it through stdin, so it never touches disk or the command line.
   6. Applies `bootstrap/root.yaml`.

   From there, Argo CD syncs everything else from Git. Watch it with `kubectl get applications -n argocd -w`.

Without the key backup, the controller generates a new key, and every SealedSecret has to be re-sealed with `kubeseal` before the apps can start.

## Running the checks locally

```bash
scripts/validate.sh tools   # pinned, checksum-verified kubectl, kubeconform, Kyverno CLI, actionlint
scripts/validate.sh all     # lint, render, schemas, policies, tests
```

## What I'd do in production

- **External Secrets with a cloud secret manager** (AWS Secrets Manager, Azure Key Vault) instead of Sealed Secrets, so there's no single cluster key to lose, and secrets can be rotated without re-sealing.
- **Argo CD SSO and RBAC**, so people sign in with their company identity and only get the access their role needs. The local admin account would be disabled.
- **Separate Argo CD projects per team**, each limited to its own repos, namespaces and resource kinds.
- **Image signing**, with signatures verified at admission by an `ImageValidatingPolicy`, so only images built by trusted CI can run.
- **Alertmanager routing to a real receiver** such as PagerDuty, Slack or Teams, with severity-based routes and an on-call rotation.
- **Multi-cluster ApplicationSets**, generating Applications per cluster and environment from one definition, so promotion between environments is a Git change.
