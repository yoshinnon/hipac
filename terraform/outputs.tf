###############################################################################
# HIPAC - outputs.tf
###############################################################################

output "resource_group_name" {
  description = "HIPAC リソースグループ名"
  value       = azurerm_resource_group.hipac.name
}

output "iothub_hostname" {
  description = "IoT Hub ホスト名（ゲートウェイデバイスの接続先）"
  value       = azurerm_iothub.hipac.hostname
}

output "iothub_event_hub_compatible_endpoint" {
  description = "IoT Hub の EventHub 互換エンドポイント（Azure Functions の接続文字列用）"
  value       = azurerm_iothub.hipac.event_hub_events_endpoint
  sensitive   = true
}

output "key_vault_uri" {
  description = "Key Vault URI（アプリケーション設定での参照用）"
  value       = azurerm_key_vault.hipac.vault_uri
}

output "log_analytics_workspace_id" {
  description = "Log Analytics ワークスペース ID"
  value       = azurerm_log_analytics_workspace.hipac.id
}

output "logic_app_callback_url" {
  description = "Logic Apps HTTP トリガー URL（Azure Functions から呼び出す）"
  value       = azurerm_logic_app_trigger_http_request.alert_trigger.callback_url
  sensitive   = true
}

output "function_app_hostname" {
  description = "Azure Functions のホスト名"
  value       = azurerm_linux_function_app.hipac.default_hostname
}

output "storage_account_name" {
  description = "Storage Account 名（ログ保存・Terraform State 共用）"
  value       = azurerm_storage_account.hipac.name
}
