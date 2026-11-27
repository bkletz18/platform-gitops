#!/usr/bin/env bash
# Rebuilds the platform on a new kind cluster. Only Argo CD, the repo credentials and
# the root Application are applied by hand; Argo CD syncs everything else from Git.
#
# Needs: docker, kind, kubectl, and the workorders image built locally.
# Environment:
#   GITHUB_TOKEN        fine-grained token, read-only Contents on this repo (prompted if unset)
#   SEALED_SECRETS_KEY  backup of the Sealed Secrets controller key (YAML). Without it the
#                       controller generates a new key, and every SealedSecret in Git must be
#                       re-sealed before it decrypts.
#   CLUSTER, IMAGE, GITHUB_USER   override the defaults below
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER="${CLUSTER:-cka}"
IMAGE="${IMAGE:-workorders:2.1.1}"
GITHUB_USER="${GITHUB_USER:-bkletz18}"
REPO_PREFIX="https://github.com/$GITHUB_USER"

if kind get clusters | grep -qx "$CLUSTER"; then
  echo "kind cluster $CLUSTER already exists, reusing it"
else
  kind create cluster --name "$CLUSTER" --config kind/cluster.yaml
fi
kubectl config use-context "kind-$CLUSTER"

# The image is built locally, not pulled from a registry, so kind needs a copy on every node
docker image inspect "$IMAGE" >/dev/null
kind load docker-image "$IMAGE" --name "$CLUSTER"

# The key must exist before the controller first starts, or it generates a new one
if [[ -n "${SEALED_SECRETS_KEY:-}" ]]; then
  kubectl apply -n kube-system -f "$SEALED_SECRETS_KEY"
else
  echo "WARNING: SEALED_SECRETS_KEY not set; SealedSecrets in Git will not decrypt until re-sealed" >&2
fi

# Server-side apply: the Argo CD CRDs are too large for client-side apply's annotation
kubectl apply --server-side --force-conflicts -k argocd/
kubectl wait -n argocd --for=condition=Available deployment --all --timeout=300s

# Repo credentials for every repo under the account. The token goes to the API server
# through stdin only: never written to disk, never on a command line.
if [[ -z "${GITHUB_TOKEN:-}" ]]; then
  read -rsp "GitHub fine-grained token (read-only): " GITHUB_TOKEN; echo
fi
kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: github-creds
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repo-creds
stringData:
  type: git
  url: $REPO_PREFIX
  username: $GITHUB_USER
  password: $GITHUB_TOKEN
EOF
unset GITHUB_TOKEN

kubectl apply -f root.yaml
echo "Root Application applied. Watch the sync with: kubectl get applications -n argocd -w"
