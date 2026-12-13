# Operator access, end to end.
#
# Storage reads: the ops Entra group
# holds Storage Blob Data Reader on `raw`, `extracted` and the landing
# account. The network condition is the storage firewall allow-list
# (var.ops_allowed_cidrs - the corporate VPN egress): being in the group from
# an unlisted IP reaches nothing, and being on a listed IP outside the group
# gets a 403. Neither condition substitutes for the other.
#
# UI access (40_ops_access): the WAF allow-list in ingress.tf is the network
# gate; this file is the identity gate. azuread_named_location.ops carries
# exactly var.ops_allowed_cidrs - the same list, from the same variable, so the
# two gates cannot drift apart - and the Conditional Access policy blocks
# sign-in from anywhere else for the ops group.
#
# Break-glass is deliberately not here: PIM-eligible Graph assignments
# have no stable provider support and would drift silently. It stays a runbook.
resource "azurerm_role_assignment" "ops_read" {
  for_each = local.ops_read_scopes

  scope                = each.value
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = var.ops_group_object_id
}

# Cluster access for the same group: the Cluster User role lets members fetch
# a user kubeconfig (`az aks get-credentials --format exec`, kubelogin) from
# the allow-listed egress - the API server's authorized_ip_ranges in aks.tf
# are the network condition, this role is the identity condition. Deliberately
# the *User* role, not Cluster Admin: standing admin stays break-glass/PIM,
# and pod exec/logs beyond the user role's Kubernetes RBAC bindings are an
# admin action, not a daily ops action.
resource "azurerm_role_assignment" "ops_aks_cluster_user" {
  count = var.ops_group_object_id == null ? 0 : 1

  scope                = azurerm_kubernetes_cluster.main.id
  role_definition_name = "Azure Kubernetes Service Cluster User Role"
  principal_id         = var.ops_group_object_id
}

# Portal visibility also needs Reader on the resource group (management
# plane only; it grants no data access). It is not created here: Reader on
# the group is a subscription-level group grant this module does not own, and
# granting it from the same stack that defines the ops group would be circular.

# ---------------------------------------------------------------------------
# Entra: trusted location + Conditional Access
# ---------------------------------------------------------------------------

resource "azuread_named_location" "ops" {
  display_name = "${var.workload} ops egress"

  ip {
    ip_ranges = var.ops_allowed_cidrs
    trusted   = true
  }
}

resource "azuread_conditional_access_policy" "ops_ip_restriction" {
  display_name = "${var.workload} ops IP restriction"
  state        = "enabled"

  conditions {
    client_app_types = ["all"]

    applications {
      included_applications = ["All"]
    }

    users {
      # Scoped to the ops group when one is designated. With no group set the
      # policy targets every user in the tenant - which is the safe failure
      # mode (deny more, not less), but it is why ops_group_object_id should
      # be set before the first real apply.
      included_groups = var.ops_group_object_id == null ? [] : [var.ops_group_object_id]
      included_users  = var.ops_group_object_id == null ? ["All"] : []
    }

    locations {
      included_locations = ["All"]
      excluded_locations = [azuread_named_location.ops.id]
    }
  }

  grant_controls {
    operator          = "OR"
    built_in_controls = ["block"]
  }
}
