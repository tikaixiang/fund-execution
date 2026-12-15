variable "location" {
  description = "Azure region for all resources."
  type        = string
  default     = "southeastasia"
}

variable "workload" {
  description = "Short workload token used to build resource names. Lowercase alphanumeric only; it is embedded into the globally unique storage account names."
  type        = string
  default     = "meridian"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{2,11}$", var.workload))
    error_message = "The workload must be 3-12 characters, start with a letter, and contain only lowercase letters and digits."
  }
}

variable "environment" {
  description = "Deployment environment."
  type        = string
  default     = "prod"

  validation {
    condition     = contains(["dev", "test", "prod"], var.environment)
    error_message = "The environment must be one of `dev`, `test` or `prod`. It gates whether the `raw` immutability policy is locked, so a typo here would silently leave originals unprotected."
  }
}

variable "tags" {
  description = "Tags applied to every resource created by this configuration."
  type    = map(string)
  default = {
    project    = "meridian-fund-execution"
    managed_by = "terraform"
  }
}

# ---------------------------------------------------------------------------
# Blob Storage
# ---------------------------------------------------------------------------

variable "storage_firewall_default_action" {
  description = "Default action of both storage firewalls. Keep `Deny` in every deployed environment; set to `Allow` only for a throwaway sandbox."
  type        = string
  default     = "Deny"

  validation {
    condition     = contains(["Allow", "Deny"], var.storage_firewall_default_action)
    error_message = "The storage firewall default action must be either `Allow` or `Deny`."
  }
}

variable "landing_public_network_access" {
  description = "Public network access for the SFTP landing account. This is Enabled by design: 12 external partners upload over the public internet to the SFTP endpoint, and private connectivity from every partner is not realistic. Access is gated by the storage firewall (partner IPs plus the ops egress allow-list), per-partner SSH keys and container scopes."
  type        = string
  default     = "Enabled"

  validation {
    condition     = contains(["Enabled", "Disabled", "SecuredByPerimeter"], var.landing_public_network_access)
    error_message = "Public network access must be one of `Enabled`, `Disabled` or `SecuredByPerimeter`."
  }
}

variable "data_public_network_access" {
  description = "Public network access for the internal data account. Enabled so operator browsers/workloads outside the VNet can reach the blob endpoint, gated by the storage firewall ip_rules (exactly var.ops_allowed_cidrs) and Entra RBAC. The private endpoint remains the in-VNet path. Set to `Disabled` again if a future case-1 connection (corporate VPN routed into the VNet) makes the public endpoint unnecessary - see README 'With more time'."
  type        = string
  default     = "Enabled"

  validation {
    condition     = contains(["Enabled", "Disabled", "SecuredByPerimeter"], var.data_public_network_access)
    error_message = "Public network access must be one of `Enabled`, `Disabled` or `SecuredByPerimeter`."
  }
}

variable "raw_retention_days" {
  description = "Retention in days for the container-level immutability policy on `raw` in the data account. Required: with a single prod deployment there is no environment in which originals may be left unprotected. 1 day is the minimum Azure accepts."
  type        = number

  validation {
    condition     = var.raw_retention_days >= 1
    error_message = "The raw retention period must be at least 1 day."
  }
}

# ---------------------------------------------------------------------------
# Networking
# ---------------------------------------------------------------------------

variable "vnet_address_space" {
  description = "Address space for the platform VNet. Must not overlap with any peered or on-premises range."
  type        = list(string)
  default     = ["10.20.0.0/16"]
}

variable "aks_subnet_prefixes" {
  description = "Address prefixes for the AKS node pool subnet. Sized for Azure CNI: roughly one address per pod plus one per node."
  type        = list(string)
  default     = ["10.20.0.0/20"]
}

variable "private_endpoint_subnet_prefixes" {
  description = "Address prefixes for the private endpoint subnet. One address per private endpoint."
  type        = list(string)
  default     = ["10.20.16.0/24"]
}

variable "agc_subnet_prefixes" {
  description = "Address prefixes for the Application Gateway for Containers subnet. Azure requires the subnet to be delegated to `Microsoft.ServiceNetworking/trafficControllers`, so it cannot be shared with anything else."
  type        = list(string)
  default     = ["10.20.18.0/24"]
}

variable "postgres_subnet_prefixes" {
  description = "Address prefixes for the PostgreSQL subnet. Flexible Server VNet integration takes the whole subnet through service delegation, so nothing else can live in it."
  type        = list(string)
  default     = ["10.20.19.0/24"]
}

variable "vnet_dns_servers" {
  description = "DNS servers handed to everything in the VNet. `168.63.129.16` is Azure's own resolver; it is what makes `blob.core.windows.net` resolve to the private endpoint addresses from inside the VNet. Leave it unless you run your own resolver."
  type        = list(string)
  default     = ["168.63.129.16"]
}

# ---------------------------------------------------------------------------
# Operations access
# ---------------------------------------------------------------------------

variable "ops_allowed_cidrs" {
  description = "Public egress ranges of the operations team (the corporate VPN egress), used four times from this one list so the gates cannot drift apart: as the WAF allow-list in front of the ops UI, as the Entra trusted named location that Conditional Access excludes, as the storage firewall ip_rules on both storage accounts, and as the AKS API server authorized_ip_ranges for operator kubectl access. Required, because a WAF/firewall with no allow-list would be either open or useless. Individual addresses are written as /32."
  type        = list(string)

  validation {
    condition = length(var.ops_allowed_cidrs) > 0 && alltrue([
      for cidr in var.ops_allowed_cidrs :
      can(cidrhost(cidr, 0)) && try(tonumber(split("/", cidr)[1]), 0) > 0
    ])
    error_message = "`ops_allowed_cidrs` must be a non-empty list of CIDR blocks, and no entry may be `/0` - that would allow the whole internet into the ops UI and make the Conditional Access exclusion meaningless."
  }
}

variable "ops_group_object_id" {
  description = "Object ID of the Entra group that holds the operations team. Members receive read-only access to `raw`, `extracted` and the landing account; the network condition is the storage firewall allow-list (var.ops_allowed_cidrs - the corporate VPN egress), and the Conditional Access policy is scoped to this group. Leave it null to grant no human access at all - but note that the Conditional Access policy then targets every user in the tenant, so set it before the first real apply."
  type        = string
  default     = null

  validation {
    condition     = var.ops_group_object_id == null || can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", var.ops_group_object_id))
    error_message = "`ops_group_object_id` must be the object ID of an Entra group (a GUID), not its display name."
  }
}

variable "ops_hostname" {
  description = "Custom FQDN for the ops UI, e.g. ops.example.com. When set, Terraform creates the parent Azure DNS zone (the hostname with its first label stripped - delegate subdomains at your registrar accordingly) plus a CNAME to the AGC frontend, and the Gateway serves HTTPS on this name. Leave null to serve only the AGC frontend FQDN."
  type        = string
  default     = null

  validation {
    condition     = var.ops_hostname == null || can(regex("^[^.]+\\.[^.]+\\..+$", var.ops_hostname))
    error_message = "`ops_hostname` must be a fully qualified domain name with at least three labels, e.g. ops.example.com - the first label becomes the DNS record name and the rest becomes the Azure DNS zone."
  }
}

variable "ops_tls_certificate_secret_name" {
  description = "Name of the Key Vault secret holding the PEM certificate chain for ops_hostname (full chain, PEM), issued outside this stack and uploaded by operations. Synced into the cluster as the ops-tls Secret's tls.crt by the CSI driver (see infra/k8s/03-secretproviderclasses.yaml). Must be set together with ops_tls_key_secret_name."
  type        = string
  default     = null
}

variable "ops_tls_key_secret_name" {
  description = "Name of the Key Vault secret holding the PEM private key for ops_hostname. Synced into the cluster as the ops-tls Secret's tls.key. Must be set together with ops_tls_certificate_secret_name."
  type        = string
  default     = null
}

check "ops_tls_pairing" {
  assert {
    condition     = (var.ops_tls_certificate_secret_name == null) == (var.ops_tls_key_secret_name == null)
    error_message = "Set both ops_tls_certificate_secret_name and ops_tls_key_secret_name, or neither - a certificate without its key (or vice versa) leaves the HTTPS listener unprogrammable."
  }
  assert {
    condition     = var.ops_hostname == null || var.ops_tls_certificate_secret_name != null
    error_message = "ops_hostname is set but no TLS certificate/key secrets are configured: the Gateway's HTTPS listener needs the ops-tls Secret (see infra/k8s/03-secretproviderclasses.yaml). Upload the PEM cert and key to Key Vault and name them in ops_tls_certificate_secret_name / ops_tls_key_secret_name."
  }
}

# ---------------------------------------------------------------------------
# Compute
# ---------------------------------------------------------------------------

variable "aks_system_node_vm_size" {
  description = "VM size for the AKS system node pool. Three nodes, one per availability zone."
  type        = string
  default     = "Standard_D4s_v5"
}

variable "aks_worker_node_vm_size" {
  description = "VM size for the worker node pool that runs the ingest, unzip and extraction jobs. Parsing and PDF extraction are the sizing driver, not the web UI."
  type        = string
  default     = "Standard_D8s_v5"
}

variable "aks_service_cidr" {
  description = "Kubernetes service CIDR. Must not overlap the VNet address space or any peered network. Pods do not use it - Azure CNI allocates pod addresses from the node subnet."
  type        = string
  default     = "10.30.0.0/16"
}

variable "aks_dns_service_ip" {
  description = "Cluster DNS address, inside `aks_service_cidr`."
  type        = string
  default     = "10.30.0.10"
}

# ---------------------------------------------------------------------------
# Data and AI
# ---------------------------------------------------------------------------

variable "postgres_admin_group" {
  description = "Entra group that becomes the PostgreSQL administrator. Password authentication is disabled by design, so without this there is no way to log in to the server at all. Set it before the first apply."
  type = object({
    object_id    = string
    display_name = string
  })
  default = null

  validation {
    condition     = var.postgres_admin_group == null || can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", var.postgres_admin_group.object_id))
    error_message = "`postgres_admin_group.object_id` must be the object ID of an Entra group (a GUID)."
  }
}

variable "openai_model_name" {
  description = "Model to deploy on the assistant's Azure OpenAI account. Availability and quota are per region and per subscription, so this is configuration rather than a constant."
  type        = string
  default     = "gpt-4o"
}

variable "openai_model_version" {
  description = "Version of `openai_model_name` to pin. Pinning avoids a silent model change under the assistant."
  type        = string
  default     = "2024-11-20"
}

variable "openai_model_capacity" {
  description = "Deployment capacity in thousands of tokens per minute (TPM). 30 means 30k TPM, which is the smallest useful quota for an interactive assistant."
  type        = number
  default     = 30

  validation {
    condition     = var.openai_model_capacity >= 1
    error_message = "`openai_model_capacity` is expressed in thousands of TPM and must be at least 1."
  }
}

# ---------------------------------------------------------------------------
# Partners
# ---------------------------------------------------------------------------

variable "partners" {
  description = "One entry per external partner, keyed by the partner slug used in the SFTP username and in the `landing-<slug>` container name. Push partners need an SSH public key and at least one source IP; pull partners need a `pull` block describing where we collect from, including the committed destination IPs/CIDRs the host resolves within (SFTP destinations pin the collector's TCP 22 egress; TCP 443 remains open for Entra token exchange)."
  type = map(object({
    delivery       = string
    allowed_ips    = optional(list(string), [])
    ssh_public_key = optional(string)

    pull = optional(object({
      protocol          = string
      host              = string
      schedule          = string
      destination_cidrs = list(string)
    }))
  }))
  default = {}

  validation {
    condition = alltrue([
      for slug in keys(var.partners) :
      can(regex("^[a-z0-9]{3,55}$", slug))
    ])
    error_message = "Partner slugs must be 3-55 characters of lowercase letters and digits only. Azure allows no other characters in an SFTP local user name, and the slug becomes that user name as well as the `landing-<slug>` container (container names are capped at 63 characters)."
  }

  validation {
    condition = alltrue([
      for slug, partner in var.partners :
      contains(["push", "pull"], partner.delivery)
    ])
    error_message = "Every partner needs `delivery = \"push\"` (they upload to us over SFTP) or `delivery = \"pull\"` (we collect from them)."
  }

  validation {
    condition = alltrue([
      for slug, partner in var.partners :
      partner.delivery != "push" || (
        partner.ssh_public_key != null &&
        length(partner.allowed_ips) > 0 &&
        alltrue([for cidr in partner.allowed_ips : !endswith(cidr, "/0")])
      )
    ])
    error_message = "A push partner needs an SSH public key and at least one source IP, and no source IP may be `/0`. Without the key no SFTP user can be created; without the IP the storage firewall would admit the internet."
  }

  validation {
    condition = alltrue([
      for slug, partner in var.partners :
      partner.delivery != "pull" || (
        try(partner.pull.protocol, null) != null &&
        contains(["sftp", "api"], try(partner.pull.protocol, "")) &&
        try(length(partner.pull.host), 0) > 0 &&
        can(regex("^\\S+(\\s+\\S+){4}$", try(partner.pull.schedule, ""))) &&
        length(try(partner.pull.destination_cidrs, [])) > 0 &&
        alltrue([for c in try(partner.pull.destination_cidrs, []) : can(cidrhost(strcontains(c, "/") ? c : "${c}/32", 0)) && !endswith(c, "/0")])
      )
    ])
    error_message = "A pull partner needs `pull = { protocol, host, schedule, destination_cidrs }` with protocol `sftp` or `api` (plain FTP is not allowed), a non-empty host, a five-field cron schedule, and at least one destination CIDR (bare IP or CIDR, never `/0`) that the host resolves within - these CIDRs pin the collector's SFTP egress on TCP 22 (fails closed outside them); TCP 443 remains open for Entra token exchange, so API destinations are declared here but not exclusively enforced by NetworkPolicy."
  }
}
