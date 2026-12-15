# Meridian - Terraform tests

Native `terraform test` suites (Terraform >= 1.7, azurerm `~> 5.16`, azuread `~> 3.0`) that encode the
architecture in `meridian_architecture.png`. All runs use `command = plan` with mocked providers,
so they need no Azure credentials and finish in seconds.

```bash
cd <your-module-root>          # tests/ must sit next to your .tf files
terraform init -backend=false
terraform test                 # all files
terraform test -filter=tests/20_data_protection.tftest.hcl
```

## Provider version

`versions.tf` (included) pins `hashicorp/azurerm ~> 5.16` (>= 5.16.0, < 6.0.0). Put these constraints in
your module: test files cannot pin providers themselves, and `mock_provider "azurerm"` validates every
attribute against the schema of the version Terraform installs, so renamed or removed attributes in 5.x
fail at `terraform test` time with a clear error.

AzureRM 5.0 removed many deprecated properties and moved some settings (e.g. storage account queue
properties and static website) into dedicated resources. These tests only touch attributes I expect to
be stable, but I could not read the full per-resource 5.0 upgrade guide, so none were individually
verified against 5.16. Two to watch: storage container/share now expose `id` instead of
`resource_manager_id` (relevant to the argument name on the immutability policy resource), and the
storage account uses the string `public_network_access` (`Enabled`/`Disabled`/`SecuredByPerimeter`)
while container registry, cognitive accounts, Key Vault, Service Bus and PostgreSQL still use the
boolean `public_network_access_enabled`.

> Status: syntax-checked with an HCL parser only. Terraform was not available where these were
> written, so they have **not** been executed against a real module. Expect to adjust resource
> addresses or attribute names on first run.

## What each file checks

| File | Architecture layer |
|---|---|
| `00_variables` | Input validation (open ops CIDRs, bad partner config, short WORM retention, plain FTP...) |
| `10_ingestion` | SFTP landing account, one landing container per partner, per-partner local users scoped to their own container only, Event Grid, Service Bus + DLQ, NAT static IP |
| `20_data_protection` | `raw/` WORM (Write Once, Read Many), private data account, Key Vault, PostgreSQL HA, private endpoints, least-privilege RBAC |
| `30_compute` | Private zonal AKS, Workload Identity, KEDA add-on, NAT egress, worker pool, ACR |
| `40_ops_access` | App Gateway for Containers, WAF IP allow-list, Entra Conditional Access |
| `50_ai` | Azure OpenAI, Document Intelligence (private, key-less) |
| `60_security_governance` | Defender for Cloud plans (Storage malware scanning, Containers, Key Vault) and tagging |

## Module contract the tests assume

**Variables:** `location`, `ops_allowed_cidrs` (list, no `0.0.0.0/0`),
`raw_retention_days` (>= 1), `partners` = map keyed `[a-z0-9]{3,55}` (the key becomes part of the container name `landing-<key>`) of
`{ delivery = "push"|"pull", allowed_ips = list(string), ssh_public_key = optional(string),
pull = optional({ protocol = "sftp"|"api", host, schedule = cron,
destination_cidrs = non-empty list of IP/CIDR, never /0 }) }` (pull destinations pin the collector egress NetworkPolicy).

**Resource addresses:**

- Storage: `azurerm_storage_account.{landing,data}`, `azurerm_storage_container.landing[for_each ALL partners]` (name `landing-<partner>`), `azurerm_storage_container.{raw,extracted,archive}`,
  `azurerm_storage_account_local_user.partner[for_each push partners]`,
  `azurerm_storage_container_immutability_policy.this["raw"]` (for_each; `locked = true`)
- Messaging: `azurerm_eventgrid_system_topic.landing`, `azurerm_eventgrid_system_topic_event_subscription.blob_created`,
  `azurerm_servicebus_namespace.main`, `azurerm_servicebus_queue.this[for_each]`
- Network: `azurerm_public_ip.nat`, `azurerm_nat_gateway.egress`, `azurerm_nat_gateway_public_ip_association.egress`,
  `azurerm_subnet_nat_gateway_association.aks`, `azurerm_private_endpoint.this[for_each]`
- Compute: `azurerm_kubernetes_cluster.main`, `azurerm_kubernetes_cluster_node_pool.workers`, `azurerm_container_registry.main`
- Data/security: `azurerm_key_vault.main`, `azurerm_postgresql_flexible_server.main`,
  `azurerm_postgresql_flexible_server_configuration.require_secure_transport`,
  `azurerm_role_assignment.{router_raw_writer,workers_raw_reader,api_blob_delegator,assistant_openai_user}`
- Ops access: `azurerm_application_load_balancer.ops`, `azurerm_application_load_balancer_frontend.ops`,
  `azurerm_web_application_firewall_policy.ops`, `azuread_named_location.ops`,
  `azuread_conditional_access_policy.ops_ip_restriction`
- AI: `azurerm_cognitive_account.{openai,docintel}`, `azurerm_cognitive_deployment.assistant`
- Security/governance: `azurerm_security_center_subscription_pricing.this[for_each]`, `azurerm_resource_group.main`

Isolation model: each partner has its own container (`landing-<partner>`) and its local user's only
permission scope is that container. A home directory is just the starting folder, not a restriction, so a
shared container would let one partner browse another's files. Pull partners also get a container (the
collector writes there) but no SFTP user.

Notes on how the tests are written:

- Assertions only touch attributes set in configuration (not provider-computed IDs), because plan-mode
  mocks leave computed values unknown.
- "Resource exists" checks use `length([resource.address]) == N`; an undeclared address fails at load time.
- If your module uses the account-level `immutability_policy` block instead of
  `azurerm_storage_container_immutability_policy`, rewrite the WORM runs in `20_data_protection`.

## Not covered by Terraform tests

- Kubernetes objects: KEDA `ScaledObject`s, CronJobs, NetworkPolicies, pod identities (use `helm unittest`, Kyverno or conftest).
- IP-bound SAS downloads (set in application code via `signedIP`).
- Router behaviour: landing -> raw copy, hashing, dedupe, purging landing.
- Behavioural checks such as "a failed file shows FAILED with a reason" (integration/E2E tests).
