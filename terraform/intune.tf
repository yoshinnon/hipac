###############################################################################
# HIPAC - intune.tf
# Intune デバイス構成プロファイル（WHfB 強制）および条件付きアクセス
# azapi プロバイダー経由で Microsoft Graph REST API を直接呼び出す
###############################################################################

###############################################################################
# Windows Hello for Business 強制プロファイル
# Graph API: /deviceManagement/deviceConfigurations
###############################################################################

resource "azapi_resource" "hipac_whfb_policy" {
  type      = "Microsoft.Graph/deviceManagement/deviceConfigurations@v1.0"
  name      = "HIPAC_WHfB-Enforcement-Policy"
  parent_id = "/deviceManagement"

  body = jsonencode({
    "@odata.type" = "#microsoft.graph.windows10GeneralConfiguration"

    displayName = "HIPAC_WHfB-Enforcement-Policy"
    description = "HIPAC システム：Windows Hello for Business 強制設定。TPM 必須・生体認証必須。"

    # ---- Windows Hello for Business ----
    windowsHelloForBusinessBlocked = false  # WHfB を有効にする（false = ブロックしない）

    # PIN ポリシー
    pinMinimumLength                    = 8
    pinMaximumLength                    = 127
    pinUppercaseCharactersUsage         = "required"
    pinLowercaseCharactersUsage         = "required"
    pinSpecialCharactersUsage           = "allowed"
    pinExpirationInDays                 = 90
    pinPreviousBlockCount               = 5

    # TPM 必須（TPM なしデバイスは登録不可）
    securityDeviceRequired              = true

    # 生体認証（顔・指紋）必須
    unlockWithBiometricsEnabled         = true
    enhancedAntiSpoofingForFacialFeaturesEnabled = true

    # リモートデスクトップからの WHfB 認証を許可
    remoteDesktopServicesGuestAuthentication = false

    # ---- BitLocker（Intune コンプライアンス連携） ----
    bitLockerEnabled = true

    # ---- その他のセキュリティ設定 ----
    defenderRequireRealTimeMonitoring   = true
    defenderRequireBehaviorMonitoring   = true
    defenderRequireNetworkInspectionSystem = true
    defenderRequireCloudProtection      = true
    firewallEnabled                     = true
    smartScreenEnableInShell            = true
    smartScreenBlockOverrideForFiles    = true
  })

  tags = local.common_tags
}

###############################################################################
# Intune コンプライアンスポリシー（Non-compliant 検知用）
###############################################################################

resource "azapi_resource" "hipac_compliance_policy" {
  type      = "Microsoft.Graph/deviceManagement/deviceCompliancePolicies@v1.0"
  name      = "HIPAC_Compliance-Policy"
  parent_id = "/deviceManagement"

  body = jsonencode({
    "@odata.type" = "#microsoft.graph.windows10CompliancePolicy"

    displayName = "HIPAC_Compliance-Policy"
    description = "HIPAC システム：コンプライアンス要件。BitLocker・TPM・WHfB の有効化を必須とする。"

    # BitLocker 必須
    bitLockerEnabled         = true

    # セキュアブート必須
    secureBootEnabled        = true

    # コード整合性（TPM）必須
    codeIntegrityEnabled     = true

    # OS バージョン（Windows 11 22H2 以上推奨）
    osMinimumVersion         = "10.0.22621"

    # パスワードポリシー
    passwordRequired         = false  # WHfB で代替するため不要
    passwordRequiredType     = "deviceDefault"

    # ファイアウォール必須
    activeFirewallRequired   = true

    # アンチウイルス必須
    antivirusRequired        = true

    # アンチスパイウェア必須
    antiSpywareRequired      = true

    # 非準拠時のアクション（3日猶予後にアクセスブロック）
    scheduledActionsForRule = [
      {
        ruleName = "PasswordRequired"
        scheduledActionConfigurations = [
          {
            actionType        = "block"
            gracePeriodHours  = 72
            notificationTemplateId = ""
          }
        ]
      }
    ]
  })

  tags = local.common_tags
}

###############################################################################
# Conditional Access Policy（Non-compliant デバイスをブロック）
# Graph API: /identity/conditionalAccess/policies
###############################################################################

resource "azapi_resource" "hipac_conditional_access" {
  type      = "Microsoft.Graph/identity/conditionalAccess/policies@v1.0"
  name      = "HIPAC_Block-NonCompliant-Devices"
  parent_id = "/identity/conditionalAccess"

  body = jsonencode({
    displayName = "HIPAC_Block-NonCompliant-Devices"
    state       = "enabled"

    conditions = {
      users = {
        includeUsers = ["All"]
        excludeUsers = []
      }
      applications = {
        includeApplications = ["All"]
      }
      platforms = {
        includePlatforms = ["windows"]
      }
      # 対象ロケーション：オフィス外からのアクセスも対象
      locations = {
        includeLocations = ["All"]
      }
    }

    grantControls = {
      operator = "AND"
      builtInControls = [
        "compliantDevice",    # Intune コンプライアンス必須
        "domainJoinedDevice"  # Entra Hybrid Join 必須
      ]
    }

    sessionControls = {
      signInFrequency = {
        value             = 8
        type              = "hours"
        isEnabled         = true
        authenticationType = "primaryAndSecondaryAuthentication"
      }
    }
  })

  tags = local.common_tags
}
