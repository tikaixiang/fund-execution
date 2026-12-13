resource "azurerm_virtual_network" "this" {
  name                = "vnet-${var.workload}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  address_space       = var.vnet_address_space

  # Everything in the VNet inherits these. Keeping Azure's resolver here is
  # what makes blob names resolve to the private endpoint addresses from
  # inside the VNet; it also serves any future case-1 connection (corporate
  # VPN routed into the VNet) whose clients receive these servers.
  dns_servers = var.vnet_dns_servers

  tags = merge(local.tags, { role = "network" })
}

# Node pool subnet. Default outbound access is disabled so that every packet
# leaving the cluster uses the NAT gateway below - partners have to allow-list
# a single predictable address.
resource "azurerm_subnet" "aks" {
  name                            = "snet-aks"
  resource_group_name             = azurerm_resource_group.main.name
  virtual_network_name            = azurerm_virtual_network.this.name
  address_prefixes                = var.aks_subnet_prefixes
  default_outbound_access_enabled = false
}

# Private endpoint subnet. Azure requires private endpoint network policies to
# be disabled (or explicitly enabled) on the subnet before private endpoints
# can be created in it.
resource "azurerm_subnet" "private_endpoints" {
  name                              = "snet-pe"
  resource_group_name               = azurerm_resource_group.main.name
  virtual_network_name              = azurerm_virtual_network.this.name
  address_prefixes                  = var.private_endpoint_subnet_prefixes
  private_endpoint_network_policies = "Disabled"
  default_outbound_access_enabled   = false
}

# (No GatewaySubnet: operator access to storage is the public endpoint +
# IP allow-list model in storage_data.tf/storage_landing.tf.)

# Application Gateway for Containers subnet. Must be delegated to
# Microsoft.ServiceNetworking/trafficControllers; the delegation is what the
# AGC control plane attaches its managed frontend IPs to.
resource "azurerm_subnet" "agc" {
  name                 = "snet-agc"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = var.agc_subnet_prefixes

  delegation {
    name = "agc-delegation"
    service_delegation {
      name    = "Microsoft.ServiceNetworking/trafficControllers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/action"]
    }
  }
}

# PostgreSQL Flexible Server VNet integration takes the whole subnet via
# service delegation, so nothing else may live here.
resource "azurerm_subnet" "postgres" {
  name                 = "snet-postgres"
  resource_group_name  = azurerm_resource_group.main.name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = var.postgres_subnet_prefixes

  delegation {
    name = "postgres-delegation"
    service_delegation {
      name    = "Microsoft.DBforPostgreSQL/flexibleServers"
      actions = [
        "Microsoft.Network/virtualNetworks/subnets/join/action",
      ]
    }
  }

}

# ---------------------------------------------------------------------------
# Deterministic egress
# ---------------------------------------------------------------------------

# Pull partners allow-list this address on their SFTP servers / APIs. It is the
# whole reason the cluster egresses through a NAT gateway instead of the
# default outbound access addresses, which Azure does not expose as stable IPs.
resource "azurerm_public_ip" "nat" {
  name                = "pip-${var.workload}-nat"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  allocation_method   = "Static"
  sku                 = "Standard"

  tags = merge(local.tags, { role = "egress" })
}

resource "azurerm_nat_gateway" "egress" {
  name                    = "ng-${var.workload}"
  resource_group_name     = azurerm_resource_group.main.name
  location                = azurerm_resource_group.main.location
  sku_name                = "Standard"
  idle_timeout_in_minutes = 10

  tags = merge(local.tags, { role = "egress" })
}

resource "azurerm_nat_gateway_public_ip_association" "egress" {
  nat_gateway_id       = azurerm_nat_gateway.egress.id
  public_ip_address_id = azurerm_public_ip.nat.id
}

resource "azurerm_subnet_nat_gateway_association" "aks" {
  subnet_id      = azurerm_subnet.aks.id
  nat_gateway_id = azurerm_nat_gateway.egress.id
}

# ---------------------------------------------------------------------------
# Private DNS zones
# ---------------------------------------------------------------------------

locals {
  private_dns_zones = {
    blob        = "privatelink.blob.core.windows.net"
    servicebus  = "privatelink.servicebus.windows.net"
    keyvault    = "privatelink.vaultcore.azure.net"
    openai      = "privatelink.openai.azure.com"
    cognitiveservices = "privatelink.cognitiveservices.azure.com"
    acr         = "privatelink.azurecr.io"
    postgres    = "privatelink.postgres.database.azure.com"
  }
}

resource "azurerm_private_dns_zone" "this" {
  for_each = local.private_dns_zones

  name                = each.value
  resource_group_name = azurerm_resource_group.main.name

  tags = merge(local.tags, { role = "network" })
}

resource "azurerm_private_dns_zone_virtual_network_link" "this" {
  for_each = local.private_dns_zones

  name                = "link-${each.key}-${azurerm_virtual_network.this.name}"
  private_dns_zone_id = azurerm_private_dns_zone.this[each.key].id
  virtual_network_id  = azurerm_virtual_network.this.id
  registration_enabled = false

  tags = merge(local.tags, { role = "network" })
}

# ---------------------------------------------------------------------------
# Private endpoints (single map)
# ---------------------------------------------------------------------------
# PostgreSQL is deliberately absent: Flexible Server VNet integration gives it
# a private IP directly and has no privatelink endpoint of its own. The landing
# blob endpoint is extra to the tested set - cluster workloads read landing
# files over the private path instead of crossing the storage firewall.

locals {
  private_endpoints = {
    data_blob = {
      resource_id        = azurerm_storage_account.data.id
      subresource        = "blob"
      dns_zone_key       = "blob"
      name               = "pe-${local.data_account_name}-blob"
    }
    landing_blob = {
      resource_id        = azurerm_storage_account.landing.id
      subresource        = "blob"
      dns_zone_key       = "blob"
      name               = "pe-${local.landing_account_name}-blob"
    }
    servicebus = {
      resource_id        = azurerm_servicebus_namespace.main.id
      subresource        = "namespace"
      dns_zone_key       = "servicebus"
      name               = "pe-sbns-${var.workload}"
    }
    keyvault = {
      resource_id        = azurerm_key_vault.main.id
      subresource        = "vault"
      dns_zone_key       = "keyvault"
      name               = "pe-kv-${var.workload}"
    }
    openai = {
      resource_id        = azurerm_cognitive_account.openai.id
      subresource        = "account"
      dns_zone_key       = "openai"
      name               = "pe-oai-${var.workload}"
    }
    docintel = {
      resource_id        = azurerm_cognitive_account.docintel.id
      subresource        = "account"
      dns_zone_key       = "cognitiveservices"
      name               = "pe-di-${var.workload}"
    }
    acr = {
      resource_id        = azurerm_container_registry.main.id
      subresource        = "registry"
      dns_zone_key       = "acr"
      name               = "pe-cr${var.workload}${random_string.suffix.result}"
    }
  }
}

resource "azurerm_private_endpoint" "this" {
  for_each = local.private_endpoints

  name                = each.value.name
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  subnet_id           = azurerm_subnet.private_endpoints.id

  private_service_connection {
    name                           = "psc-${each.key}"
    private_connection_resource_id = each.value.resource_id
    subresource_names              = [each.value.subresource]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = [azurerm_private_dns_zone.this[each.value.dns_zone_key].id]
  }

  tags = merge(local.tags, { role = "network" })
}
