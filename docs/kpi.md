# Runtime Bootstrapper Key Performance Indicators (KPIs)

This document defines the Key Performance Indicators (KPIs) for the Runtime Bootstrapper (RT Bootstrapper). It specifies what each KPI measures, why it was chosen, how it is measured technically, and what actions must be taken when a threshold is breached.

## Purpose and Principles

These KPIs track RT Bootstrapper's technical performance, reliability, scalability, and product health using observable production signals. They establish a shared understanding across the RT Bootstrapper team, stakeholders (Varban, Artur), and dependent teams (KIM, KLM), and define concrete action plans for threshold breaches — not just thresholds.

**Only KPIs fully under RT Bootstrapper's own control are included.** KPIs influenced by external systems (Gardener, KIM, third-party services) or other teams are excluded to keep accountability unambiguous. Where external factors affect RT Bootstrapper's health, they are captured in the action plans of the relevant KPIs.

KPIs are reviewed quarterly and updated whenever architectural changes affect what is measurable or relevant.

## KPI Overview

The table below gives a concise overview of all KPIs. The ID in each row links to the full definition, thresholds, and action plans in the KPI Details section below.

- **What is measured** – the technical signal being tracked.
- **What it represents** – the operational or product-level meaning of that signal.
- **Business value** – why this matters from a customer and business perspective.

| ID | KPI Name | Category | What is measured | What it represents | Business value |
|----|----------|----------|------------------|--------------------|----------------|
| [KPI-1](#kpi-1--webhook-availability) | Webhook Availability | Reliability | Percentage of admission requests that receive a valid response over a rolling 30-day window | Whether the webhook is reachable and functioning | RT Bootstrapper uses `failurePolicy: Ignore`; downtime causes silent misconfiguration — Pods admitted without required mutations run with wrong registries, missing CA certificates, or missing FIPS flags. |
| [KPI-2](#kpi-2--pod-mutation-success-rate) | Pod Mutation Success Rate | Reliability | Percentage of opted-in Pods stamped with the `modified` annotation over a rolling 24-hour window | Whether RT Bootstrapper is actually mutating the Pods it is supposed to mutate | Gaps between opted-in Pods and mutated Pods mean workloads run misconfigured — wrong image registry, missing TLS trust, or absent FIPS flags — often silently and without immediate user-visible failure. |
| [KPI-3](#kpi-3--secret-sync-drift) | Secret Sync Drift | Reliability | Number of namespaces where the `registry-credentials` Secret is absent or stale at any point in time | Whether the Secret sync controller is keeping all namespaces up to date | A missing Secret causes `ImagePullBackOff` for every workload in that namespace — a hard failure affecting both Kyma module Pods and customer workloads. |
| [KPI-4](#kpi-4--webhook-admission-latency-p99) | Webhook Admission Latency p99 | Performance | 99th-percentile round-trip latency of a single webhook admission call, over a rolling 5-minute window | How fast RT Bootstrapper responds to the Kubernetes API server | The webhook is called synchronously on every Pod creation. High latency delays Pod scheduling, cascading into slow Kyma module rollouts, slow runtime provisioning, and degraded CI/CD throughput. |
| [KPI-5](#kpi-5--webhook-error-rate) | Webhook Error Rate | Performance | Percentage of admission requests returning HTTP 5xx or timing out, over a rolling 1-hour window | Whether the webhook is processing requests without crashing or panicking | Because `failurePolicy: Ignore` masks errors at the cluster level, the webhook error rate is the only direct signal of coding defects in the mutation logic. |
| [KPI-6](#kpi-6--secret-sync-reconciliation-latency-p95) | Secret Sync Reconciliation Latency p95 | Performance | p95 time from namespace creation to the `registry-credentials` Secret being present and correct | How quickly new namespaces receive credentials after creation | Automated provisioning often deploys Pods immediately after namespace creation. A slow Secret sync causes immediate `ImagePullBackOff` before the first workload can start. |
| [KPI-7](#kpi-7--component-availability-pod-uptime) | Component Availability (Pod Uptime) | Availability | Percentage of time the RT Bootstrapper Deployment has at least one Ready Pod, over a rolling 30-day window | Whether RT Bootstrapper is running and capable of processing requests | Any downtime causes silent mutation gaps and FIPS compliance gaps. The high PriorityClass should prevent eviction; unexpected restarts indicate resource or application bugs. |
| [KPI-8](#kpi-8--test-coverage) | Test Coverage | Code Quality | Percentage of RT Bootstrapper Go code covered by unit and integration tests (CI measurement) | The team's ability to detect regressions before they reach production | RT Bootstrapper's correctness guarantees — idempotent mutations, correct annotation evaluation, valid TLS handling — are non-trivial and regression-prone. Low coverage means defects ship silently. |
| [KPI-9](#kpi-9--critical-open-bug-age) | Critical Open Bug Age | Code Quality | Age of open GitHub Issues labelled `priority/critical` or `priority/high` without a merged fix | Whether the team is addressing high-priority defects promptly | RT Bootstrapper runs at cluster admission level; an unresolved critical bug affects every Pod created in a Kyma runtime. Without an explicit KPI, high-priority bugs accumulate behind feature work. |
| [KPI-10](#kpi-10--mean-time-to-recovery-mttr) | Mean Time to Recovery (MTTR) | Code Quality | Rolling 90-day average time from incident declaration to confirmed resolution | The team's ability to recover from production issues | RT Bootstrapper incidents silently affect workloads without immediately visible failures, so a high MTTR amplifies the scope of every incident. It drives investment in runbooks, tooling, and automated recovery. |

## KPI Details

### KPI-1 — Webhook Availability

**Definition:** Percentage of admission requests during which the RT Bootstrapper webhook returns a valid admission response (permit or denial) over a rolling 30-day window. A "failed" request is one that times out or returns HTTP 5xx — not a deliberate admission denial due to invalid configuration.

**Why this KPI:** The webhook uses `failurePolicy: Ignore`, which means unresponsiveness causes Pods to be admitted without required mutations — missing image-pull Secrets, missing CA certificates, and missing FIPS flags. This is a silent degradation: workloads appear healthy but are running in a misconfigured state. Availability is therefore the foundation on which all correctness guarantees rest.

**How to measure:**
```promql
# Availability (rolling 30-day window)
1 - (
  sum(rate(controller_runtime_webhook_requests_total{code!~"2.."}[30d]))
  /
  sum(rate(controller_runtime_webhook_requests_total[30d]))
)
```

Use a multi-window burn-rate alerting approach (1 h and 6 h error rates) to detect short bursts and slow degradation.

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | ≥ 99.9% | Webhook is reliably reachable |
| Warning | 99.5% – 99.9% | Elevated failure rate; investigate before it widens |
| Critical | < 99.5%, or any window with 0 Ready replicas | Active outage; all Pod mutations are silently skipped |

**Actions — Warning:** Identify the affected time window using burn-rate alert metadata. Check Pod events and logs for OOM kills, CrashLoops, or certificate errors. Review recent deployments or ConfigMap changes.

**Actions — Critical:** Declare incident. Page on-call engineer. Use Kubernetes audit logs to identify all Pods created during the degraded window, then re-deploy them to apply missing mutations. Roll back the last deployment or configuration change if correlated.

---

### KPI-2 — Pod Mutation Success Rate

**Definition:** Percentage of admitted Pods stamped with the `rt-bootstrapper.kyma-project.io/modified: "true"` annotation among all Pods expected to be mutated (opted in via `namespaceFeatures` configuration or namespace/Pod-level annotation), measured over a rolling 24-hour window.

**Why this KPI:** This is the primary correctness KPI — it directly answers "Is RT Bootstrapper actually doing its job?" Gaps mean workloads may be pulling images from the wrong registry, missing CA certificates, or running without FIPS flags. Silent gaps are particularly dangerous because the workload appears healthy while violating compliance and operational requirements.

**How to measure:**
```promql
# Mutation success rate (rolling 24-hour window)
sum(rate(rt_bootstrapper_webhook_mutations_total{outcome="modified"}[24h]))
/
sum(rate(rt_bootstrapper_webhook_mutations_total[24h]))
* 100
```

Alternatively: periodically compare `kubectl get pods -A -l rt-bootstrapper.kyma-project.io/modified=true` against the expected opted-in Pod set.

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | 100% | Every opted-in Pod receives the required mutations |
| Warning | Any opted-in Pod missing the annotation | Potential mutation gap; cross-reference with KPI-1 downtime |
| Critical | < 98%, or a sustained gap across an entire namespace | Systemic mutation failure; workloads are running misconfigured at scale |

**Actions — Warning:** Cross-reference with KPI-1 (webhook availability) degradation windows — the Pod may have been created during an outage. If the webhook was healthy, verify namespace annotation or `namespaceFeatures` configuration. Restart affected Pods if safe to do so.

**Actions — Critical:** Declare incident. Halt new Kyma module rollouts until root cause is identified. Identify all un-modified Pods using audit logs and perform a controlled rolling restart of affected namespaces. Escalate to KIM team if the cause is a ConfigMap misconfiguration.

---

### KPI-3 — Secret Sync Drift

**Definition:** Number of namespaces where the `registry-credentials` Secret is absent or has content different from the master copy in `kyma-system`, at any point in time. The healthy state is zero.

**Why this KPI:** The Secret sync controller mirrors image-pull credentials to every namespace. A namespace without the Secret causes `ImagePullBackOff` for every workload deployed there — a hard failure, not a degraded-mode failure. Drift can occur after a controller crash, transient API error, or when a new namespace is created faster than the reconciler reacts.

**How to measure:**
```promql
# Out-of-sync namespace count (gauge from Secret sync controller)
rt_bootstrapper_secret_sync_out_of_sync_namespaces
```

Alternatively: periodic scan comparing Secret checksums across all namespaces.

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | 0 namespaces | All namespaces have an up-to-date copy |
| Warning | 1–3 namespaces out of sync | Transient drift; controller should self-heal shortly |
| Critical | > 3 namespaces, or any namespace persistently out of sync | Controller is not recovering; workloads are actively failing |

**Actions — Warning:** Verify the Secret sync controller Pod is running and reconciling. Check controller logs for API server throttling (429 errors) or other transient errors. Trigger a manual reconciliation by touching the master Secret in `kyma-system`.

**Actions — Critical:** Declare incident. Identify workloads in affected namespaces currently in `ImagePullBackOff`. Manually push the Secret to affected namespaces as immediate remediation. Investigate root cause: controller crash, network partition, or API server outage.

---

### KPI-4 — Webhook Admission Latency p99

**Definition:** The 99th-percentile round-trip latency of a single webhook admission call, measured from when the Kubernetes API server sends the `AdmissionReview` request to when it receives the response, over a rolling 5-minute window.

**Why this KPI:** The webhook is called synchronously on every Pod creation. High latency directly delays Pod scheduling, cascading into slow Kyma module rollouts, slow runtime provisioning, and degraded CI/CD throughput. The architecture reads the ConfigMap on every invocation (ADR-004), so latency spikes also reveal API server pressure or network degradation.

**How to measure:**
```promql
# p99 admission latency (rolling 5-minute window)
histogram_quantile(0.99,
  rate(controller_runtime_webhook_latency_seconds_bucket[5m])
)
```

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | ≤ 200 ms | Pod scheduling is not impacted by webhook latency |
| Warning | 200 ms – 500 ms | Elevated latency; Pod scheduling is noticeably delayed |
| Critical | > 500 ms | Severe latency; Kyma module rollouts and runtime provisioning are stalling |

**Actions — Warning:** Profile the webhook handler to identify whether the delay is in ConfigMap GET, image rewriting, or Pod spec manipulation. Check API server latency (`apiserver_request_duration_seconds`) and confirm the webhook Pod is not CPU-throttled.

**Actions — Critical:** Declare incident. If ConfigMap GET latency is the bottleneck, evaluate switching to the informer-based in-process cache described in ADR-004. If the bottleneck is queue saturation, scale up Deployment replicas. Alert KIM team if the cluster's API server is the root cause.

---

### KPI-5 — Webhook Error Rate

**Definition:** Percentage of admission requests returning HTTP 5xx or timing out, excluding intentional admission denials due to invalid ConfigMap content (which is correct behaviour per QS-4), over a rolling 1-hour window.

**Why this KPI:** Because `failurePolicy: Ignore` masks errors at the cluster level, the webhook error rate is the only direct signal of coding defects in the mutation logic. Even low absolute rates in a specific feature path or namespace indicate a systematic problem.

**How to measure:**
```promql
# Error rate (rolling 1-hour window)
sum(rate(controller_runtime_webhook_requests_total{code=~"5.."}[1h]))
/
sum(rate(controller_runtime_webhook_requests_total[1h]))
* 100
```

Break down by feature label (image registry, FIPS, trust bundle, pull secret) for root-cause isolation.

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | ≤ 0.1% | Webhook processing is stable |
| Warning | 0.1% – 1.0% | Elevated error rate in one or more code paths |
| Critical | > 1.0% | Widespread errors; mutations are unreliable |

**Actions — Warning:** Check logs for panic stack traces or unhandled errors. Identify the feature type or namespace triggering errors using label breakdown. Deploy a hotfix if the error is isolated to a single code path.

**Actions — Critical:** Declare incident. Roll back to the previous stable release if errors are widespread and caused by a recent deployment. File a priority bug with a reproduction case. Add a targeted E2E test to cover the failure scenario before the next release.

---

### KPI-6 — Secret Sync Reconciliation Latency p95

**Definition:** p95 time from namespace creation to the `registry-credentials` Secret being present and correct in that namespace, measured across all namespace creation events per day.

**Why this KPI:** Automated provisioning often deploys Pods immediately after namespace creation. If the Secret has not yet been synced, the Pod fails with `ImagePullBackOff`. This KPI validates the timeliness guarantee that new namespaces receive credentials before their first Pod is scheduled.

**How to measure:**
```promql
# p95 Secret sync latency (seconds)
histogram_quantile(0.95,
  rate(rt_bootstrapper_secret_sync_latency_seconds_bucket[1d])
)
```

The histogram captures the delta between namespace creation timestamp and Secret write completion timestamp.

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | ≤ 5 s | Credentials arrive well before the first Pod is scheduled |
| Warning | 5 s – 15 s | Slow sync; risk of `ImagePullBackOff` for fast-deploying workloads |
| Critical | > 15 s | Sync is too slow; workloads in new namespaces are actively failing |

**Actions — Warning:** Check controller queue depth and processing backlog. Verify namespace creation events are delivered promptly to the controller (no watch lag). Look for CPU throttling or API server rate limiting in controller logs.

**Actions — Critical:** Declare incident. Increase controller resource limits. Review whether the `SecretSyncInterval` needs to be reduced as a stopgap. Investigate whether a Namespace admission webhook that pre-populates the Secret is warranted for high-churn environments.

---

### KPI-7 — Component Availability (Pod Uptime)

**Definition:** Percentage of time the RT Bootstrapper Deployment has at least one Ready Pod, measured over a rolling 30-day window.

**Why this KPI:** Pod uptime is the operational health proxy watched by the on-call team and a prerequisite for webhook availability (KPI-1). Any downtime causes silent mutation gaps and FIPS compliance gaps. The high PriorityClass (value: 2,100,000) should prevent eviction under cluster load; unexpected restarts indicate resource limit misconfiguration, OOM conditions, or application bugs.

**How to measure:**
```promql
# Rolling 30-day availability
avg_over_time(
  max(kube_deployment_status_replicas_available{deployment="rt-bootstrapper-controller-manager"}) > bool 0
[30d:])
* 100
```

Correlate with `kube_pod_container_status_restarts_total` to track restart frequency.

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | ≥ 99.9% over 30 days | Component is reliably available |
| Warning | 99.5% – 99.9%, or > 2 Pod restarts in a rolling window | Elevated restarts or brief outage; investigate before it widens |
| Critical | < 99.5%, or any window with 0 Ready replicas | Full outage; all mutations are silently skipped |

**Actions — Warning:** Review Pod restart history via `kubectl describe pod`. Check for OOM kills (`OOMKilled` in `lastState`) and adjust memory limits if confirmed. Verify the PriorityClass is applied correctly.

**Actions — Critical:** Initiate incident response. If OOM kills are persistent, increase memory limits immediately and file a resource sizing ticket. If the PriorityClass has been removed or downgraded, restore it immediately. Investigate whether a cluster control plane degradation is the root cause.

---

### KPI-8 — Test Coverage

**Definition:** Percentage of RT Bootstrapper Go code (excluding generated files and test files themselves) covered by unit and integration tests.

**Why this KPI:** RT Bootstrapper's correctness guarantees — idempotent mutations, correct annotation evaluation, valid TLS handling — are non-trivial and regression-prone. Low coverage in mutation paths, error recovery branches, or idempotency guards means defects ship silently.

**How to measure:**

Run in CI on every pull request:
```bash
go test ./... -coverprofile cover.out
go tool cover -func cover.out
```

Coverage is reported per package and as an aggregate. Special attention to: webhook mutation paths, idempotency guards, Secret sync controller, and certificate rotation callback.

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | ≥ 80% | Healthy coverage across all critical paths |
| Warning | 70% – 79%, or `internal/webhook/v1/` < 75% | Coverage slipping; add tests before next feature |
| Critical | < 70% | Coverage too low; regressions will ship undetected |

**Actions — Warning:** Review recent PRs that reduced coverage. Focus new tests on idempotency edge cases, error recovery in Secret sync, `certwatcher` callback logic, and annotation precedence evaluation.

**Actions — Critical:** Freeze new feature work until coverage exceeds 70%. Assign uncovered blocks as sprint tasks and treat as a quality incident.

---

### KPI-9 — Critical Open Bug Age

**Definition:** Age of open GitHub Issues labelled `priority/critical` or `priority/high` without a merged fix, measured from issue creation to PR merge or issue close.

**Why this KPI:** RT Bootstrapper runs at cluster admission level; an unresolved critical bug affects every Pod created in a Kyma runtime. Without an explicit KPI, high-priority bugs accumulate behind feature work.

**How to measure:** GitHub Issues with the relevant priority labels in this repository. Reported as median and maximum open age at the weekly team review.

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | ≤ 5 business days | Issues are addressed promptly |
| Warning | > 5 business days without an assignee or active fix | Bug is at risk of drifting indefinitely |
| Critical | > 10 business days, or any critical bug stalled without progress | Accountability gap; requires escalation |

**Actions — Warning:** Assign the bug to a specific engineer at the next standup. Break the fix into a minimally scoped PR to avoid stalling.

**Actions — Critical:** Escalate to team lead. Re-evaluate whether the priority label is accurate — if it truly is critical, it displaces sprint work. Document the blocker explicitly if an external dependency is causing the delay.

---

### KPI-10 — Mean Time to Recovery (MTTR)

**Definition:** Rolling 90-day average time from incident declaration (or critical alert firing) to the point the affected KPI returns within its normal threshold.

**Why this KPI:** RT Bootstrapper incidents — webhook downtime, mutation gaps, FIPS non-compliance — silently affect workloads without immediately visible failures, so a high MTTR amplifies the scope of every incident. It also drives investment decisions: a consistently high MTTR signals a need for better runbooks, on-call tooling, or automated recovery mechanisms.

**How to measure:** Incident records (GitHub Issues tagged `incident` or equivalent tracking). Measured from the timestamp of the first alert or incident declaration to confirmed resolution. Reported as a rolling 90-day average.

**Thresholds:**

| Level | Value | Meaning |
|-------|-------|---------|
| Target | ≤ 4 h | Incidents are resolved quickly with minimal blast radius |
| Warning | 4 h – 8 h | Recovery is slow; investigate bottlenecks in diagnosis or remediation |
| Critical | > 8 h, or a single incident unresolved for an extended period | Systemic gap in runbooks, alerting, or on-call response |

**Actions — Warning:** Review the last 3 incidents: which step took the most time? If diagnosis was slow, invest in better dashboards, alerting context, or runbooks. If remediation was slow, identify which manual steps could be automated or pre-approved.

**Actions — Critical:** Hold a dedicated retrospective. Identify systemic gaps: missing runbook, insufficient alerting, unclear on-call responsibility, or external dependency. Create follow-up tasks with owners and due dates.

---

## Review Process and Stakeholder Alignment

### Regular KPI Review

The team conducts a quarterly KPI review covering the following:

- **Status review** — traffic-light status for all KPIs against their targets.
- **Trend analysis** — which KPIs are improving, stable, or degrading over time?
- **Action item follow-up** — were action items from the previous quarter completed?
- **Stakeholder session** — Varban and Artur are invited to the quarterly review to:
  - Validate that the KPIs still reflect business objectives and regulatory requirements.
  - Raise new requirements or adjust thresholds based on customer feedback.
  - Review open incidents and their resolution quality.

In addition, a weekly dashboard review is conducted during the team sync to catch emerging issues early.

| Activity | Frequency | Owner |
|----------|-----------|-------|
| KPI dashboard review | Weekly (team sync) | RT Bootstrapper team lead |
| Quarterly KPI review (full) | Quarterly | RT Bootstrapper team + Varban + Artur |
| Threshold review | Quarterly | RT Bootstrapper team + Varban + Artur |
| Alert rule validation | Each RT Bootstrapper release | On-call engineer |
| KPI document update | As architecture changes | PR author + reviewer |

### Stakeholders

| Stakeholder | Role | Interest |
|-------------|------|---------|
| Varban | Management | Business impact, escalation thresholds, customer SLA alignment |
| Artur | Management | Product health, roadmap prioritization, incident response expectations |
| RT Bootstrapper team | Engineering | Technical accuracy, measurability, operational feasibility |
| KIM team | Dependent service | Relies on RT Bootstrapper to correctly configure every provisioned runtime |
| KLM team | Dependent service | Module Pod mutations depend on RT Bootstrapper functioning correctly |
| SRE / Platform Ops | Operations | Alert fatigue, actionability, on-call response clarity |

### Feedback Loop

This document is a living specification. Changes to KPI definitions, thresholds, or action plans must proceed as follows:

- Proposed as a pull request to this file.
- Reviewed by at least one team member and one stakeholder (Varban or Artur) before merging.
- Announced to the team at the next standup after merging.

### Continuous Improvement Commitment

The KPIs defined here support continuous improvement in the following ways:

- **Proactive issue identification:** Real-time alerting on warning thresholds catches degradation before it becomes customer-visible.
- **Transparency across teams:** The shared dashboard and quarterly review ensure reliability and correctness are visible to all stakeholders, not just engineers.
- **Learning from incidents:** MTTR tracking and post-mortems feed directly into improvements to runbooks, alerting, and architecture.
- **Shared understanding:** KPI definitions, measurement methods, and action plans are documented here so any team member can interpret a metric consistently and act without ambiguity.

KPI thresholds marked as "Target" represent the agreed operating standard. Breaching a "Warning" threshold does not require escalation to management unless the condition persists beyond the stated action window. Breaching a "Critical" threshold triggers the standard incident process; stakeholder communication is handled by the on-call engineer on a case-by-case basis.

## References

- [Requirements and Goals](contributor/01-01-requirements-and-goals.md)
- [Quality Requirements](contributor/01-09-quality-requirements.md)
- [Risks and Technical Debt](contributor/01-10-risks-and-technical-debt.md)
- [ADR Index](contributor/adr/README.md) — ADR-001 through ADR-007 for architectural decisions that inform KPI thresholds
