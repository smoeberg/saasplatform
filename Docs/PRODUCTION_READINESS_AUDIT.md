# Production-readiness audit — 2027-01-01

## Status and scope

This is an initial static audit of the repository at `main` commit `235b8e7727d271d8398fb378dfc4e0e8e31ec6ee`, performed on 2027-01-01. It is not a production approval, penetration test, live-cluster validation, or proof that the documented workflows pass. No production credentials, infrastructure, or tenant data were accessed.

The repository describes a two-plane SaaS tenant platform: SellYourSaaS/Dolibarr remains the customer, subscription, billing and support system of record; native deployment is intended for lower-risk applications; Kubernetes namespaces and per-tenant databases are intended for Dolibarr ERP tenants. The README marks phases 1a–1c complete and phase 2 (production) not started.

## Executive assessment

**Not production-ready on the evidence currently available.** The architecture and automation are substantial, but the repository currently has unresolved credential exposure history, a non-merged security/remediation PR, CI paths that can mask failures, and no evidence in this review of a completed production environment or successful end-to-end production acceptance.

## Findings

### P0 — Resolve possible credential exposure before any production use

- Open PR #1, `oprydning/repo-fund`, removes `Infrastructure/velero/velero-credentials` from the current tree, adds an example file and ignores credential files. It also creates dummy credentials for the S3 mock in CI.
- The PR explicitly warns that the file remains in Git history. If the committed values were ever real Wasabi credentials, revoke/rotate them immediately. Removing a file in a later commit does not invalidate a leaked key.
- Confirm whether the exposed values were real, whether they were ever active, and whether any other secrets were committed. Do not copy secret values into issues, logs, or this report.
- Review PR #1 and merge its safe cleanup only after verifying its CI and contents. History rewriting/secret purge should be considered only after rotation and coordination with all clones/forks.

**Acceptance:** credentials in the current tree are examples/placeholders only; all potentially exposed live credentials are rotated/revoked; repository history and CI artifacts have been assessed; secret scanning is enabled.

### P1 — CI currently does not provide a trustworthy release gate

Static review of `.github/workflows/integration-tests.yml` and `.github/workflows/erp-tenant-ci.yml` found:

- The broad integration workflow is scheduled/manual, not triggered for pull requests.
- Several deployment, backup and restore commands in integration/canary/backup jobs are followed by `|| true`, allowing failures to be ignored.
- The protocol-test branch currently runs the same integration script with `|| true`, so it cannot reliably signal a regression.
- The ShellCheck step reports findings with `|| echo`, which makes lint warnings non-blocking.
- The most recent workflow run visible during this audit (`integration-tests`, run 88, 2026-12-23) concluded `failure`. The job logs and root cause have not yet been fully diagnosed here.

**Acceptance:** PR-required checks cover shell lint, Helm lint/template validation, deterministic unit tests and the intended k3d integration suite; no critical deployment/backup/restore assertion is swallowed; CI is green on the exact merge candidate SHA.

### P1 — Production phase is described, but its readiness is not evidenced

The phase 2 guide describes canary rollout, Prometheus/Grafana/Loki, backup, production k3s/native environments and SellYourSaaS integration. The existence of a guide/configuration is not evidence that these services are deployed, secured, monitored or operational.

Items requiring implementation and/or evidence include:
- verified production cluster topology, control-plane/worker availability, capacity and failure-domain design;
- hardened runner identity, narrowly scoped Kubernetes permissions, SSH trust and key rotation;
- production TLS/DNS, ingress exposure, network policies and tenant isolation tests;
- real Wasabi backup configuration, encryption, retention/immutability and alerting;
- restore drills with measured RPO/RTO and application-level validation;
- alert routing, dashboards, log retention and operational ownership;
- canary rollout tests that prove tenant selection, health evaluation, rollback and concurrency behavior;
- documented incident response, maintenance, patching and disaster-recovery procedures.

**Acceptance:** each control has a named owner, reproducible configuration, automated or recorded test evidence, and a documented operational runbook.

### P1 — Backup and restore tests must fail closed

The integration workflow contains best-effort commands in the backup installation, tenant deployment, backup creation, undeploy, restore and post-restore checks. These are not suitable as production acceptance gates: a failed backup or restore can still leave the job green.

**Acceptance:** tests assert backup object existence and metadata, restore completion, restored PVC/database state, application health and login/data integrity. Any failure exits non-zero. A scheduled restore drill produces retained evidence.

### P2 — Documentation and implementation drift

- The README's phase table says phase 2 is not started, while a phase 2 guide and test plan already exist; the guide itself includes configuration examples and manual steps, not proof of completion.
- README quick-start references `Infrastructure/k3s/setup.sh`, while the repository tree inspected in this audit did not show that path. The open PR #1 proposes correcting this and other stale links.
- The architecture and phase guides contain example values/placeholders (for example Slack webhook and Grafana admin password examples). They must be clearly separated from deployable production configuration and must never be treated as usable secrets.
- The open PR #1 also consolidates the phase 1c test-plan location and repairs documentation links; this is still pending on the audit date.

**Acceptance:** all documented commands and links are checked against the repository; examples are explicitly marked; the phase status reflects test evidence, not merely file presence.

## Recommended execution order

1. **Contain credential risk:** determine whether the committed Velero values were live; rotate/revoke if so; complete review of PR #1 and secret-history assessment.
2. **Make CI trustworthy:** remove failure masking, split protocol/unit/integration tests honestly, make lint findings actionable, and require PR checks.
3. **Prove the tenant lifecycle:** deploy → health-check → suspend → unsuspend → backup → destructive restore → verify data → rollback, including failure injection and tenant isolation.
4. **Harden the control plane:** runner identity/RBAC, kubeconfig/SSH handling, sealed-secret lifecycle, network boundaries, image provenance and least privilege.
5. **Establish production operations:** real cluster and native host, DNS/TLS, monitoring/alerts, backup retention, restore drills, capacity, incident response and patching.
6. **Run a production-readiness review:** classify every control as implemented, tested, operationally validated or production-approved; no control advances based on documentation alone.

## Working rules for follow-up changes

- Work from the current `main` SHA in short, scoped branches.
- One coherent change per PR; do not bundle unrelated cleanup and runtime behavior.
- Define acceptance tests before implementation.
- Run the relevant local/static checks before opening a PR; then verify CI on the exact PR head.
- Do not merge or deploy to production based only on a successful syntax/lint check.
- Do not expose, reproduce or commit real credentials. Production credentials must be provisioned outside Git and rotated independently.

## Evidence references

- Repository README: `README.md`
- Architecture: `Docs/Arkitektur.md`
- Decision log: `Docs/DECISIONS.md`
- Phase 2 guide and test plan: `Docs/Fase2/README.md`, `Docs/Fase2/Testplan.md`, `Docs/Fase2/Installationstjekliste.md`
- CI: `.github/workflows/integration-tests.yml`, `.github/workflows/erp-tenant-ci.yml`
- Pending remediation: PR #1 — https://github.com/smoeberg/saasplatform/pull/1
- Observed failed run: https://github.com/smoeberg/saasplatform/actions/runs/51286667688
