###############################################################################
# HIPAC - network.tf
# VNet / Subnet / NSG / Private Endpoint（Function App・Key Vault）
###############################################################################

###############################################################################
# Virtual Network
###############################################################################

resource "azurerm_virtual_network" "hipac" {
  name                = "hipac-vnet"
  location            = azurerm_resource_group.hipac.location
  resource_group_name = azurerm_resource_group.hipac.name
  address_space       = ["10.10.0.0/16"]

  tags = local.common_tags
}

###############################################################################
# Subnets
###############################################################################

# Azure Functions 用サブネット（VNet Integration）
resource "azurerm_subnet" "functions" {
  name                 = "hipac-subnet-functions"
  resource_group_name  = azurerm_resource_group.hipac.name
  virtual_network_name = azurerm_virtual_network.hipac.name
  address_prefixes     = ["10.10.1.0/24"]

  delegation {
    name = "hipac-functions-delegation"
    service_delegation {
      name    = "Microsoft.Web/serverFarms"
      actions = ["Microsoft.Network/virtualNetworks/subnets/action"]
    }
  }
}

# Private Endpoint 用サブネット（Key Vault・Storage Account）
resource "azurerm_subnet" "private_endpoints" {
  name                 = "hipac-subnet-pe"
  resource_group_name  = azurerm_resource_group.hipac.name
  virtual_network_name = azurerm_virtual_network.hipac.name
  address_prefixes     = ["10.10.2.0/24"]

  private_endpoint_network_policies_enabled = false
}

###############################################################################
# Network Security Group（Functions サブネット）
###############################################################################

resource "azurerm_network_security_group" "functions" {
  name                = "hipac-nsg-functions"
  location            = azurerm_resource_group.hipac.location
  resource_group_name = azurerm_resource_group.hipac.name

  # IoT Hub イベントの受信（AMQP / HTTPS）
  security_rule {
    name                       = "AllowIoTHubInbound"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_ranges    = ["443", "5671", "5672"]
    source_address_prefix      = "AzureIoTHub"
    destination_address_prefix = "*"
  }

  # Logic Apps への HTTP コール（送信）
  security_rule {
    name                       = "AllowLogicAppsOutbound"
    priority                   = 110
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefix      = "*"
    destination_address_prefix = "AzureConnectors"
  }

  # Log Analytics への送信
  security_rule {
    name                       = "AllowLogAnalyticsOutbound"
    priority                   = 120
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefix      = "*"
    destination_address_prefix = "AzureMonitor"
  }

  # その他の送信をすべて拒否（最小権限原則）
  security_rule {
    name                       = "DenyAllOutbound"
    priority                   = 4096
    direction                  = "Outbound"
    access                     = "Deny"
    protocol                   = "*"
    source_port_range          = "*"
    destination_port_range     = "*"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  tags = local.common_tags
}

resource "azurerm_subnet_network_security_group_association" "functions" {
  subnet_id                 = azurerm_subnet.functions.id
  network_security_group_id = azurerm_network_security_group.functions.id
}

###############################################################################
# Private Endpoint - Key Vault
###############################################################################

resource "azurerm_private_endpoint" "key_vault" {
  name                = "hipac-pe-kv"
  location            = azurerm_resource_group.hipac.location
  resource_group_name = azurerm_resource_group.hipac.name
  subnet_id           = azurerm_subnet.private_endpoints.id

  private_service_connection {
    name                           = "hipac-psc-kv"
    private_connection_resource_id = azurerm_key_vault.hipac.id
    subresource_names              = ["vault"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "hipac-dns-kv"
    private_dns_zone_ids = [azurerm_private_dns_zone.key_vault.id]
  }

  tags = local.common_tags
}

resource "azurerm_private_dns_zone" "key_vault" {
  name                = "privatelink.vaultcore.azure.net"
  resource_group_name = azurerm_resource_group.hipac.name
  tags                = local.common_tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "key_vault" {
  name                  = "hipac-dns-link-kv"
  resource_group_name   = azurerm_resource_group.hipac.name
  private_dns_zone_name = azurerm_private_dns_zone.key_vault.name
  virtual_network_id    = azurerm_virtual_network.hipac.id
  tags                  = local.common_tags
}

###############################################################################
# Private Endpoint - Storage Account
###############################################################################

resource "azurerm_private_endpoint" "storage" {
  name                = "hipac-pe-storage"
  location            = azurerm_resource_group.hipac.location
  resource_group_name = azurerm_resource_group.hipac.name
  subnet_id           = azurerm_subnet.private_endpoints.id

  private_service_connection {
    name                           = "hipac-psc-storage"
    private_connection_resource_id = azurerm_storage_account.hipac.id
    subresource_names              = ["blob"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "hipac-dns-storage"
    private_dns_zone_ids = [azurerm_private_dns_zone.storage.id]
  }

  tags = local.common_tags
}

resource "azurerm_private_dns_zone" "storage" {
  name                = "privatelink.blob.core.windows.net"
  resource_group_name = azurerm_resource_group.hipac.name
  tags                = local.common_tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "storage" {
  name                  = "hipac-dns-link-storage"
  resource_group_name   = azurerm_resource_group.hipac.name
  private_dns_zone_name = azurerm_private_dns_zone.storage.name
  virtual_network_id    = azurerm_virtual_network.hipac.id
  tags                  = local.common_tags
}
