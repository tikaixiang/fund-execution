# Meridian infrastructure tests - Terraform >= 1.7 (mock_provider), hashicorp/azurerm ~> 5.16
# (the provider constraint lives in the module's versions.tf; see ../versions.tf)
# Run from the module root:  terraform init -backend=false && terraform test
mock_provider "azurerm" {}
mock_provider "azuread" {}

# The mocked client_config source generates a random non-UUID string for
# tenant_id, which Key Vault and PostgreSQL validators reject at plan time.
# Pin a valid (all-zero) UUID for the mock only; real applies read the live
# tenant from Azure.
override_data {
  target = data.azurerm_client_config.current
  values = {
    tenant_id = "00000000-0000-0000-0000-000000000000"
  }
}

variables {
  location           = "westeurope"
  ops_allowed_cidrs  = ["203.0.113.0/24", "198.51.100.10/32"]
  raw_retention_days = 2555 # 7 years

  # 12 partners: 8 push (SFTP upload to us), 4 pull (we collect via SFTP / API)
  partners = {
    for i in range(1, 13) : format("partner%02d", i) => {
      delivery       = i <= 8 ? "push" : "pull"
      allowed_ips    = ["192.0.2.${i}"]
      ssh_public_key = i <= 8 ? element([
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKL2sEzM1nSMmq3/O3SBccIJjPwGb5strOBTJvsyR+Cw",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJQNDfFITgE6GfQBilQns4kWqACqujIXT+Zp+Lb5Fvp2",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAWn+42noYde9TtlIY76DMkhyFJMa10sO1nhMsI1/oKl",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMGfoX4NugKCnLHUkK4Eyspz5AyRs36vaL4v04ao6KVM",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKmJXNbdD4q5IhPWrGOAZKNtWB9UdWsBsUj46OIZvm+A",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICZCrPIFjSIyVjgXO+5T0mrDc0j3+UROmdQVpV0do5Pe",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIdtyLlg/rn1Et/eKWBvCwBHfShVsXFxovHpf3do0YMq",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIkkKmQ0hxXSyfI2FI0wlEWUcGXE/MMsmKxL1oo4+U2M"
      ], i - 1) : null
      pull = i > 8 ? {
        protocol          = i == 9 ? "api" : "sftp"
        host              = "vendor${i}.example.com"
        schedule          = "0 6 * * *"
        destination_cidrs = ["192.0.2.${i}"]
      } : null
    }
  }
}

# Input validation: bad config must be rejected before anything is planned.

run "baseline_inputs_are_valid" {
  command = plan

  assert {
    condition     = length(var.partners) == 12
    error_message = "Baseline fixture must model all 12 partners."
  }
}

run "accepts_minimum_raw_retention_of_1_day" {
  command = plan
  variables {
    raw_retention_days = 1
  }

  assert {
    condition     = var.raw_retention_days == 1
    error_message = "1 day is the minimum allowed WORM retention and must be accepted."
  }
}

run "rejects_open_ops_allowlist" {
  command = plan
  variables {
    ops_allowed_cidrs = ["0.0.0.0/0"]
  }
  expect_failures = [var.ops_allowed_cidrs]
}

run "rejects_empty_ops_allowlist" {
  command = plan
  variables {
    ops_allowed_cidrs = []
  }
  expect_failures = [var.ops_allowed_cidrs]
}

run "rejects_malformed_ops_cidr" {
  command = plan
  variables {
    ops_allowed_cidrs = ["not-a-cidr"]
  }
  expect_failures = [var.ops_allowed_cidrs]
}

run "rejects_raw_retention_below_1_day" {
  command = plan
  variables {
    raw_retention_days = 0
  }
  expect_failures = [var.raw_retention_days]
}

run "rejects_partner_key_with_uppercase_or_hyphen" {
  command = plan
  variables {
    partners = { "Partner-A" = { delivery = "push", allowed_ips = ["192.0.2.1"], ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKL2sEzM1nSMmq3/O3SBccIJjPwGb5strOBTJvsyR+Cw" } }
  }
  expect_failures = [var.partners]
}

run "rejects_partner_key_too_long_for_container_name" {
  command = plan
  variables {
    partners = { aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa = { delivery = "push", allowed_ips = ["192.0.2.1"], ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKL2sEzM1nSMmq3/O3SBccIJjPwGb5strOBTJvsyR+Cw" } }
  }
  expect_failures = [var.partners]
}

run "rejects_push_partner_without_ssh_key" {
  command = plan
  variables {
    partners = { partner01 = { delivery = "push", allowed_ips = ["192.0.2.1"] } }
  }
  expect_failures = [var.partners]
}

run "rejects_push_partner_without_ip_allowlist" {
  command = plan
  variables {
    partners = { partner01 = { delivery = "push", allowed_ips = [], ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKL2sEzM1nSMmq3/O3SBccIJjPwGb5strOBTJvsyR+Cw" } }
  }
  expect_failures = [var.partners]
}

run "rejects_wildcard_partner_ip" {
  command = plan
  variables {
    partners = { partner01 = { delivery = "push", allowed_ips = ["0.0.0.0/0"], ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKL2sEzM1nSMmq3/O3SBccIJjPwGb5strOBTJvsyR+Cw" } }
  }
  expect_failures = [var.partners]
}

run "rejects_pull_partner_without_pull_config" {
  command = plan
  variables {
    partners = { partner01 = { delivery = "pull", allowed_ips = [] } }
  }
  expect_failures = [var.partners]
}

run "rejects_plain_ftp_pull_protocol" {
  command = plan
  variables {
    partners = { partner01 = { delivery = "pull", allowed_ips = [], pull = { protocol = "ftp", host = "v.example.com", schedule = "0 6 * * *", destination_cidrs = ["192.0.2.1"] } } }
  }
  expect_failures = [var.partners]
}

run "rejects_invalid_cron_schedule" {
  command = plan
  variables {
    partners = { partner01 = { delivery = "pull", allowed_ips = [], pull = { protocol = "sftp", host = "v.example.com", schedule = "every day", destination_cidrs = ["192.0.2.1"] } } }
  }
  expect_failures = [var.partners]
}

run "rejects_pull_partner_without_destination_cidrs" {
  command = plan
  variables {
    partners = { partner01 = { delivery = "pull", allowed_ips = [], pull = { protocol = "sftp", host = "v.example.com", schedule = "0 6 * * *", destination_cidrs = [] } } }
  }
  expect_failures = [var.partners]
}

run "rejects_wildcard_pull_destination_cidr" {
  command = plan
  variables {
    partners = { partner01 = { delivery = "pull", allowed_ips = [], pull = { protocol = "sftp", host = "v.example.com", schedule = "0 6 * * *", destination_cidrs = ["0.0.0.0/0"] } } }
  }
  expect_failures = [var.partners]
}

run "rejects_malformed_pull_destination_cidr" {
  command = plan
  variables {
    partners = { partner01 = { delivery = "pull", allowed_ips = [], pull = { protocol = "api", host = "v.example.com", schedule = "0 6 * * *", destination_cidrs = ["not-an-ip"] } } }
  }
  expect_failures = [var.partners]
}
