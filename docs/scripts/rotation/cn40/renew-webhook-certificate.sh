#!/usr/bin/env bash
# Action: renew one Runtime Gardener Certificate and verify changed TLS Secret data.
# No direct TLS Secret update, fleet sweep, served-TLS or API-trust qualification.
set +x
set -euo pipefail
umask 077
usage() {
  printf '%s\n' 'Renew one Runtime webhook certificate/key (preview by default).' \
    'Usage: renew-webhook-certificate.sh --kubeconfig FILE [options]' \
    'Options: --namespace NAME (kyma-system), --certificate NAME (rt-bootstrapper-kyma),' \
    ' --secret NAME (rt-bootstrapper-webhook-cert), --state-dir DIR, --timeout SECONDS (300), --apply, --help' \
    'Gardener-managed/no-CSR renewal; verification checks status and TLS Secret data only.' \
    'Example: bash renew-webhook-certificate.sh --kubeconfig /secure/runtime.yaml' \
    'Repeat with --apply after reviewing preview; never blindly retry a renewal.'
}
die() { printf 'ERROR: %s\n' "$1" >&2; if [[ -n "${WORK:-}" ]]; then printf 'Protected diagnostics: %s/diagnostics.log\n' "$WORK" >&2; fi; exit 1; }
need_value() { [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die 'Option requires a value'; }
KUBECONFIG_FILE= NAMESPACE=kyma-system CERTIFICATE=rt-bootstrapper-kyma SECRET_NAME=rt-bootstrapper-webhook-cert APPLY=false TIMEOUT=300
STATE_DIR="${HOME}/.local/state/rt-bootstrapper-rotation"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --apply) APPLY=true; shift ;;
    --kubeconfig) need_value "$@"; KUBECONFIG_FILE=$2; shift 2 ;;
    --namespace) need_value "$@"; NAMESPACE=$2; shift 2 ;;
    --certificate) need_value "$@"; CERTIFICATE=$2; shift 2 ;;
    --secret) need_value "$@"; SECRET_NAME=$2; shift 2 ;;
    --state-dir) need_value "$@"; STATE_DIR=$2; shift 2 ;;
    --timeout) need_value "$@"; TIMEOUT=$2; shift 2 ;;
    *) die 'Unknown option; use --help' ;;
  esac
done
[[ -n "$KUBECONFIG_FILE" ]] || die 'Runtime kubeconfig is required'
[[ -f "$KUBECONFIG_FILE" && -r "$KUBECONFIG_FILE" ]] || die 'Kubeconfig must be a readable regular file'
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ && ${#TIMEOUT} -le 6 ]] || die 'Timeout must be a positive integer up to 999999 seconds'
for tool in kubectl jq mktemp; do command -v "$tool" >/dev/null || die 'Required tool unavailable'; done
[[ ! -L "$STATE_DIR" ]] || die 'State directory must not be a symlink'
mkdir -p "$STATE_DIR"
STATE_DIR=$(cd "$STATE_DIR" && pwd -P)
ancestor=$STATE_DIR
while :; do
  [[ ! -e "$ancestor/.git" ]] || die 'State must be outside Git repositories'
  [[ "$ancestor" != / ]] || break
  ancestor=$(dirname "$ancestor")
done
chmod 0700 "$STATE_DIR"
WORK=$(mktemp -d "$STATE_DIR/webhook-XXXXXXXX")
chmod 0700 "$WORK"
DEADLINE=$((SECONDS + TIMEOUT))
run_kubectl() {
  local config=$1
  shift
  local remaining=$((DEADLINE - SECONDS))
  [[ $remaining -gt 0 ]] || die 'Operation timed out; inspect state before retrying'
  local request_timeout=20
  if [[ $remaining -lt $request_timeout ]]; then request_timeout=$remaining; fi
  kubectl --kubeconfig "$config" --request-timeout="${request_timeout}s" "$@" 2>>"$WORK/diagnostics.log" || die 'Kubernetes request failed; outcome may be unknown, do not blindly retry'
}
identity() { jq -er '.metadata.uid | select(type == "string" and length > 0)' "$1" 2>>"$WORK/diagnostics.log" || die 'Missing resource identity'; }
version() { jq -er '.metadata.resourceVersion | select(type == "string" and length > 0)' "$1" 2>>"$WORK/diagnostics.log" || die 'Missing resource version'; }

run_kubectl "$KUBECONFIG_FILE" get namespace kube-system -o json > "$WORK/cluster.json"
CLUSTER_UID=$(identity "$WORK/cluster.json")
printf 'Scope: one Runtime; cluster UID: %s\n' "$CLUSTER_UID"
printf 'Target: Certificate %s/%s, TLS Secret %s; apply=%s\n' "$NAMESPACE" "$CERTIFICATE" "$SECRET_NAME" "$APPLY"
run_kubectl "$KUBECONFIG_FILE" -n "$NAMESPACE" get certificates.cert.gardener.cloud "$CERTIFICATE" -o json > "$WORK/certificate-before.json"
run_kubectl "$KUBECONFIG_FILE" -n "$NAMESPACE" get secret "$SECRET_NAME" -o json > "$WORK/secret-before.json"
CERT_UID=$(identity "$WORK/certificate-before.json")
SECRET_UID=$(identity "$WORK/secret-before.json")
version "$WORK/certificate-before.json" > /dev/null
binding=$(jq -er '.spec.secretRef.name // .spec.secretName // empty' "$WORK/certificate-before.json" 2>>"$WORK/diagnostics.log") || die 'Cannot establish Certificate/Secret binding'
binding_ns=$(jq -er '.spec.secretRef.namespace // .metadata.namespace' "$WORK/certificate-before.json" 2>>"$WORK/diagnostics.log") || die 'Missing Certificate namespace'
[[ "$binding" == "$SECRET_NAME" && "$binding_ns" == "$NAMESPACE" ]] || die 'Certificate does not manage the selected TLS Secret'
jq -e '((.spec.csr // "") == "") and ((.spec.renew // false) == false)' \
  "$WORK/certificate-before.json" > /dev/null 2>>"$WORK/diagnostics.log" || die 'Require no-CSR Certificate without pending renewal'
jq -e '[.data["tls.crt"],.data["tls.key"]] | all(.[]; type == "string" and length > 0)' \
  "$WORK/secret-before.json" > /dev/null 2>>"$WORK/diagnostics.log" || die 'Current TLS Secret must contain certificate/key data'
jq -n --slurpfile source "$WORK/certificate-before.json" \
  '{metadata:{uid:$source[0].metadata.uid,resourceVersion:$source[0].metadata.resourceVersion},spec:{renew:true,ensureRenewedAfter:null}}' \
  > "$WORK/patch.json" 2>>"$WORK/diagnostics.log" || die 'Cannot prepare renewal request'
if [[ "$APPLY" == false ]]; then
  run_kubectl "$KUBECONFIG_FILE" -n "$NAMESPACE" patch certificates.cert.gardener.cloud "$CERTIFICATE" --type=merge --patch-file "$WORK/patch.json" --dry-run=server -o json > "$WORK/preview.json"
  printf 'Preview passed; no renewal persisted. Review target before using --apply.\n'
  exit 0
fi
run_kubectl "$KUBECONFIG_FILE" -n "$NAMESPACE" patch certificates.cert.gardener.cloud "$CERTIFICATE" --type=merge --patch-file "$WORK/patch.json" -o json > "$WORK/response.json"
while [[ $SECONDS -lt $DEADLINE ]]; do
  run_kubectl "$KUBECONFIG_FILE" -n "$NAMESPACE" get secret "$SECRET_NAME" -o json > "$WORK/secret-after.json"
  run_kubectl "$KUBECONFIG_FILE" -n "$NAMESPACE" get certificates.cert.gardener.cloud "$CERTIFICATE" -o json > "$WORK/certificate-after.json"
  [[ "$(identity "$WORK/secret-after.json")" == "$SECRET_UID" && "$(identity "$WORK/certificate-after.json")" == "$CERT_UID" ]] || die 'Certificate or Secret identity changed during renewal'
  jq -e --arg name "$SECRET_NAME" --arg namespace "$NAMESPACE" \
    '(.spec.secretRef.name // .spec.secretName) == $name and (.spec.secretRef.namespace // .metadata.namespace) == $namespace' \
    "$WORK/certificate-after.json" > /dev/null 2>>"$WORK/diagnostics.log" || die 'Certificate/Secret binding changed during renewal'
  if jq -e '((.spec.renew // false) == false) and any(.status.conditions[]?; .type == "Ready" and .status == "True")' \
      "$WORK/certificate-after.json" > /dev/null 2>>"$WORK/diagnostics.log" &&
      jq -e --slurpfile before "$WORK/secret-before.json" '.data as $data | all(["tls.crt","tls.key"][]; . as $key |
        ($data[$key] | type == "string" and length > 0) and $data[$key] != $before[0].data[$key])' \
        "$WORK/secret-after.json" > /dev/null 2>>"$WORK/diagnostics.log"; then
    printf 'Certificate/Secret data renewal verified; Ready, renewal consumed, certificate/key data changed.\n'
    printf 'Served TLS and API-server CA trust NOT VERIFIED; check every webhook replica before continuing.\n'
    printf 'Protected snapshots: %s\n' "$WORK"
    exit 0
  fi
  sleep 1
done
die 'Renewal did not converge before timeout; inspect state before another trigger'
