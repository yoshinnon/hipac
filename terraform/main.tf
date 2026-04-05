###############################################################################
# HIPAC - main.tf
# Providers, Backend, Resource Group, Key Vault, IoT Hub (Standard S1)
###############################################################################

terraform {
  required_version = ">= 1.7.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 3.100"
    }
    azapi = {
      source  = "azure/azapi"
      version = "~> 1.13"
    }
  }

  # Terraform State を Azure Storage Account で管理（仕様書 §5 準拠）
  backend "azurerm" {
    resource_group_name  = "hipac-tfstate-rg"
    storage_account_name = "hipactfstate"   # 実環境では一意の名前に変更
    container_name       = "tfstate"
    key                  = "hipac.terraform.tfstate"
  }
}

provider "azurerm" {
  features {
    key_vault {
      purge_soft_delete_on_destroy    = false
      recover_soft_deleted_key_vaults = true
    }
  }
}

provider "azapi" {}

###############################################################################
# Data Sources
###############################################################################

data "azurerm_client_config" "current" {}

###############################################################################
# Resource Group
###############################################################################

resource "azurerm_resource_group" "hipac" {
  name     = "hipac-rg"
  location = var.location

  tags = local.common_tags
}

###############################################################################
# Key Vault（Slack Webhook URL・デバイス認証キーの保管）
###############################################################################

resource "azurerm_key_vault" "hipac" {
  name                        = "hipac-kv-${var.environment}"
  location                    = azurerm_resource_group.hipac.location
  resource_group_name         = azurerm_resource_group.hipac.name
  tenant_id                   = data.azurerm_client_config.current.tenant_id
  sku_name                    = "standard"
  soft_delete_retention_days  = 90
  purge_protection_enabled    = true

  # Terraform 実行 SP のみ管理操作を許可
  access_policy {
    tenant_id = data.azurerm_client_config.current.tenant_id
    object_id = data.azurerm_client_config.current.object_id

    secret_permissions = [
      "Get", "List", "Set", "Delete", "Purge", "Recover"
    ]
  }

  # Logic Apps マネージド ID からの読み取り許可（monitoring.tf で参照）
  access_policy {
    tenant_id = data.azurerm_client_config.current.tenant_id
    object_id = azurerm_logic_app_workflow.hipac_alert.identity[0].principal_id

    secret_permissions = ["Get"]
  }

  tags = local.common_tags
}

# Slack Incoming Webhook URL をシークレットとして登録
resource "azurerm_key_vault_secret" "slack_webhook_url" {
  name         = "hipac-slack-webhook-url"
  value        = var.slack_webhook_url
  key_vault_id = azurerm_key_vault.hipac.id

  tags = local.common_tags
}

###############################################################################
# IoT Hub（Standard S1 - デバイスツイン・D2C 双方向通信対応）
###############################################################################

resource "azurerm_iothub" "hipac" {
  name                = "hipac-iothub-${var.environment}"
  resource_group_name = azurerm_resource_group.hipac.name
  location            = azurerm_resource_group.hipac.location

  sku {
    name     = "S1"   # Basic → Standard S1 に変更（デバイスツイン必須のため）
    capacity = 1
  }

  # デバイス接続状態イベントを Event Grid へ転送
  event_hub_events_endpoint   = "events"
  event_hub_events_path       = "messages/events"
  event_hub_retention_in_days = 1
  event_hub_partition_count   = 4

  # ファイルアップロード用（将来拡張用、今は無効化）
  file_upload {
    connection_string  = ""
    container_name     = ""
    sas_ttl            = "PT1H"
    notifications      = false
    lock_duration      = "PT1M"
    default_ttl        = "PT1H"
    max_delivery_count = 10
  }

  tags = local.common_tags
}

# 物理ゲートウェイデバイスの登録（1F北口ゲートのサンプル）
resource "azurerm_iothub_device_update_account" "hipac" {
  name                = "hipac-dua-${var.environment}"
  resource_group_name = azurerm_resource_group.hipac.name
  location            = azurerm_resource_group.hipac.location

  tags = local.common_tags
}

# Consumer Group（Azure Functions からの専用読み取り用）
resource "azurerm_iothub_consumer_group" "functions" {
  name                   = "hipac-functions-cg"
  iothub_name            = azurerm_iothub.hipac.name
  eventhub_endpoint_name = "events"
  resource_group_name    = azurerm_resource_group.hipac.name
}

# Consumer Group（Logic Apps からの専用読み取り用）
resource "azurerm_iothub_consumer_group" "logicapps" {
  name                   = "hipac-logicapps-cg"
  iothub_name            = azurerm_iothub.hipac.name
  eventhub_endpoint_name = "events"
  resource_group_name    = azurerm_resource_group.hipac.name
}

###############################################################################
# Storage Account（Terraform State 兼 長期入退室ログ保存）
###############################################################################

resource "azurerm_storage_account" "hipac" {
  name                     = "hipacstore${var.environment}"
  resource_group_name      = azurerm_resource_group.hipac.name
  location                 = azurerm_resource_group.hipac.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
  min_tls_version          = "TLS1_2"

  blob_properties {
    delete_retention_policy {
      days = 30
    }
  }

  tags = local.common_tags
}

resource "azurerm_storage_container" "access_logs" {
  name                  = "hipac-access-logs"
  storage_account_name  = azurerm_storage_account.hipac.name
  container_access_type = "private"
}

###############################################################################
# Locals
###############################################################################

locals {
  common_tags = {
    Project     = "HIPAC"
    Environment = var.environment
    ManagedBy   = "Terraform"
  }
}
