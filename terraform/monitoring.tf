###############################################################################
# HIPAC - monitoring.tf
# Log Analytics / Azure Monitor / Logic Apps / Azure Functions
###############################################################################

###############################################################################
# Log Analytics Workspace
###############################################################################

resource "azurerm_log_analytics_workspace" "hipac" {
  name                = "hipac-law-${var.environment}"
  location            = azurerm_resource_group.hipac.location
  resource_group_name = azurerm_resource_group.hipac.name
  sku                 = "PerGB2018"
  retention_in_days   = var.log_analytics_retention_days

  tags = local.common_tags
}

# IoT Hub の診断ログを Log Analytics へ転送
resource "azurerm_monitor_diagnostic_setting" "iothub" {
  name                       = "hipac-diag-iothub"
  target_resource_id         = azurerm_iothub.hipac.id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.hipac.id

  enabled_log {
    category = "Connections"
  }
  enabled_log {
    category = "DeviceTelemetry"
  }
  enabled_log {
    category = "C2DCommands"
  }

  metric {
    category = "AllMetrics"
    enabled  = true
  }
}

###############################################################################
# Azure Monitor アラートルール
# A. デバイス故障（死活監視）：キープアライブ断絶 → Logic Apps をトリガー
###############################################################################

resource "azurerm_monitor_scheduled_query_rules_alert_v2" "device_offline" {
  name                = "hipac-alert-device-offline"
  location            = azurerm_resource_group.hipac.location
  resource_group_name = azurerm_resource_group.hipac.name

  evaluation_frequency = "PT5M"   # 5分ごとに評価
  window_duration      = "PT5M"   # 直近5分のデータを参照
  scopes               = [azurerm_log_analytics_workspace.hipac.id]
  severity             = 1        # Critical

  criteria {
    query = <<-KQL
      AzureActivity
      | where ResourceProvider == "MICROSOFT.DEVICES"
      | where OperationName == "Microsoft.Devices/IotHubs/deviceDisconnect/action"
      | where TimeGenerated > ago(5m)
      | summarize LastSeen = max(TimeGenerated) by DeviceId = tostring(Properties.deviceId)
    KQL

    time_aggregation_method = "Count"
    threshold               = 0
    operator                = "GreaterThan"

    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  action {
    action_groups = [azurerm_monitor_action_group.hipac_logic_apps.id]
    custom_properties = {
      alertType = "DEVICE_OFFLINE"
    }
  }

  description = "HIPAC：IoTゲートウェイデバイスのキープアライブが途絶えた場合に発火"
  tags        = local.common_tags
}

# C. 認証エラー・ポリシー不適合：Non-compliant デバイスのログイン試行
resource "azurerm_monitor_scheduled_query_rules_alert_v2" "non_compliant_login" {
  name                = "hipac-alert-noncompliant-login"
  location            = azurerm_resource_group.hipac.location
  resource_group_name = azurerm_resource_group.hipac.name

  evaluation_frequency = "PT5M"
  window_duration      = "PT10M"
  scopes               = [azurerm_log_analytics_workspace.hipac.id]
  severity             = 2

  criteria {
    query = <<-KQL
      SigninLogs
      | where TimeGenerated > ago(10m)
      | where DeviceDetail.isCompliant == false
      | where ResultType != "0"  // 0 = 成功、それ以外 = 拒否
      | project
          TimeGenerated,
          UserPrincipalName,
          DeviceName    = DeviceDetail.displayName,
          DenyReason    = ConditionalAccessStatus,
          IPAddress,
          CorrelationId
    KQL

    time_aggregation_method = "Count"
    threshold               = 0
    operator                = "GreaterThan"

    failing_periods {
      minimum_failing_periods_to_trigger_alert = 1
      number_of_evaluation_periods             = 1
    }
  }

  action {
    action_groups = [azurerm_monitor_action_group.hipac_logic_apps.id]
    custom_properties = {
      alertType = "NON_COMPLIANT_LOGIN"
    }
  }

  description = "HIPAC：Intune非準拠デバイスからのログイン試行を検知"
  tags        = local.common_tags
}

###############################################################################
# Action Group（Logic Apps をコールバック）
###############################################################################

resource "azurerm_monitor_action_group" "hipac_logic_apps" {
  name                = "hipac-ag-logicapps"
  resource_group_name = azurerm_resource_group.hipac.name
  short_name          = "hipac-ag"

  logic_app_receiver {
    name                    = "hipac-logic-app-receiver"
    resource_id             = azurerm_logic_app_workflow.hipac_alert.id
    callback_url            = azurerm_logic_app_trigger_http_request.alert_trigger.callback_url
    use_common_alert_schema = true
  }

  tags = local.common_tags
}

###############################################################################
# Logic Apps ワークフロー（Slack 通知の核）
# Azure Monitor → Logic Apps HTTP Trigger → Key Vault でWebhook取得 → Slack POST
###############################################################################

resource "azurerm_logic_app_workflow" "hipac_alert" {
  name                = "hipac-logicapp-alert"
  location            = azurerm_resource_group.hipac.location
  resource_group_name = azurerm_resource_group.hipac.name

  # マネージド ID（Key Vault アクセス用）
  identity {
    type = "SystemAssigned"
  }

  # ワークフロー定義（ARM JSON 形式）
  workflow_parameters = {
    "$connections" = jsonencode({ defaultValue = {}, type = "Object" })
  }

  parameters = {
    "$connections" = "{}"
  }

  tags = local.common_tags
}

# HTTP リクエストトリガー（Azure Monitor Action Group から受け取る）
resource "azurerm_logic_app_trigger_http_request" "alert_trigger" {
  name         = "hipac-alert-http-trigger"
  logic_app_id = azurerm_logic_app_workflow.hipac_alert.id

  # Azure Monitor Common Alert Schema に準拠
  schema = jsonencode({
    type = "object"
    properties = {
      schemaId = { type = "string" }
      data = {
        type = "object"
        properties = {
          essentials = {
            type = "object"
            properties = {
              alertId          = { type = "string" }
              alertRule        = { type = "string" }
              severity         = { type = "string" }
              signalType       = { type = "string" }
              monitorCondition = { type = "string" }
              firedDateTime    = { type = "string" }
              description      = { type = "string" }
              alertTargetIDs   = { type = "array", items = { type = "string" } }
            }
          }
          alertContext = {
            type = "object"
            properties = {
              properties = {
                type = "object"
                properties = {
                  alertType = { type = "string" }
                }
              }
            }
          }
        }
      }
    }
  })
}

# アクション1: Key Vault から Slack Webhook URL を取得
resource "azurerm_logic_app_action_http" "get_slack_webhook" {
  name         = "hipac-get-slack-webhook"
  logic_app_id = azurerm_logic_app_workflow.hipac_alert.id
  method       = "GET"

  uri = "${azurerm_key_vault.hipac.vault_uri}secrets/hipac-slack-webhook-url/?api-version=7.4"

  headers = {
    "Content-Type" = "application/json"
  }

  # マネージド ID 認証
  authentication {
    type     = "ManagedServiceIdentity"
    audience = "https://vault.azure.net"
  }

  run_after {}
}

# アクション2: Slack へ整形された通知を POST
resource "azurerm_logic_app_action_http" "post_slack" {
  name         = "hipac-post-slack"
  logic_app_id = azurerm_logic_app_workflow.hipac_alert.id
  method       = "POST"

  # Key Vault から取得した Webhook URL を参照
  uri = "@{body('hipac-get-slack-webhook')['value']}"

  headers = {
    "Content-Type" = "application/json"
  }

  body = jsonencode({
    text = "*[HIPAC 警報] 物理セキュリティ異常検知*"
    blocks = [
      {
        type = "header"
        text = {
          type  = "plain_text"
          text  = "🚨 HIPAC セキュリティアラート"
          emoji = true
        }
      },
      {
        type = "section"
        fields = [
          {
            type = "mrkdwn"
            text = "*種別:*\n@{triggerBody()?['data']?['alertContext']?['properties']?['alertType']}"
          },
          {
            type = "mrkdwn"
            text = "*重要度:*\n@{triggerBody()?['data']?['essentials']?['severity']}"
          },
          {
            type = "mrkdwn"
            text = "*発生時刻 (UTC):*\n@{triggerBody()?['data']?['essentials']?['firedDateTime']}"
          },
          {
            type = "mrkdwn"
            text = "*アラートルール:*\n@{triggerBody()?['data']?['essentials']?['alertRule']}"
          }
        ]
      },
      {
        type = "section"
        text = {
          type = "mrkdwn"
          text = "*詳細:*\n@{triggerBody()?['data']?['essentials']?['description']}"
        }
      },
      {
        type = "actions"
        elements = [
          {
            type = "button"
            text = {
              type  = "plain_text"
              text  = "Azure Portal でログを確認"
              emoji = true
            }
            # Azure Portal Deep Link（アラートID を使った直リンク）
            url   = "https://portal.azure.com/#blade/Microsoft_Azure_Monitoring/AlertDetailsTemplateBlade/alertId/@{encodeUriComponent(triggerBody()?['data']?['essentials']?['alertId'])}"
            style = "danger"
          }
        ]
      }
    ]
  })

  run_after {
    action_name = "hipac-get-slack-webhook"
    result      = ["Succeeded"]
  }
}

###############################################################################
# Azure Functions（不正解錠検知・故障診断ロジック）
###############################################################################

resource "azurerm_service_plan" "hipac" {
  name                = "hipac-asp"
  resource_group_name = azurerm_resource_group.hipac.name
  location            = azurerm_resource_group.hipac.location
  os_type             = "Linux"
  sku_name            = "Y1"   # Consumption Plan（サーバーレス）

  tags = local.common_tags
}

resource "azurerm_linux_function_app" "hipac" {
  name                       = "hipac-func-${var.environment}"
  resource_group_name        = azurerm_resource_group.hipac.name
  location                   = azurerm_resource_group.hipac.location
  service_plan_id            = azurerm_service_plan.hipac.id
  storage_account_name       = azurerm_storage_account.hipac.name
  storage_account_access_key = azurerm_storage_account.hipac.primary_access_key

  # マネージド ID（Log Analytics クエリ用）
  identity {
    type = "SystemAssigned"
  }

  # VNet Integration（network.tf のサブネットに接続）
  virtual_network_subnet_id = azurerm_subnet.functions.id

  site_config {
    application_stack {
      dotnet_version              = "8.0"
      use_dotnet_isolated_runtime = true
    }
    always_on = false  # Consumption Plan では false 必須
  }

  app_settings = {
    # IoT Hub 接続（専用 Consumer Group 使用）
    "IoTHubConnection"              = azurerm_iothub.hipac.primary_connection_string
    "IoTHubConsumerGroup"           = azurerm_iothub_consumer_group.functions.name

    # Log Analytics クエリ
    "LogAnalyticsWorkspaceId"       = azurerm_log_analytics_workspace.hipac.workspace_id

    # Logic Apps コールバック URL（Key Vault 参照）
    "LogicAppsCallbackUrl"          = "@Microsoft.KeyVault(VaultName=${azurerm_key_vault.hipac.name};SecretName=hipac-logicapps-callback-url)"

    # 不正解錠判定の閾値（秒）
    "IntrusionDetectionWindowSec"   = "5"

    # Functions ランタイム設定
    "FUNCTIONS_WORKER_RUNTIME"      = "dotnet-isolated"
    "WEBSITE_RUN_FROM_PACKAGE"      = "1"

    # Application Insights（監視用）
    "APPLICATIONINSIGHTS_CONNECTION_STRING" = azurerm_application_insights.hipac.connection_string
  }

  tags = local.common_tags
}

# Application Insights（Functions のトレーシング・パフォーマンス監視）
resource "azurerm_application_insights" "hipac" {
  name                = "hipac-appinsights-${var.environment}"
  location            = azurerm_resource_group.hipac.location
  resource_group_name = azurerm_resource_group.hipac.name
  workspace_id        = azurerm_log_analytics_workspace.hipac.id
  application_type    = "web"

  tags = local.common_tags
}

# Functions マネージド ID に Log Analytics Reader ロールを付与
resource "azurerm_role_assignment" "func_law_reader" {
  scope                = azurerm_log_analytics_workspace.hipac.id
  role_definition_name = "Log Analytics Reader"
  principal_id         = azurerm_linux_function_app.hipac.identity[0].principal_id
}
