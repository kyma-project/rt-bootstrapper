# Rotation runbook: us50

Registry credentials, webhook certificate/key renewal, and CA-bundle rotation. The CA procedure applies to us50 only.

## 1. Prepare

1. Store kubeconfigs and credential files outside Git. Use `0700` for directories and `0600` for files. Record the provider instance and owning secret-store, CI/CD, or configuration entries used by this landscape; mark unused locations as not applicable. Use the registry and CA scripts only for manually managed source objects. Otherwise, update the owning workflow.
2. Copy `rotate-registry-credentials.sh`, `renew-webhook-certificate.sh`, and `rotate-ca-bundle.sh` from this directory into `~/rt-bootstrapper-rotation/`. Run all commands below from your home directory (`~`).

Replace every `/absolute/path/to/...` placeholder with the actual readable file path before running. `KCP_KUBECONFIG` is the only variable exported by this runbook: the absolute path to your approved **KCP** kubeconfig, not a Runtime kubeconfig. All other inputs are supplied directly as command arguments.

```bash
cd ~
export KCP_KUBECONFIG="/absolute/path/to/kcp-kubeconfig.yaml"
```

### Run an action

1. **Preview first.** Replace the placeholders as described in the relevant section, then run its command without `--apply`. Preview checks the proposed change but does not update cluster resources.
2. **Check the target, then apply.** Confirm that you selected the correct kubeconfig and that the printed resource names are the ones you intend to update. If anything is wrong, stop and correct the command. Otherwise, run the same command again with `--apply` added.
3. **Wait for the result.** The script performs the change and waits for the checks described in that section. The default time limit is five minutes. Add `--timeout 600` to allow ten minutes. Do not start another invocation while the first is running.

For registry and CA changes, Infrastructure Manager (KIM) and Runtime Bootstrapper (RTB) copy the updated KCP data to Runtime clusters. The scripts check those copies; they do not edit them.

### If a command fails or times out

A failure does **not** mean that nothing changed. The update may have succeeded while the subsequent checks failed. The script does not roll back the change. Inspect the affected objects before deciding what to do next.

- **Registry or CA:** Use the same unchanged input file and target names if you rerun with `--apply`. If the KCP source already contains that file's data, the script skips the source update and checks the Runtime copies again. If the source data differs, the rerun will attempt to update it.
- **Webhook certificate:** Do not rerun `--apply` just to check progress; it can request another renewal. Check the Certificate status and TLS Secret described in section 3 before deciding whether another renewal is needed.

KCP source changes affect all consumers. Registry/CA scripts discover all non-deleting Runtime CRs in `kcp-system` and obtain their access from KCP Secrets. Every discovered Runtime must be accessible. Registry checks the master Secret and existing namespace copies automatically. Use `--help` for namespace overrides and other options.

## 2. Registry credentials

1. Obtain replacement credentials through the landscape's registry-provider procedure and update the applicable authoritative entries recorded above. Keep the old credentials valid. Save the complete Docker configuration as a protected JSON file and supply its path with `--docker-config`. With `--apply`, the script updates `.dockerconfigjson` in the KCP source Secret. KIM/RTB update Runtime copies automatically; do not edit those copies manually.
2. Confirm deployed names. The script has these defaults:

| Optional override | Default | Meaning |
| --- | --- | --- |
| `--secret NAME` | `rt-bootstrapper-registry-credentials` | KCP source Secret to update, in `kcp-system` by default. |
| `--runtime-secret-name NAME` | `skr-registry-credentials` | Runtime registry Secret copies to verify; master namespace is `kyma-system` by default. |

If your names match the defaults, omit both options and preview:

```bash
bash ~/rt-bootstrapper-rotation/rotate-registry-credentials.sh \
  --kubeconfig "$KCP_KUBECONFIG" --docker-config "/absolute/path/to/dockerconfig-new.json"
```

**If a deployed name differs from its default, provide the corresponding optional parameter with your actual name.** Add only the option that differs. This example overrides both; replace the two quoted names with the actual KCP source and Runtime destination Secret names:

```bash
bash ~/rt-bootstrapper-rotation/rotate-registry-credentials.sh \
  --kubeconfig "$KCP_KUBECONFIG" --docker-config "/absolute/path/to/dockerconfig-new.json" \
  --secret "your-kcp-secret-name" --runtime-secret-name "your-runtime-secret-name"
```

3. After reviewing preview, repeat with `--apply`. Expect **`PASS: source and all discovered Runtime Secret copies match.`**
4. Manually verify fresh image pulls using the new credentials before revoking the old credentials through the provider. Then confirm that the old credentials are rejected.

## 3. Webhook certificate and key

1. Select one approved Runtime. Default Certificate: `kyma-system/rt-bootstrapper-kyma`; TLS Secret: `rt-bootstrapper-webhook-cert`. Gardener generates replacement certificate/key into that Secret; no new credential file or direct Secret update is needed.
2. Preview with the protected kubeconfig file for that approved Runtime, supplied inline (not `KCP_KUBECONFIG`):

```bash
bash ~/rt-bootstrapper-rotation/renew-webhook-certificate.sh \
  --kubeconfig "/absolute/path/to/approved-runtime-kubeconfig.yaml"
```

3. After reviewing preview, repeat with `--apply`. Expect **`Certificate/Secret data renewal verified`**. Do not request another renewal while waiting.
4. The script checks that the Certificate is Ready, the renewal request is cleared, and the TLS Secret data has changed. It also checks that the resource identities and Certificate-to-Secret binding are unchanged. Gardener issues the certificate. Manually verify the replacement TLS certificate on every webhook replica and that the API server trusts it before continuing. Use the owning workflow for CSR-based key replacement.

## 4. Trusted CAs

1. Prepare a protected `overlap.pem` containing every current CA plus operator-approved new CAs. The script uses the file contents unchanged and refuses to remove any current CA. PEM parsing and fingerprint checks enforce retention only; they do not validate certificate details or prove that TLS connections work.

With `--apply`, the script updates `spec.trustBundle` in the KCP source ClusterTrustBundle (CTB). KIM updates the Runtime CTBs. Use the owning workflows for dependent service certificate/key changes; this script does not rotate them.

Replace `source-ctb-name` with the deployed KCP CTB name and `runtime-ctb-name` with the destination CTB name on the Runtimes. Both `--ctb` and `--runtime-ctb` are required. The `--bundle` path must point to the protected complete overlap PEM file. Preview:

```bash
bash ~/rt-bootstrapper-rotation/rotate-ca-bundle.sh \
  --kubeconfig "$KCP_KUBECONFIG" --ctb "source-ctb-name" --bundle "/absolute/path/to/overlap.pem" \
  --runtime-ctb "runtime-ctb-name"
```

2. After reviewing preview, repeat with `--apply`. Runtime CTB-read access is checked before mutation; cluster-identity checks remain separate. Expect **`PASS: source and all discovered Runtime CTB copies match.`** This proves data equality, not working certificate chains.
3. Manually verify mounted CA data and workload HTTPS with both chains. Migrate all dependent services and consumers before retiring a CA.
4. **Old-CA removal is operator-owned, not part of this scripted workflow.** After confirming new-CA HTTPS works for every affected consumer and no dependency still requires old trust, the operator must manually remove the old CA from the authoritative bundle through the landscape's owning configuration/deployment workflow. Retain every other required CA. KIM/RTB propagate the resulting KCP source update; do not delete the CTB resource or edit Runtime copies directly.
5. After manual removal, verify source/Runtime bundles and mounted workload trust, new-chain HTTPS success and old-only chain rejection. Do not reapply the obsolete overlap bundle. Removing old trust before migration is complete can break TLS.
