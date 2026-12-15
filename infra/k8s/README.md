# Meridian Kubernetes manifests

Plain manifests (no Helm) for the workloads that run on the private AKS
cluster provisioned by `infra/terraform`. Apply in filename order:

```bash
cd infra/terraform
terraform output -json > /tmp/tf-outputs.json   # source of every REPLACE_ME below

kubectl apply -f ../../infra/k8s/00-namespaces.yaml
kubectl apply -f ../../infra/k8s/01-configmap.yaml     # fill from terraform output first
kubectl apply -f ../../infra/k8s/02-serviceaccounts.yaml
kubectl apply -f ../../infra/k8s/03-secretproviderclasses.yaml
kubectl apply -f ../../infra/k8s/10-ingest-router.yaml
kubectl apply -f ../../infra/k8s/11-unzip-worker.yaml
kubectl apply -f ../../infra/k8s/12-register-parser.yaml
kubectl apply -f ../../infra/k8s/13-pdf-extractor.yaml
kubectl apply -f ../../infra/k8s/14-collector-cronjob.yaml
kubectl apply -f ../../infra/k8s/15-failure-handler.yaml
kubectl apply -f ../../infra/k8s/20-ops-api.yaml
kubectl apply -f ../../infra/k8s/21-ops-web.yaml
kubectl apply -f ../../infra/k8s/22-assistant.yaml
# install the ALB controller first - see "ALB controller install" below
kubectl apply -f ../../infra/k8s/30-gateway.yaml
kubectl apply -f ../../infra/k8s/40-networkpolicies.yaml
```

## What each file is

| File | Contents |
|---|---|
| `00-namespaces.yaml` | `ingest` and `ops` namespaces |
| `01-configmap.yaml` | Shared endpoint/queue configuration (`meridian-config`, both namespaces) |
| `02-serviceaccounts.yaml` | One SA per workload identity, Workload Identity annotations |
| `03-secretproviderclasses.yaml` | Key Vault CSI mounts for pull-partner credentials |
| `10-ingest-router.yaml` | Router Deployment (+KEDA scaler, min 1), router TriggerAuthentication |
| `11-unzip-worker.yaml` | Unzip Deployment (scale-from-zero) + KEDA, extractor TriggerAuthentication |
| `12-register-parser.yaml` | Register parser Deployment + KEDA |
| `13-pdf-extractor.yaml` | PDF extractor Deployment + KEDA (Document Intelligence) |
| `14-collector-cronjob.yaml` | Scheduled pull collector (router identity, KV-mounted credentials) |
| `15-failure-handler.yaml` | Failure & status handler: DLQ → FAILED with reason in PostgreSQL |
| `20-ops-api.yaml` | Ops API Deployment + Service + PDB + HPA |
| `21-ops-web.yaml` | Ops web UI Deployment + Service + PDB (no workload identity) |
| `22-assistant.yaml` | AI assistant Deployment + Service + HPA |
| `30-gateway.yaml` | AGC Gateway + HTTPRoutes (`/` web, `/api`, `/assistant`) |
| `40-networkpolicies.yaml` | Default-deny + explicit allowances, both namespaces |

## Placeholders - fill from Terraform output

Every `REPLACE_ME` / `REPLACE_ACR_LOGIN_SERVER` in these files comes from
`infra/terraform/outputs.tf`:

| Placeholder | Terraform output |
|---|---|
| `workload_identity_client_ids.*` | `workload_identity_client_ids` |
| `POSTGRES_USER` (per-component env + ConfigMap default) | `workload_identity_names.*` (managed identity names, e.g. `id-meridian-router` - not the short keys) |
| storage account names / blob endpoints | `storage_accounts` (+ derive `https://<name>.blob.core.windows.net`) |
| `POSTGRES_HOST` | `postgres_fqdn` |
| `SERVICEBUS_HOST` (KEDA `namespaceFromEnv`) | `servicebus_host` (already wired via the `meridian-config` ConfigMap into each scaled pod's env) |
| `keyvaultName` | `key_vault_name` |
| `OPENAI_ENDPOINT` / `DOCINTEL_ENDPOINT` | `openai_endpoint` / `document_intelligence_endpoint` |
| `REPLACE_ACR_LOGIN_SERVER/<image>` | `acr_login_server` |
| Gateway `hostnames` | `ops_hostname` (or `ops_ui_fqdn` until a custom domain exists) |
| Gateway `alb-id` annotation | `alb_resource_id` (BYO binding to the Terraform-managed frontend `ops`) |
| Collector SFTP destinations (`REPLACE_ME_SFTP_DESTINATION_CIDR`, TCP 22) | `collector_sftp_destination_cidrs` (bare IPs already normalised to `/32`) |
| Collector API destinations (`REPLACE_ME_API_DESTINATION_CIDR`, TCP 443) | `collector_api_destination_cidrs` (bare IPs already normalised to `/32`) |

`terraform.tfvars` values that also matter: `postgres_admin_group` must be set
before first apply (below), and partner definitions in `partners` should be
mirrored into the `partners` table the collector and router read.

## Identity wiring (why the pieces fit)

- Service account subjects (`system:serviceaccount:ingest:router`, …) match
  `local.workload_identities` exactly; the federated credentials are in
  `infra/terraform/identity.tf`. Changing a namespace or SA name here without
  changing Terraform breaks token exchange silently - pods get 401s, not
  apply errors.
- Pod templates carry `azure.workload.identity/use: "true"`; the ops web UI
  deliberately does not (it needs no Azure identity).
- `ops-web` has no service account binding at all and keeps
  `automountServiceAccountToken: false`, like every workload here.

## ALB controller install (one-time, before `30-gateway.yaml`)

The plain manifests do not install the ALB controller, and without it
nothing creates the `azure-alb-external` GatewayClass or programs the
Gateway - `kubectl apply` of `30-gateway.yaml` succeeds, but the Gateway
never leaves the unprogrammed state and the ops UI never serves. Its
managed identity, three role assignments, and federated credential
(`azure-alb-identity` -> `azure-alb-system:alb-controller-sa`) are already
in Terraform (`ingress.tf`); only the Helm release is missing. The CI
pipeline's DeployK8s stage runs this same install (pinned chart version)
before applying manifests, and waits for GatewayClass acceptance there.
Manual install, with `/tmp/tf-outputs.json` from the apply block above:

```bash
ALB_CLIENT_ID="$(python3 -c "import json; print(json.load(open('/tmp/tf-outputs.json'))['alb_controller_identity']['value']['client_id'])")"
helm upgrade --install alb-controller oci://mcr.microsoft.com/application-lb/charts/alb-controller \
  --namespace azure-alb-system --create-namespace \
  --version 1.13.1 \
  --set albController.namespace=azure-alb-system \
  --set albController.podIdentity.clientID="$ALB_CLIENT_ID"
kubectl rollout status deployment/alb-controller -n azure-alb-system --timeout=300s
kubectl wait --for=condition=Accepted gatewayclass/azure-alb-external --timeout=180s
```

The chart version is pinned deliberately (1.13.1 is the latest release at
the time of writing; it needs Kubernetes 1.32+) - bump it as a reviewed
change with the same command (`helm upgrade --install` is idempotent, so
re-running the pipeline is also the upgrade path). The installing machine
and the nodes need egress to `mcr.microsoft.com` for the chart and
controller images, or mirror them into ACR first. If an AKS add-on install
(`--enable-application-load-balancer`) is ever used instead, do not also
run this Helm release - the add-on owns a controller with a different
identity and namespace, and the Terraform grants here would not match it.

After applying `30-gateway.yaml`, prove programming rather than assuming
it - the pipeline fails the stage until this is true:

```bash
kubectl wait --for=condition=Programmed gateway/ops -n ops --timeout=600s
kubectl get gatewayclass azure-alb-external
kubectl get gateway ops -n ops
```

## Caveats to resolve at first apply

1. **KEDA + Service Bus identity auth.** ScaledObjects use a
   `TriggerAuthentication` with `podIdentity.provider: azure-workload`
   because the namespace has local auth disabled - there is intentionally no
   connection string anywhere. Confirm your KEDA version supports workload
   identity for the `azure-servicebus` scaler; if it requires a connection
   string, use an external scaler rather than re-enabling SAS keys.
2. **PostgreSQL Entra logins.** Password auth is off, so each workload
   identity needs a login role in PostgreSQL created by the Entra admin
   (`postgres_admin_group` in Terraform). Flexible Server role names must
   match the Entra principal name - for managed identities that is the
   identity name (`id-<workload>-<key>` from the `workload_identity_names`
   output, e.g. `id-meridian-router`), which is also what `POSTGRES_USER`
   carries. As the Entra admin, on the `postgres` database:

   ```sql
   SELECT * FROM pg_catalog.pgaadauth_create_principal('id-meridian-router', false, false);
   ```

   Repeat for `id-meridian-extractor`, `id-meridian-failure-handler`
   (plus status-write grants), and `id-meridian-api`. Until those roles
   exist, pods authenticate as identities PostgreSQL doesn’t know and
   the DB is unreachable.
3. **TLS / custom hostname.** `30-gateway.yaml` terminates TLS at the AGC
   frontend (HTTPS :443) with the `ops-tls` Secret synced from Key Vault by
   the CSI driver (`03-secretproviderclasses.yaml`). The certificate is
   issued outside this stack (e.g. DigiCert or an internal PKI) and uploaded
   by operations as PEM secrets; set Terraform `ops_hostname` plus
   `ops_tls_certificate_secret_name` / `ops_tls_key_secret_name` to name
   them. The `ops-api` Deployment mounts the class (20- sorts before 30-),
   which triggers the sync; Terraform manages the parent DNS zone + CNAME
   to the frontend. Until the Secret syncs, the Gateway reports not
   programmed and serves nothing - the safe failure mode; there is
   deliberately no HTTP listener.
4. **AGC namespace label.** `40-networkpolicies.yaml` allows ingress from
   namespace `azure-alb-system`; if your AGC controller install
   namespaces pods differently, update the two `allow-from-agc` policies or
   the UI/API will be unreachable through the Gateway.
5. **Collector cadence.** One nightly CronJob sweep (02:00 Asia/Singapore) is a placeholder: per-partner
   due-checks happen in application code against the `partners` table
   (populated from Terraform’s `partners` variable). Split into per-cadence
   CronJobs when partners need different schedules. SFTP collector egress
   is pinned to each pull partner’s `destination_cidrs`
   (`40-networkpolicies.yaml`, regenerated by CI between its BEGIN/END
   markers) and fails closed if a host resolves outside them - update
   `partners.pull.destination_cidrs` in tfvars before an SFTP partner
   moves hosts. TCP 443 is not pinned in effect: the token-exchange
   policy above opens 443 to the internet for every ingest pod, the
   collector included, so API destinations in the same field are the
   intended endpoints but are not exclusively enforced by NetworkPolicy.
6. **NetworkPolicy window.** `40-` sorts after the workloads; on a fresh
   cluster there is a brief window where pods run before default-deny lands.
   Apply `40-networkpolicies.yaml` right after the namespaces if that window
   matters to you.
7. **Vendor secrets.** `03-secretproviderclasses.yaml` has one example object.
   Add one Key Vault secret per pull partner credential
   (`pull-<slug>-sftp-password`, `pull-<slug>-api-key`) and one `objects`
   entry each; the collector reads them from `/mnt/secrets/kv`.
