# Odoo Community migration — target architecture and execution plan

> Status: proposed architecture, pending review. This document does not authorize production deployment, data migration, or removal of the existing Dolibarr/SellYourSaaS path.
> Target: Odoo 19 Community as both the central business system and the customer-facing hosted ERP product.

## 1. Decision

Adopt Odoo 19 Community for two separate roles:

1. **Central business Odoo** — internal CRM, customers, products, quotations/orders, invoicing/accounting capabilities selected for Community, and operational business administration.
2. **Customer Odoo tenants** — separately isolated Odoo Community installations delivered as a hosted product.

Retire Dolibarr and SellYourSaaS after functional parity, migration, operational acceptance, and rollback windows are proven. Do not make Odoo the SaaS control plane.

## 2. Architectural boundaries

### Odoo business layer

Odoo is authoritative for business records: customer identity, commercial products, quotations/orders, agreed plan, invoices, payment state, and business-facing communication, to the extent supported by the selected Community/OCA/custom modules.

Odoo is not authoritative for runtime infrastructure state. It must not directly own Kubernetes credentials, Helm releases, cluster state, tenant PVCs, backup object keys, or deployment locks.

### SaaS Platform Core

The platform core owns:
- Tenant registry and immutable platform tenant ID.
- Product-to-deployment mapping and desired runtime state.
- Provisioning, suspend/resume, upgrade, backup, restore, deprovisioning.
- Idempotency keys, operation journal, retries, locks/leases and reconciliation.
- Deployment runner credentials and narrowly scoped infrastructure access.
- Runtime health, technical audit trail and lifecycle events.

The core integrates with Odoo through a versioned adapter/API boundary. Odoo-specific model names and record IDs remain inside the adapter. Persist an external business reference and mapping, not Odoo's internal schema as a platform contract.

### Dataplane

- Central Odoo: dedicated central deployment, PostgreSQL database and filestore.
- Each hosted Odoo customer: its own deployment, PostgreSQL database, filestore, secrets, backup policy and network boundary.
- Native deployment remains available for non-Odoo products where appropriate.
- Kubernetes remains the preferred isolated runtime for hosted Odoo tenants.

Do not use Odoo multi-company as a substitute for customer tenant isolation.

## 3. Logical integration flow

1. A customer/order/plan change is committed in central Odoo.
2. An integration adapter emits or polls a durable business event.
3. Platform Core validates the event, deduplicates it and records the requested operation.
4. A deployment worker executes a lifecycle operation against the target runtime.
5. The worker reports a signed/authorized result with operation ID and tenant ID.
6. Platform Core updates technical state and sends a business-facing status back through the Odoo adapter.

Events are at-least-once, not assumed exactly-once. Every mutating operation must be idempotent. Use an outbox/inbox or equivalent durable delivery pattern; do not rely solely on best-effort webhooks.

## 4. Initial domain model

Platform-owned records:
- `Tenant`: immutable UUID, business reference, product, deployment profile, region, lifecycle state, desired state, actual state, created/updated timestamps.
- `TenantBinding`: provider type, provider-side external ID, tenant UUID, binding status. Provider identifiers are opaque.
- `TenantOperation`: UUID, tenant UUID, operation type, idempotency key, requested actor, status, timestamps, retry count, result/error reference.
- `TenantRuntime`: runtime kind, cluster/host reference, namespace/release or native instance reference, endpoint, runtime version.
- `TenantBackup`: backup UUID, tenant UUID, database and filestore artifact references, encryption/key reference, checksum, timestamp, retention and restore-test status.
- `TenantAuditEvent`: actor, action, tenant UUID, correlation ID, timestamp and redacted metadata.

Odoo-owned records:
- Customer, contact, commercial product, quotation/order, invoice, payment and plan/subscription records as implemented by the chosen Community/OCA/custom solution.
- A stable external platform tenant UUID reference on the relevant commercial record, without making Odoo the source of runtime state.

Never use a customer-editable field as the sole authorization source for tenant ownership or deployment permissions.

## 5. Community feature strategy and licensing gate

Do not assume that Odoo Community includes every function currently provided by SellYourSaaS or every Enterprise application. Before implementation, produce a version-pinned capability matrix for:
- CRM and customer/contact management.
- Products, quotations, sales orders and contract/renewal handling.
- Recurring billing/subscriptions and dunning.
- Danish VAT, chart of accounts, e-invoicing and bookkeeping requirements.
- Payment provider integration and reconciliation.
- Customer portal, support/ticketing and email templates.
- API access, event delivery and automation.

For each capability select one of:
1. Odoo Community core;
2. maintained OCA module (record exact repository, branch/version, license and maintenance signal);
3. first-party custom module;
4. external provider/service.

No Enterprise-only dependency may enter the design. Verify LGPL/AGPL/other module licensing and distribution obligations before packaging or offering hosted instances. Confirm current Odoo Community API and integration constraints against the exact Odoo 19 release before choosing a protocol.

## 6. Tenant isolation and operations

For every hosted customer Odoo:
- Dedicated PostgreSQL database and dedicated filestore.
- Separate Kubernetes namespace, service account, secrets and network policy.
- Resource requests/limits and quotas.
- TLS termination and tenant-specific hostname.
- No shared admin credentials; least-privilege automation.
- Encryption in transit and at rest; secret rotation.
- Backup consistency across PostgreSQL and filestore, with checksums.
- Restore tests that verify both database and attachments.
- Suspension that blocks access without destroying customer data.
- Deletion only after retention/legal-hold policy and explicit authorization.

The central Odoo instance must not share a database or filestore with customer tenants.

## 7. Migration strategy

Use a strangler migration, not a big-bang replacement.

### Stage A — inventory and parity

- Inventory every SellYourSaaS package, remote action, environment variable, webhook/polling path, custom Dolibarr module, extrafield and scheduled task.
- Identify the actual production usage and source of truth for each business datum.
- Build the Community/OCA/custom capability matrix.
- Define source-to-target mapping, including customers, contacts, products, plans, contracts, invoices, payment history and support records.
- Classify each field as migrate, transform, archive, or intentionally discard with approval.

### Stage B — central Odoo foundation

- Deploy central Odoo Community in a non-production environment.
- Pin exact Odoo image/source version and module revisions.
- Establish PostgreSQL, filestore, mail, backups, restore, monitoring and upgrades.
- Implement only the approved Community/OCA/custom modules.
- Verify Danish accounting/tax workflows with qualified domain review before production use.

### Stage C — Platform Core adapter and lifecycle

- Define versioned provider-neutral business events and API contracts.
- Implement Odoo adapter, durable inbox/outbox, idempotency and reconciliation.
- Implement tenant registry and operation journal.
- Keep existing Dolibarr/SellYourSaaS adapter operational during transition.
- Add contract tests and replay tests for duplicate, delayed and out-of-order events.

### Stage D — Odoo tenant product

- Create a new Odoo tenant Helm chart; do not mutate the existing Dolibarr chart in place.
- Use PostgreSQL, not the existing MariaDB StatefulSet.
- Include Odoo application, PostgreSQL, filestore persistence, ingress/TLS, secrets, probes, resource policies and network policies.
- Implement tenant-specific backup/restore and upgrade orchestration.
- Prove tenant isolation and restore from backup before onboarding real customers.

### Stage E — controlled migration and cutover

- Run source/target reconciliation and dry-run imports.
- Freeze or dual-write only where a documented consistency design exists; avoid informal dual-write.
- Migrate a test tenant and compare record counts, financial totals, attachments and access rules.
- Pilot a small, approved cohort.
- Maintain a documented rollback path to the old tenant until acceptance criteria pass.
- Cut over customers in batches with per-tenant verification.
- Retain old data according to legal retention requirements; then retire old services and credentials.

## 8. Required acceptance criteria

No production cutover until all are true:
- Community-only dependency scan passes; no Enterprise module or license dependency.
- Customer, order, invoice, payment and subscription/renewal flows pass end-to-end tests for the selected module set.
- Danish tax/accounting and invoice requirements are validated by an appropriate specialist.
- Duplicate and reordered integration events do not create duplicate tenants, invoices or lifecycle actions.
- Tenant A cannot access tenant B's database, filestore, secrets, backups, logs or runtime endpoints.
- Provision, suspend, resume, upgrade, backup, restore and delete workflows are tested and auditable.
- Backup restore is demonstrated for both PostgreSQL and filestore.
- Failed deployment and worker interruption recover safely through reconciliation.
- Monitoring, alerting, retention, incident response, RPO/RTO and rollback are documented and exercised.
- Migration reconciliation has zero unexplained differences for approved in-scope data.

## 9. Proposed implementation workstreams

1. `ADR-01`: approve boundaries, data ownership and provider-neutral contract.
2. `AUDIT-01`: full Dolibarr/SellYourSaaS dependency inventory and production-use confirmation.
3. `CAP-01`: Odoo 19 Community/OCA feature and license matrix.
4. `CORE-01`: tenant registry, operation journal and durable event contract.
5. `ODOO-01`: central Odoo Community deployment and configuration.
6. `ADAPTER-01`: Odoo integration adapter and contract tests.
7. `CHART-01`: isolated Odoo tenant Helm chart.
8. `OPS-01`: backup/restore, upgrades, observability and incident procedures.
9. `MIG-01`: data migration tooling, reconciliation and cutover.
10. `RETIRE-01`: controlled retirement of Dolibarr and SellYourSaaS.

## 10. Explicit non-goals for the first migration increment

- Do not replace the platform core with Odoo custom controllers.
- Do not put Kubernetes credentials or tenant lifecycle logic in Odoo modules.
- Do not share one Odoo database among hosted customers.
- Do not remove the Dolibarr/SellYourSaaS path before parity and migration acceptance.
- Do not deploy to production or migrate real customer data as part of the architecture phase.
- Do not select third-party modules until their Odoo 19 compatibility, maintenance and licenses are verified.

## 11. Immediate next deliverables

1. Repository-wide dependency inventory with exact paths and call sites.
2. Community-only capability matrix, including OCA candidates and licensing.
3. Provider-neutral API/event contract and platform data model.
4. Test-first implementation plan with CI acceptance gates.
5. Cost/capacity model for 10, 100 and 500 customer tenants.

This is a target architecture and migration proposal, not a claim that the repository already implements these components.
