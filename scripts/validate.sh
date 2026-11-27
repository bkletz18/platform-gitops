#!/usr/bin/env bash
# Validates the repo the same way in CI and on a laptop, without cluster access:
#   tools     download pinned, checksum-verified kubectl, kubeconform, Kyverno CLI and actionlint
#   lint-tools  download only actionlint (for the lint-workflows workflow)
#   lint      check the GitHub Actions workflows themselves
#   render    build every app into build/rendered/ exactly as Argo CD will see it
#   schemas   check every rendered manifest against Kubernetes and CRD schemas
#   policies  run the workloads through apps/policies/ so violations fail before a sync
#   tests     prove the policies accept good pods and reject bad ones
# Usage: scripts/validate.sh [tools|lint-tools|lint|render|schemas|policies|tests|all]
set -euo pipefail
cd "$(dirname "$0")/.."

TOOLS_DIR="${TOOLS_DIR:-$PWD/.tools}"
OUT="build/rendered"
export PATH="$TOOLS_DIR:$PATH"

# Kyverno matches the controller running in the cluster, so CI evaluates
# policies with the same CEL engine that enforces them.
KUBECTL_VERSION=v1.37.2
KUBECTL_SHA256=c04487523e7aa7d1493f7808174c899db93d7a9cf57531420cd76b9bd415f8f4
KUBECONFORM_VERSION=v0.8.0
KUBECONFORM_SHA256=9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883
KYVERNO_VERSION=v1.20.0
KYVERNO_SHA256=06b8f3ca7b5626473be8fb4d343ad54ab84e317142766f72420e7d44b80942e2
ACTIONLINT_VERSION=1.7.12
ACTIONLINT_SHA256=8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8

# Newest published standalone schemas; the cluster runs 1.37, and every built-in
# API used here is stable across those versions.
K8S_SCHEMA_VERSION=1.34.12
# CRD schemas (Argo CD, Sealed Secrets, Kyverno, Prometheus Operator), pinned to
# a commit so a catalog change can't break or silently loosen validation.
CRD_CATALOG="https://raw.githubusercontent.com/datreeio/CRDs-catalog/b50f3fbc45169a14b6d2d3f767b32fd96ef4a3fa/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"

fetch() { # url sha256 dest
  curl -fsSL "$1" -o "$3"
  echo "$2  $3" | sha256sum -c --quiet -
}

tools() {
  mkdir -p "$TOOLS_DIR"
  local tmp; tmp="$(mktemp -d)"
  fetch "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/amd64/kubectl" "$KUBECTL_SHA256" "$TOOLS_DIR/kubectl"
  chmod +x "$TOOLS_DIR/kubectl"
  fetch "https://github.com/yannh/kubeconform/releases/download/$KUBECONFORM_VERSION/kubeconform-linux-amd64.tar.gz" \
    "$KUBECONFORM_SHA256" "$tmp/kubeconform.tgz"
  tar -xzf "$tmp/kubeconform.tgz" -C "$TOOLS_DIR" kubeconform
  fetch "https://github.com/kyverno/kyverno/releases/download/$KYVERNO_VERSION/kyverno-cli_${KYVERNO_VERSION}_linux_x86_64.tar.gz" \
    "$KYVERNO_SHA256" "$tmp/kyverno.tgz"
  tar -xzf "$tmp/kyverno.tgz" -C "$TOOLS_DIR" kyverno
  rm -rf "$tmp"
  lint_tools
  kubectl version --client
  echo "kubeconform $(kubeconform -v)"
  kyverno version
}

lint_tools() {
  mkdir -p "$TOOLS_DIR"
  local tmp; tmp="$(mktemp -d)"
  fetch "https://github.com/rhysd/actionlint/releases/download/v$ACTIONLINT_VERSION/actionlint_${ACTIONLINT_VERSION}_linux_amd64.tar.gz" \
    "$ACTIONLINT_SHA256" "$tmp/actionlint.tgz"
  tar -xzf "$tmp/actionlint.tgz" -C "$TOOLS_DIR" actionlint
  rm -rf "$tmp"
  actionlint -version
}

lint() {
  # Catches workflow mistakes GitHub only reports vaguely, or not until a step runs:
  # invalid expressions and contexts, unknown action inputs, and, when shellcheck
  # is installed (it is on GitHub's runners), problems in run: scripts.
  actionlint -color
}

render() {
  rm -rf "$OUT" && mkdir -p "$OUT"
  for dir in apps/*/; do
    app="$(basename "$dir")"
    if [[ -f "$dir/kustomization.yaml" ]]; then
      kubectl kustomize "$dir" > "$OUT/$app.yaml"
    else
      for f in "$dir"*.yaml; do printf -- '---\n'; cat "$f"; done > "$OUT/$app.yaml"
    fi
  done
  # The Applications themselves are manifests too
  for f in argocd/apps/*.yaml bootstrap/*.yaml; do printf -- '---\n'; cat "$f"; done > "$OUT/argocd.yaml"
  ls -1 "$OUT"
}

schemas() {
  # CustomResourceDefinition is the one kind skipped: the standalone Kubernetes
  # schemas don't include it. The only CRDs here are vendored unmodified from the
  # pinned Kyverno and Sealed Secrets releases, and the API server validates them on apply.
  kubeconform -strict -summary -output text \
    -kubernetes-version "$K8S_SCHEMA_VERSION" \
    -schema-location default -schema-location "$CRD_CATALOG" \
    -skip CustomResourceDefinition \
    "$OUT"
}

policies() {
  # Same policy files Argo CD syncs to the cluster; any violation exits non-zero
  kyverno apply apps/policies --resource "$OUT/workorders.yaml" --resource "$OUT/demo.yaml"
}

tests() {
  kyverno test tests/policies
}

case "${1:-all}" in
  tools|lint|render|schemas|policies|tests) "$1" ;;
  lint-tools) lint_tools ;;
  all) lint; render; schemas; policies; tests ;;
  *) echo "usage: $0 [tools|lint-tools|lint|render|schemas|policies|tests|all]" >&2; exit 2 ;;
esac
