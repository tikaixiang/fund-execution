# Blob lifecycle policies: the safety net under the application-level purge
# and tiering behaviour the architecture diagrams describe.
#
# What lifecycle management can and cannot do, because it shapes these rules:
#
#   * Actions are tier changes and deletes within a container. A rule cannot
#     copy a blob into another container, so nothing here moves files into
#     `archive` - that remains an application copy, and tiering below is
#     within-container tiering.
#   * Delete does not work on blobs in an immutable container, and tiering
#     immutable originals is not a supported way to age `raw`. `raw` therefore
#     deliberately has no rule: it stays Hot under its locked retention
#     policy, which is the cost of the WORM guarantee.
#   * Prefix filters are container-scoped paths (`extracted/...`), which is
#     what keeps each rule inside one container on the shared data account.
#
# Landing (transient drop zone): the router purges each file once its copy in
# `raw` is confirmed. This rule is the backstop for files whose processing
# died before that point - 30 days is long enough to debug a FAILED file,
# short enough that the drop zone cannot silently become a second system of
# record. Files that never reached `raw` are not recoverable after it fires;
# that is the accepted meaning of "transient".
resource "azurerm_storage_management_policy" "landing" {
  storage_account_id = azurerm_storage_account.landing.id

  rule {
    name    = "expire-landing"
    enabled = true

    filters {
      prefix_match = ["landing-"]
      blob_types   = ["blockBlob"]
    }

    actions {
      base_blob {
        delete_after_days_since_modification_greater_than = 30
      }
    }
  }
}

# Data account:
#
#   extracted - working output, fully reproducible from `raw`. Cool it after
#               30 idle days to stop paying Hot rates for derivatives, and
#               delete after 180: reprocessing regenerates it from the
#               immutable original.
#   archive   - long-term copies parked by the application. They are already
#               the cold copy, so the only job left is pushing them to the
#               Archive tier after 90 idle days. Nothing deletes from here;
#               retention of archive contents follows the same horizon as
#               `raw` and is an application/operator decision, not a timer.
#   quarantine- malware-flagged originals moved by the router (see
#               storage_data.tf). Investigation holding only: expire after
#               90 days so a malicious blob cannot silently become a
#               permanent resident, malicious or not.
resource "azurerm_storage_management_policy" "data" {
  storage_account_id = azurerm_storage_account.data.id

  rule {
    name    = "extracted-cool-then-expire"
    enabled = true

    filters {
      prefix_match = ["extracted/"]
      blob_types   = ["blockBlob"]
    }

    actions {
      base_blob {
        tier_to_cool_after_days_since_modification_greater_than    = 30
        delete_after_days_since_modification_greater_than          = 180
      }
    }
  }

  rule {
    name    = "quarantine-expire"
    enabled = true

    filters {
      prefix_match = ["quarantine/"]
      blob_types   = ["blockBlob"]
    }

    actions {
      base_blob {
        delete_after_days_since_modification_greater_than = 90
      }
    }
  }

  rule {
    name    = "archive-to-archive-tier"
    enabled = true

    filters {
      prefix_match = ["archive/"]
      blob_types   = ["blockBlob"]
    }

    actions {
      base_blob {
        tier_to_archive_after_days_since_modification_greater_than = 90
      }
    }
  }
}
