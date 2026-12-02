#!/usr/bin/env bash
# Updates one KCP CTB and verifies automatically discovered Runtime CTB copies.
# Workload HTTPS checks and migration/retirement approval remain manual.
set +x
set -euo pipefail
umask 077
usage() {
  printf '%s\n' 'Update existing shared KCP CA bundle (preview by default).' \
    'Usage: rotate-ca-bundle.sh --kubeconfig FILE --ctb NAME --bundle FILE --runtime-ctb NAME [options]' \
    'Discover all non-deleting Runtime CRs; fetch kubeconfigs from their KCP Secrets.' \
    'Same-data --apply skips the source patch and still verifies Runtime copies.' \
    'Options: --runtime-cr-namespace NAME (kcp-system), --state-dir DIR,' \
    ' --timeout SECONDS (300), --apply, --help' \
    'Supply the complete desired bundle; overlap must retain every current CA.' \
    'Old-CA removal is operator-owned; this script cannot remove current CAs.' \
    'Example: bash rotate-ca-bundle.sh --kubeconfig /secure/kcp.yaml --ctb custom-ca-certificates --bundle /secure/overlap.pem --runtime-ctb runtime-ca' \
    'Repeat with --apply after reviewing preview. Use only manually managed sources.'
}
die() { printf 'ERROR: %s\n' "$1" >&2; if [[ -n "${WORK:-}" ]]; then printf 'Protected diagnostics: %s/diagnostics.log\n' "$WORK" >&2; fi; exit 1; }
need_value() { [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die 'Option requires a value'; }
KUBECONFIG_FILE= SOURCE_NAME= INPUT_FILE= APPLY=false TIMEOUT=300
RUNTIME_FILES=() RUNTIME_UIDS=() RUNTIME_CTB= RUNTIME_CR_NAMESPACE=kcp-system
STATE_DIR="${HOME}/.local/state/rt-bootstrapper-rotation"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --apply) APPLY=true; shift ;;
    --kubeconfig) need_value "$@"; KUBECONFIG_FILE=$2; shift 2 ;;
    --ctb) need_value "$@"; SOURCE_NAME=$2; shift 2 ;;
    --bundle) need_value "$@"; INPUT_FILE=$2; shift 2 ;;
    --runtime-cr-namespace) need_value "$@"; RUNTIME_CR_NAMESPACE=$2; shift 2 ;;
    --runtime-ctb) need_value "$@"; RUNTIME_CTB=$2; shift 2 ;;
    --state-dir) need_value "$@"; STATE_DIR=$2; shift 2 ;;
    --timeout) need_value "$@"; TIMEOUT=$2; shift 2 ;;
    *) die 'Unknown option; use --help' ;;
  esac
done
[[ -n "$KUBECONFIG_FILE" && -n "$SOURCE_NAME" && -n "$INPUT_FILE" ]] || die 'Kubeconfig, source CTB, and complete bundle file are required'
[[ -f "$KUBECONFIG_FILE" && -r "$KUBECONFIG_FILE" && -f "$INPUT_FILE" && -r "$INPUT_FILE" ]] || die 'Input files must be readable regular files'
[[ -n "$RUNTIME_CTB" ]] || die 'Runtime destination CTB name is required'
[[ "$TIMEOUT" =~ ^[1-9][0-9]*$ && ${#TIMEOUT} -le 6 ]] || die 'Timeout must be a positive integer up to 999999 seconds'
for tool in kubectl jq openssl mktemp; do command -v "$tool" >/dev/null || die 'Required tool unavailable'; done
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
WORK=$(mktemp -d "$STATE_DIR/ca-XXXXXXXX")
chmod 0700 "$WORK"
DEADLINE=$((SECONDS + TIMEOUT))
run_kubectl() {
  local config=$1
  shift
  local remaining=$((DEADLINE - SECONDS))
  [[ $remaining -gt 0 ]] || die 'Operation timed out; inspect state before retrying'
  local request_timeout=20
  if [[ $remaining -lt $request_timeout ]]; then request_timeout=$remaining; fi
  kubectl --kubeconfig "$config" --request-timeout="${request_timeout}s" "$@" 2>>"$WORK/diagnostics.log" || die 'Kubernetes request failed; inspect state, do not blindly retry apply'
}
identity() { jq -er '.metadata.uid | select(type == "string" and length > 0)' "$1" 2>>"$WORK/diagnostics.log" || die 'Missing resource identity'; }
version() { jq -er '.metadata.resourceVersion | select(type == "string" and length > 0)' "$1" 2>>"$WORK/diagnostics.log" || die 'Missing resource version'; }

read_runtime_inventory() {
  local destination=$1
  run_kubectl "$KUBECONFIG_FILE" -n "$RUNTIME_CR_NAMESPACE" get runtimes.infrastructuremanager.kyma-project.io -o json > "$WORK/runtime-list.json"
  jq -e '.items | type == "array"' "$WORK/runtime-list.json" > /dev/null 2>>"$WORK/diagnostics.log" || die 'Cannot read Runtime inventory'
  jq '[.items[] | select(.metadata.deletionTimestamp == null) |
      {namespace:.metadata.namespace,name:.metadata.name,uid:.metadata.uid,runtimeID:.metadata.labels["kyma-project.io/runtime-id"]}] |
      sort_by(.namespace,.name)' "$WORK/runtime-list.json" > "$destination" 2>>"$WORK/diagnostics.log" || die 'Cannot prepare Runtime inventory'
  jq -e --arg namespace "$RUNTIME_CR_NAMESPACE" 'length > 0 and all(.[];
      .namespace == $namespace and ([.name,.uid,.runtimeID] | all(.[]; type == "string" and length > 0)))' \
      "$destination" > /dev/null 2>>"$WORK/diagnostics.log" || die 'Require nonempty eligible inventory with Runtime identities and runtime-ID labels'
}
check_runtime_inventory() {
  read_runtime_inventory "$WORK/runtime-inventory-current.json"
  cmp -s "$WORK/runtime-inventory.json" "$WORK/runtime-inventory-current.json" || die 'Runtime inventory changed; inspect state before another apply'
}
load_runtime_access() {
  local i runtime_id runtime_name runtime_uid previous count
  read_runtime_inventory "$WORK/runtime-inventory.json"
  count=$(jq -r 'length' "$WORK/runtime-inventory.json")
  printf 'Discovered %s eligible Runtimes in %s.\n' "$count" "$RUNTIME_CR_NAMESPACE"
  for ((i=0; i<count; i++)); do
    runtime_id=$(jq -r --argjson index "$i" '.[$index].runtimeID' "$WORK/runtime-inventory.json")
    runtime_name=$(jq -r --argjson index "$i" '.[$index].name' "$WORK/runtime-inventory.json")
    run_kubectl "$KUBECONFIG_FILE" -n "$RUNTIME_CR_NAMESPACE" get secret "kubeconfig-$runtime_id" -o json > "$WORK/kubeconfig-secret-$i.json"
    jq -er '.data.config | select(type == "string" and length > 0)' "$WORK/kubeconfig-secret-$i.json" 2>>"$WORK/diagnostics.log" |
      openssl base64 -d -A > "$WORK/runtime-$i-raw.yaml" 2>>"$WORK/diagnostics.log" || die 'Cannot decode Runtime kubeconfig Secret'
    run_kubectl "$WORK/runtime-$i-raw.yaml" config view --raw --minify > "$WORK/runtime-$i.yaml"
    run_kubectl "$WORK/runtime-$i.yaml" config view -o json > "$WORK/runtime-$i-binding.json"
    jq -e '(.contexts|length)==1 and (.clusters|length)==1 and (.users|length)==1 and
        .["current-context"]==.contexts[0].name and .contexts[0].context.cluster==.clusters[0].name and
        .contexts[0].context.user==.users[0].name and (.clusters[0].cluster.server|startswith("https://")) and
        (.clusters[0].cluster["insecure-skip-tls-verify"] // false)==false' \
        "$WORK/runtime-$i-binding.json" > /dev/null 2>>"$WORK/diagnostics.log" || die 'Runtime kubeconfig must retain a valid selected TLS binding'
    RUNTIME_FILES+=("$WORK/runtime-$i.yaml")
    run_kubectl "${RUNTIME_FILES[$i]}" get namespace kube-system -o json > "$WORK/runtime-$i-cluster.json"
    runtime_uid=$(identity "$WORK/runtime-$i-cluster.json")
    [[ "$runtime_uid" != "$CLUSTER_UID" ]] || die 'Runtime target must differ from KCP'
    for previous in "${RUNTIME_UIDS[@]-}"; do
      [[ "$runtime_uid" != "$previous" ]] || die 'Duplicate Runtime identity'
    done
    RUNTIME_UIDS+=("$runtime_uid")
    # Namespace UID establishes cluster identity; this GET separately checks CTB access.
    run_kubectl "${RUNTIME_FILES[$i]}" get clustertrustbundle "$RUNTIME_CTB" --ignore-not-found -o json > "$WORK/runtime-$i-copy-before.json"
    printf 'Check Runtime %s; UID: %s\n' "$runtime_name" "$runtime_uid"
  done
}

bundle_fingerprints() {
  local input=$1 prefix=$2 line inside=false count=0 cert
  : > "$prefix.hashes"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    if [[ "$inside" == false ]]; then
      if [[ "$line" == '-----BEGIN CERTIFICATE-----' ]]; then
        count=$((count + 1)); cert="$prefix-$count.pem"; inside=true
        printf '%s\n' "$line" > "$cert"
      elif [[ ! "$line" =~ ^[[:space:]]*$ ]]; then
        return 1
      fi
    else
      [[ "$line" != '-----BEGIN CERTIFICATE-----' ]] || return 1
      printf '%s\n' "$line" >> "$cert"
      if [[ "$line" == '-----END CERTIFICATE-----' ]]; then
        openssl x509 -in "$cert" -outform DER 2>>"$WORK/diagnostics.log" |
          openssl dgst -sha256 >> "$prefix.hashes" 2>>"$WORK/diagnostics.log" || return 1
        inside=false
      fi
    fi
  done < "$input"
  [[ "$inside" == false && $count -gt 0 ]] || return 1
  sort -u "$prefix.hashes" > "$prefix.set"
}
bundle_fingerprints "$INPUT_FILE" "$WORK/replacement" || die 'Require a complete certificate-only PEM bundle'
run_kubectl "$KUBECONFIG_FILE" get namespace kube-system -o json > "$WORK/cluster.json"
CLUSTER_UID=$(identity "$WORK/cluster.json")
printf 'Scope: shared KCP source; cluster UID: %s\n' "$CLUSTER_UID"
printf 'Target: ClusterTrustBundle %s; apply=%s\n' "$SOURCE_NAME" "$APPLY"
load_runtime_access
run_kubectl "$KUBECONFIG_FILE" get clustertrustbundle "$SOURCE_NAME" -o json > "$WORK/before.json"
UID_BEFORE=$(identity "$WORK/before.json")
version "$WORK/before.json" > /dev/null
jq -e '((.metadata.ownerReferences // []) | length == 0)' "$WORK/before.json" > /dev/null 2>>"$WORK/diagnostics.log" || die 'Use owning workflow for controller-managed source'
jq -j '.spec.trustBundle' "$WORK/before.json" > "$WORK/current.pem" 2>>"$WORK/diagnostics.log" || die 'Cannot read current bundle'
bundle_fingerprints "$WORK/current.pem" "$WORK/current" || die 'Cannot parse current bundle for retention check'
while IFS= read -r fingerprint; do
  grep -Fqx -- "$fingerprint" "$WORK/replacement.set" || die 'Bundle must retain every current CA; old-CA removal is operator-owned'
done < "$WORK/current.set"
jq -n --slurpfile source "$WORK/before.json" --rawfile ca "$INPUT_FILE" \
  '{metadata:{uid:$source[0].metadata.uid,resourceVersion:$source[0].metadata.resourceVersion},spec:{trustBundle:$ca}}' \
  > "$WORK/patch.json" 2>>"$WORK/diagnostics.log" || die 'Cannot prepare CA data patch'
check_runtime_inventory
if [[ "$APPLY" == false ]]; then
  run_kubectl "$KUBECONFIG_FILE" patch clustertrustbundle "$SOURCE_NAME" --type=merge --patch-file "$WORK/patch.json" --dry-run=server -o json > "$WORK/preview.json"
  printf 'Preview passed; no source change persisted. Review target before using --apply.\n'
  exit 0
fi
if jq -e --slurpfile expected "$WORK/patch.json" '.spec.trustBundle == $expected[0].spec.trustBundle' \
    "$WORK/before.json" > /dev/null 2>>"$WORK/diagnostics.log"; then
  printf 'Source already matches requested CA data; skipping patch and verifying Runtime copies.\n'
else
  run_kubectl "$KUBECONFIG_FILE" patch clustertrustbundle "$SOURCE_NAME" --type=merge --patch-file "$WORK/patch.json" -o json > "$WORK/response.json"
fi
run_kubectl "$KUBECONFIG_FILE" get clustertrustbundle "$SOURCE_NAME" -o json > "$WORK/after.json"
[[ "$(identity "$WORK/after.json")" == "$UID_BEFORE" ]] || die 'Source identity changed; do not claim success or retry blindly'
jq -e --slurpfile expected "$WORK/patch.json" '.spec.trustBundle == $expected[0].spec.trustBundle' \
  "$WORK/after.json" > /dev/null 2>>"$WORK/diagnostics.log" || die 'Source data verification failed'
printf 'Source CA data verified; waiting for discovered Runtime CTB copies.\n'
while [[ $SECONDS -lt $DEADLINE ]]; do
  complete=true
  for ((i=0; i<${#RUNTIME_FILES[@]}; i++)); do
    run_kubectl "${RUNTIME_FILES[$i]}" get namespace kube-system -o json > "$WORK/runtime-$i-cluster-after.json"
    [[ "$(identity "$WORK/runtime-$i-cluster-after.json")" == "${RUNTIME_UIDS[$i]}" ]] || die 'Runtime identity changed during verification'
    run_kubectl "${RUNTIME_FILES[$i]}" get clustertrustbundle "$RUNTIME_CTB" --ignore-not-found -o json > "$WORK/runtime-$i-copy.json"
    if ! jq -e --slurpfile expected "$WORK/patch.json" '.spec.trustBundle == $expected[0].spec.trustBundle' \
        "$WORK/runtime-$i-copy.json" > /dev/null 2>>"$WORK/diagnostics.log"; then complete=false; fi
  done
  if [[ "$complete" == true ]]; then
    run_kubectl "$KUBECONFIG_FILE" get clustertrustbundle "$SOURCE_NAME" -o json > "$WORK/source-final.json"
    [[ "$(identity "$WORK/source-final.json")" == "$UID_BEFORE" ]] || die 'Source identity changed during Runtime verification'
    jq -e --slurpfile expected "$WORK/patch.json" '.spec.trustBundle == $expected[0].spec.trustBundle' \
      "$WORK/source-final.json" > /dev/null 2>>"$WORK/diagnostics.log" || die 'Source data changed during Runtime verification'
    check_runtime_inventory
    printf 'PASS: source and all discovered Runtime CTB copies match.\n'
    printf 'Mounted workload CA data and HTTPS trust NOT VERIFIED; check manually before retirement.\n'
    printf 'Protected snapshot: %s/before.json\n' "$WORK"
    exit 0
  fi
  sleep 1
done
die 'Runtime CA data checks timed out; inspect source and state before another apply'
