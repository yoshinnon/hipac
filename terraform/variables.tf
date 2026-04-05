###############################################################################
# HIPAC - variables.tf
###############################################################################

variable "location" {
  description = "Azure リージョン（日本東部推奨）"
  type        = string
  default     = "japaneast"
}

variable "environment" {
  description = "デプロイ環境識別子（prod / staging / dev）"
  type        = string
  default     = "prod"

  validation {
    condition     = contains(["prod", "staging", "dev"], var.environment)
    error_message = "environment は prod / staging / dev のいずれかを指定してください。"
  }
}

variable "slack_webhook_url" {
  description = "Slack Incoming Webhook URL（Key Vault に格納される）"
  type        = string
  sensitive   = true
}

variable "slack_alert_channel" {
  description = "HIPAC 警報投稿先の Slack チャンネル名（例：#hipac-alerts）"
  type        = string
  default     = "#hipac-alerts"
}

variable "log_analytics_retention_days" {
  description = "Log Analytics ワークスペースのデータ保持日数"
  type        = number
  default     = 90
}

variable "iot_keepalive_threshold_minutes" {
  description = "デバイス死活監視：キープアライブ断絶を故障と判定する閾値（分）"
  type        = number
  default     = 5
}

variable "intune_tenant_id" {
  description = "Microsoft Intune / Entra ID テナント ID"
  type        = string
  sensitive   = true
}

variable "github_repo" {
  description = "GitHub リポジトリ名（OIDC 連携用）例：org/hipac"
  type        = string
}
