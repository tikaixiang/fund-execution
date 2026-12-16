# Fund Execution

**Testing status:** this repo was produced for a take-home assignment, and the code in it has not been live-tested against Azure. It has been validated statically (`terraform validate`, the mocked `terraform test` suites in `infra/terraform/tests/`, and YAML/schema checks on the manifests and diagrams), but no end-to-end `terraform apply` or runtime deployment has been performed - there was no Azure subscription available for this exercise, and the application images are referenced by placeholder. Expect first-apply issues to surface around the documented prerequisites (azurerm backend switch, `terraform.tfvars`, application images, TLS certificate secrets, ALB controller install, and a self-hosted in-VNet deploy agent).

The presentation for this submission can be found in the docs directory: [docs/presentation.html](./docs/presentation.html).

## Run it
**Prerequisites:**
- Terraform: 1.17.3
- `kubectl` (for applying the `infra/k8s/` manifests and for cluster access)
- Azure CLI with the `kubelogin` plugin (`az aks get-credentials --format exec`) for authenticated cluster access

**Steps:**

```shell
cd infra/terraform
cp terraform.tfvars.example terraform.tfvars   # fill in ops_allowed_cidrs, ops_group_object_id, postgres_admin_group, partners
terraform init -backend=false   # validate/test only - no state needed
terraform validate
terraform test
terraform init                  # real backend/state for plan/apply
terraform plan -out=tfplan
terraform show tfplan
terraform apply tfplan

# Then deploy the workloads: fill the REPLACE_ME placeholders in
# infra/k8s/ from `terraform output` (see infra/k8s/README.md), then:
kubectl apply -f ../k8s/
```

## Submission contents
- **Code & deployment:** `infra/terraform/` (infrastructure, with its executable spec in `infra/terraform/tests/`), `infra/k8s/` (Kubernetes manifests), `cicd/azure-pipelines.yml` (deployment pipeline)
- **Architecture diagram:** [docs/meridian_architecture.v2.svg](./docs/meridian_architecture.v2.svg) - components and how a file moves through them (v1 retained for history)
- **Network diagram:** [docs/meridian_network.v1.svg](./docs/meridian_network.v1.svg) - production Azure topology, subnets, private endpoints and ports/protocols; pipeline flow in [cicd/meridian-pipeline.svg](./cicd/meridian-pipeline.svg)
- **Presentation:** [docs/presentation.html](./docs/presentation.html) - open in a browser, arrow keys to present, print-to-PDF supported

## Design decisions
| Decision | Alternatives considered | Why |
|---|---|---|
| Single IP list for storage account with containers for isolation | Network isolated storage account per partner |  Reduce operational complexity and costs and improve scalability as there are minimal accounts to manage. Dedicated containers and credentials provide isolation. Unless there is a specific/compliance requirement, this should be sufficient. |
| Use of Kubernetes Manifests for app deployment | Helm Charts/Kustomize | For a single env, the ops complexity and maint costs are alot higher when using helm. Helm should be used when refactoring for multiple envs or deployments. |
| Per-partner landing container | Single shared `landing` container with per-partner home directories + POSIX ACL authorization | Due to small number of partners, per-partner landing container is more secure, prevents misconfig of ACLs which can be problematic. Only when there are thousands of partners then an issue might occur. |
| Two storage accounts: SFTP landing (HNS) and flat-namespace data account (`raw` WORM, `extracted`, `archive`) | Single storage account for landing and system of record | SFTP requires a hierarchical namespace, and HNS/SFTP disable blob versioning, change feed and container-level immutability - originals cannot live where partners write. The landing account is transient and disposable; the data account is the immutable system of record. |
| Queue-first processing: Event Grid `BlobCreated` on `landing-*` to Service Bus, KEDA-scaled workers (router always-on, unzip/parse/PDF scale from zero) | Cron/polling processing workers (timers scanning the landing containers) | Work scales with arrivals instead of provisioned capacity, the ingress queue de-duplicates redelivered events, and failures dead-letter instead of being lost. The collector CronJob remains, but only for scheduled pulls from partner systems - there is no inbound event to react to there. |
| Operator access via explicit IP allow-list (`ops_allowed_cidrs`) on storage firewalls, WAF, Conditional Access trusted location and AKS API authorized ranges | Point-to-site VPN gateway with private-only storage | The corporate VPN provides internet egress only (no route into the VNet), so the explicit list gives operator access without a second always-on gateway. Accepted trade-off: the IP condition identifies the shared corporate egress, not an individual tunnel session - Entra RBAC/SAS still gate every request. Path back to private-only is listed under "With more time". |
| Downloads: API authorises and mints a short-lived single-blob user-delegation SAS; browser fetches directly from storage | API proxies file bytes through the pod | Halves the transfer, removes ingress timeouts on large statements, and keeps the read-only API identity as the authorisation point while bytes flow browser-to-storage. |
| TLS terminates at the AGC frontend (HTTPS :443, certificate from Key Vault), plaintext HTTP to pods inside the VNet | TLS passthrough to pods, or `BackendTLSPolicy` re-encryption now | The WAF and path routing need decrypted traffic at the frontend; passthrough would blind both. Re-encrypting the last hop needs a certificate platform (cert-manager/internal CA) - staged as a hardening step rather than bundled into the first deployment. For the frontend certificate itself, cert-manager (automatic issuance/rotation via Let's Encrypt) would be the preference, but many companies issue certificates centrally (DigiCert/internal PKI via Key Vault), so the CSI-sync design matches that operating model. There is also an ownership cost: cert-manager is a self-managed controller with cluster-scoped CRDs, a webhook and its own upgrade and ACR image cadence (no managed cert-manager add-on for plain AKS), whereas the CSI driver is already an AKS-managed add-on in this stack. For a single hostname that patching burden outweighs the manual renewal upload; cert-manager becomes the better trade once there are several hostnames to rotate, the platform already runs cert-manager for other services, or no central certificate service currently exists to reuse - in that case automatic issuance/rotation is preferable to building a manual upload process for one hostname. |

**Assumptions:**
- 12 partners (8 push, 4 pull) as listed in `terraform.tfvars`; files are CSV/XLSX registers and ZIPs containing PDF statements and/or CSV/XLSX registers.
- One production environment in one region (`southeastasia` by default); no multi-env duplication.
- The corporate VPN egress ranges in `ops_allowed_cidrs` are stable and complete - they are the operator network condition for the UI, storage and cluster API.
- Application container images are built and published separately; the manifests in `infra/k8s/` reference them by ACR path with placeholder tags.
- When a custom ops hostname is used, its TLS certificate is issued outside this stack (for example by DigiCert or an internal PKI) and uploaded by operations as PEM certificate/key secrets in Key Vault, named via `ops_tls_certificate_secret_name` / `ops_tls_key_secret_name`; renewal is an operational upload step, after which the CSI sync refreshes the `ops-tls` Secret (TLS terminates at the AGC frontend).

## Production on Azure

### Architecture

- [Network topology](./docs/meridian_network.v1.svg) - the current baseline: VNet, NAT egress, private endpoints, public SFTP ingress, IP-allow-listed operator access.
- [Target architecture](./docs/meridian_architecture.v2.svg) - components and how a file moves through them.

### Compute, data, networking and security

- **AKS:** private cluster (in-VNet traffic over the private endpoint; public FQDN enabled only for operator kubectl, restricted to the ops allow-list - see Operator access below; no local accounts, Entra ID + Azure RBAC), zonal across zones 1-3, running KEDA and the Key Vault CSI driver. Node pools are 3+3 at minimum: the system pool runs 3 nodes - one per zone for cluster services (DNS, add-ons) High Availability (HA); the worker pool also runs a minimum of 3 nodes (one per zone, autoscaling 3-12 under KEDA/cluster-autoscaler pressure).
- **Images:** from a Premium, private-link-only ACR.
- **Identities:** workload identities federated to specific Kubernetes service accounts, so no pod holds a storage key.
- **Egress:** pinned to the NAT gateway's static IP, because pull partners allow-list it.
- **Storage:** two accounts - an SFTP landing zone for partners, and a flat-namespace data account where `raw` is WORM for `raw_retention_days`.

### Operator access and downloads

- Ops work from the corporate VPN egress ranges in `ops_allowed_cidrs` - one explicit IP list gates the WAF in front of the UI, the Entra trusted location in Conditional Access, both storage firewalls, and the AKS API server's `authorized_ip_ranges`.
- The UI authorises a download and redirects the browser to a short-lived, single-blob user-delegation SAS, so the bytes go straight from Blob to the laptop - nothing is proxied through a pod.
- Ops hold `Storage Blob Data Reader` on `raw`, `extracted` and the landing account; they cannot write, and `raw` is immutable.
- TLS for the UI terminates at the AGC frontend (HTTPS :443, certificate synced from Key Vault by the CSI driver) when `ops_hostname` is configured.
- Operators can also run `kubectl` (kubelogin, Cluster User role) against the cluster's public FQDN from the corporate egress for debugging; in-VNet traffic still uses the private endpoint.

### File Pipeline

A file lands in a per-partner `landing-<slug>` container (push over SFTP, or the collector pulls it over the NAT egress IP), Event Grid fires `BlobCreated` into Service Bus `file-received` where the router records it as `RECEIVED` and stops, and Defender for Storage scans the landing blob in parallel. Only a clean scan verdict (delivered to the `scan-results` queue) releases the copy into WORM-locked `raw/` - a malicious verdict instead marks the file `FAILED` and moves the blob to the non-WORM `quarantine/` container, never to be processed or downloaded as an original. KEDA-scaled workers then unzip, parse registers and extract PDF figures into `extracted`, with clean originals preserved in `raw/`. File state lives in PostgreSQL; the ops UI shows RECEIVED / LOADED / FAILED (with reason), supports reprocessing via the `reprocess` queue, and downloads the original as a storage-direct SAS from the allow-listed egress (see above). Document Intelligence extracts PDF key figures; the assistant (Azure OpenAI, key-less) answers ops questions about file status and holds no storage or database write access.

#### How processing works, step by step

1. **Arrival.** Push partners upload over SFTP into their own `landing-<slug>` container (SSH key, container-scoped, no delete). Pull partners are fetched by the collector CronJob from their SFTP server/API through the NAT egress IP they allow-list, into the same per-partner landing container.
2. **Event + scan (parallel).** A `BlobCreated` event on any `landing-*` container is delivered by Event Grid to the Service Bus `file-received` queue (duplicate detection on, so redelivered events are absorbed); the same upload triggers Defender for Storage on-upload malware scanning of the landing blob. The two paths race - by design, neither waits for the other.
3. **Router intake, then release.** On `file-received` the router only records the arrival in PostgreSQL (`RECEIVED`, partner from the container, blob URI + ETag from the event) and stops - no read, no copy, no routing. When the scan verdict lands on `scan-results` for the same URI + ETag: a clean verdict hashes the file, compares the hash against the `sha256` column (unique per partner - a previously processed hash is a duplicate and is not processed again), copies the original into `raw/` under a hash-derived blob name (`raw/<partner>/<sha256>/...`, idempotent into WORM-locked storage), purges the landing copy, and routes by file type (registers to `parse`, ZIPs to `unzip`). A malicious verdict marks the file `FAILED` with the malware reason and moves the blob to `quarantine/<partner>/<sha256>/...` - never `raw/`, never routed, never downloadable as an original - and purges the landing copy. Not-scanned/transient verdicts stay pending for retry; a sweep fails records with no verdict after the scan deadline as scan-incomplete. Reprocess releases already-copied clean files from `raw/` on their recorded verdict; malicious files stay failed.
4. **Unzip.** The unzip worker safely extracts ZIPs (entry-count, size and path-traversal limits) into `extracted/`, registers each child as its own tracked file linked to the parent, and enqueues children: PDFs to `pdf-extract`, inner registers to `parse`. The parent ZIP's status rolls up from its children.
5. **Parse.** The register parser validates CSV/XLSX against the partner schema, maps it, and loads through a staging table with an idempotent merge keyed by partner, file hash and natural keys - so reprocessing the same file any number of times is safe. Success marks the file `LOADED`.
6. **PDF extraction.** The PDF extractor sends child PDFs to Document Intelligence, stores key figures with per-field confidence in PostgreSQL, and fails the file (rather than storing guesses) when confidence is below threshold.
7. **Failure path.** Every queue dead-letters instead of retrying forever. The failure handler resolves dead-lettered messages to their file record and marks the file `FAILED` with the reason, leaving the message in place for operator inspection. Reprocessing is an explicit ops action, never an automatic replay. Malware verdicts do not take this path: the router marks the file `FAILED` (malware names in the reason) and moves the blob to `quarantine/`, which expires after 90 days and has no workload or API read grant - investigation access is break-glass only, and the download endpoint refuses quarantined originals. Landing leftovers the router never reached expire after 30 days by lifecycle policy; `extracted/` cools at 30 days and expires at 180 (regenerable from `raw`).
8. **Operate.** The ops UI lists files by status/partner and shows how many files each partner has delivered today, offers reprocess (enqueue only) and original download (API-authorised, short-lived single-blob SAS fetched browser-direct from storage). The AI assistant answers status questions through read-only API tools using the same records.

### Application services (design - implementation described, code not included)

The submission includes the deployment wiring for every service (`infra/k8s/`) but not the application code itself; each workload below is a separately built container image (published to ACR, referenced by the manifests as `REPLACE_ACR_LOGIN_SERVER/<service>:<tag>`). Common conventions for all of them:

- Configuration arrives via environment variables from the `meridian-config` ConfigMap; the only secrets are vendor pull credentials, mounted from Key Vault by the CSI driver. No connection strings anywhere.
- Azure access uses the pod's Workload Identity token (DefaultAzureCredential / Azure SDKs): storage, Service Bus, PostgreSQL (Entra token auth), Key Vault, OpenAI and Document Intelligence are all key-less.
- Every service exposes `GET /healthz` and `GET /readyz` on :8080 (the probes in the manifests), logs structured JSON, and is stateless (work state lives in PostgreSQL and the queues).

**Frontend (`ops-web`)** - a React/TypeScript single-page application, built to static assets and served by a minimal web server image (no Azure identity in the pod, no token automount). It signs the operator in with Entra ID (MSAL), then calls the API same-origin through the Gateway (`/api/*`, so no CORS or per-environment URL is baked into the build): file list filtered by status/partner with a per-partner count of files received today, file detail with failure reason, reprocess action, download action (navigates to the SAS URL the API returns), and the embedded assistant chat panel calling `/assistant/*`.

**Backend API (`ops-api`)** - a token-validating REST service (e.g. FastAPI) and the only browser-facing backend. Every request carries an Entra JWT checked for the ops group. Endpoints: list/get files (PostgreSQL read), `POST /files/{id}/reprocess` (validates state, enqueues on `reprocess` - its only write permission), and `GET /files/{id}/download` (authorises the caller, mints a short-lived single-blob user-delegation SAS, returns the URL - bytes never pass through the pod). Storage access is read-only everywhere; see the identity table in `infra/terraform/identity.tf` for the exact grants behind each service account.

**Assistant (`assistant`)** - chat backend behind the UI panel. It calls Azure OpenAI (deployment `assistant`) with its workload-identity token and answers status questions only through read-only tools that call the Ops API over ClusterIP (`status_by_partner`, `recent_failures`, `missing_deliveries`, `file_detail`) - no direct database access, no free-form SQL, answers scoped to what the calling operator may see. It holds no storage role at all.

**Ingest router (`ingest-router`)** - consumes `file-received` (intake: record `RECEIVED` with blob URI + ETag and stop), `scan-results` (release: on a clean Defender verdict for that URI + ETag, stream the landing blob to `raw/` while hashing it and comparing the hash against previously processed files for that partner (same sha256 = already processed, so the duplicate short-circuits without reprocessing), verify the copy, delete the landing blob, then enqueue `unzip` or `parse` by file type; on a malicious verdict, mark `FAILED` and move the blob to `quarantine/` instead) and `reprocess` (re-release already-copied clean files). Runs always-on (min 1 replica) so arrivals start recording immediately.

**Unzip worker (`unzip-worker`)** - KEDA scale-from-zero on `unzip`. Downloads the ZIP to a bounded temp volume, extracts with entry-count, uncompressed-size, compression-ratio and path-traversal limits, writes children to `extracted/`, registers each child as a tracked file under its parent, and enqueues PDFs to `pdf-extract` and inner registers to `parse`.

**Register parser (`register-parser`)** - KEDA scale-from-zero on `parse`. Streams CSV/XLSX, validates against the per-partner schema, maps columns, and loads via a staging table with an idempotent upsert keyed by (partner, file hash, natural keys) - safe to reprocess any number of times. Validation failures fail the file with the specific reason; success marks it `LOADED`.

**PDF extractor (`pdf-extractor`)** - KEDA scale-from-zero on `pdf-extract`. Sends each child PDF to Document Intelligence (layout analysis), stores extracted key figures with per-field confidence in `pdf_figures`, and fails the file with the low-confidence fields named when confidence is below threshold.

**Collector (`collector`)** - CronJob (nightly sweep; per-partner due-checks in code). Reads due partners from the `partners` table (mirrored from Terraform's `partners` variable), connects to the vendor SFTP/API using credentials mounted from Key Vault (SFTP destinations are pinned to the per-partner CIDRs in Terraform, `partners.pull.destination_cidrs`, and fail closed outside them on TCP 22; TCP 443 stays open to the internet for Entra token exchange, so API destinations are recorded in the same field and rendered into the collector egress policy but are not exclusively enforced by NetworkPolicy), downloads through the NAT egress IP partners allow-list, and uploads into that partner's `landing-<slug>` container - after which the normal queue pipeline takes over unchanged.

**Failure handler (`failure-handler`)** - single-replica poller over every queue's dead-letter sub-queue. It peeks messages, resolves them to file records, writes `FAILED` + the dead-letter reason exactly once, and leaves messages in place for operator inspection; reprocessing is always an explicit ops action, never an automatic replay. It runs under its own dedicated workload identity with Service Bus receive on all six queues and a status-write database role only - no storage, send, or vault access - so the extraction workers never hold rights on `file-received`/`reprocess`.

**Data model (PostgreSQL, `meridian` database):** `ops.files` (id, partner, container/blob, etag, sha256, scan verdict + finished-at, type, parent_id, status `RECEIVED|LOADED|FAILED`, failure reason, timestamps), `ops.file_events` (status-transition audit trail), `ops.partners` (delivery/schedule configuration mirrored from Terraform), per-partner `registers.*` tables for loaded register rows, and `pdf_figures` (file_id, field, value, confidence). Schema migrations run from CI against the Entra admin identity.

### CI/CD and environments

- One environment: `prod`.
- Terraform state is a local backend in `backend.tf` (commented `azurerm` backend block for the real deployment; the lock is the bootstrap problem - see `infra/terraform/backend.tf`).
- The test suite in `infra/terraform/tests/` is the executable spec.
- Kubernetes workloads deploy from the plain manifests in `infra/k8s/` (placeholders rendered from `terraform output`; see that directory's README for apply order and prerequisites).

### Scaling and resilience

- Workers scale with KEDA on Service Bus queue depth across zonal AKS pools.
- PostgreSQL is zone-redundant High Availability (HA) with 21 days of Point-In-Time Recovery (PITR) backups.
- Both storage accounts and ACR are zone-redundant.
- Every queue dead-letters instead of retrying forever.

### Cost and risks

**Standing cost drivers** (before any file arrives):

- AKS Standard tier + 6 nodes minimum
- ACR Premium (private link support + HA)
- Service Bus Premium (private link support)
- PostgreSQL GP with HA standby
- Defender Standard plans (Storage / Containers / KeyVaults)

**Risks:**

- Operator network access relies on the IP allow-list rather than a per-user VPN tunnel: the listed corporate egress ranges identify a shared NAT location, not an individual user or device, so reachability to the storage and API endpoints rests on the firewall list being tight, with Entra RBAC/SAS as the identity controls behind it.
- The `raw` immutability lock is irreversible and blocks destroy.
- Conditional Access targets all users until `ops_group_object_id` is set.

## With more time

- Clean up of code, refactoring to make code maintainable and scalable
- Add custom skills for agents
- Implement more tests
- Observability
- Disaster Recover && High Availability
- Implement helm charts for multiple envs
- Operator connectivity without the IP allow-list: either implement a point-to-site VPN gateway, or route the existing corporate VPN into the VNet (with Azure DNS for clients). Either way, both storage accounts can return to `public_network_access = "Disabled"` and the cluster can drop its public FQDN (`private_cluster_public_fqdn_enabled = false`, no authorized IP ranges) with the IP allow-list removed, restoring the private-only posture everywhere.
- Implement TLS reencryption between the Gateway and the pods. For even more security, implement mTLS.
- FQDN-filtered egress with Cilium: move AKS to Azure CNI powered by Cilium with ACNS security enabled and replace the broad TCP 443 Entra token-exchange rules (currently 0.0.0.0/0) with CiliumNetworkPolicy rules scoped to login.microsoftonline.com, so token-exchange egress is hostname-based instead of internet-wide.
- Implement alerting for file-processing issues, including spikes in FAILED files, DLQ growth, malicious or quarantined files, files stuck in RECEIVED, and missing expected partner deliveries, with notifications routed to the operations team.

## AI Usage

Tools used: [AI_TOOLS.md](./docs/AI_TOOLS.md)

### How the agent was used

The work was done iteratively, one prompt at a time. After the agent edited code for a prompt, the resulting changes were reviewed, staged and committed before the next prompt was issued to ensure that the work was done via small increments. Corrections found during review (for example around the network diagram placement, storage account separation, and security posture) were fed back into the next prompt. A second agent was also used as an independent reviewer, re-checking the first agent's output for mistakes (such as duplicate resource names, wrong ports, and stale references) before changes were committed.

### AI Excerpt
> One unedited excerpt of a real exchange (your prompt and the response) that shaped your work.

This can be found in [planning.pdf](./docs/planning.pdf). The [architecture diagrams](./docs/meridian_architecture.v2.svg) generated is in the docs folder.

### AI Correction

#### Incorrect arguments for terraform
When asking the coding agent to fulfil the tests, it noticed a few non existant arguments in the tests.

#### Network diagram
In the original network diagram, the NAT gateway is inside the subnet which is not correct. It should be outside. This was discovered by reviewing the diagram.

#### Security Requirements
During the planning phase, the original plan generated by the AI was lacking in security posture. The [1st diagram](/docs/meridian_architecture.v1.svg) produced only had identity restrictions for the Ops team. For improved security posture, it should also include IP restrictions, as seen after the [diagram](./docs/meridian_architecture.v2.svg) got regenerated.

#### Storage accounts
During the coding and implementation phase, the AI made the mistake of thinking that the WORM storage account is the same account as the storage account that the partners SFTP in. This was corrected when reviewing the code and the AI made a single storage.
