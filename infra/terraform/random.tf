# Storage account names are globally unique and capped at 24 lowercase
# alphanumeric characters, so one suffix is generated once and then persisted in
# state. Both accounts share it so their names stay recognisably paired.
resource "random_string" "suffix" {
  length  = 6
  lower   = true
  upper   = false
  numeric = true
  special = false
}
