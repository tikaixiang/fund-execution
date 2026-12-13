# One SFTP local user per push partner.
#
# Isolation is enforced by data-plane authorization, not by the network:
#
#   * The permission scope names exactly one container, so the partner can
#     only see and write inside `landing-<slug>`.
#   * SFTP cannot traverse between containers on a single connection, so the
#     user cannot escape to another partner's container even though every
#     partner shares the account and the account-level IP allow-list.
#
# The home directory is the root of that container, so partners connect
# straight into their own drop zone with no path to remember. Pull partners
# get a landing container (the collector writes there) but no local user -
# local.push_partners is the whole credential set.
resource "azurerm_storage_account_local_user" "partner" {
  for_each = local.push_partners

  name               = each.key
  storage_account_id = azurerm_storage_account.landing.id
  home_directory     = azurerm_storage_container.landing[each.key].name

  ssh_key_enabled      = true
  ssh_password_enabled = false

  # Upload-only drop zone: create/read/write/list, but no delete and no
  # ownership or permission changes. Landing files are purged by the ingest
  # router, never by the partner.
  permission_scope {
    service       = "blob"
    resource_name = azurerm_storage_container.landing[each.key].name

    permissions {
      create = true
      read   = true
      write  = true
      list   = true
      delete = false
    }
  }

  ssh_authorized_key {
    key         = each.value.ssh_public_key
    description = "${each.key}-pubkey"
  }
}
