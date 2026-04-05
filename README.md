# HIPAC - 物理拠点入退室管理システム

Windows Hello for Business (WHfB) を核としたハイブリッド入退室管理システム。
「誰が入ったか（Entra ID）」「そのPCは安全か（Intune）」「物理的に正常か（IoT Hub）」の三位一体管理を実現します。

## アーキテクチャ

```
物理ゲートウェイ (IoT)
    │
    ▼
Azure IoT Hub (Standard S1)
    │
    ├──▶ Azure Functions (C#) ─────▶ Log Analytics (KQL照合)
    │         │                              │
    │         │ 不正解錠 / 故障検知           │ Event ID 4624 確認
    │         ▼                              │
    │    Logic Apps ◀─────────────────────────┘
    │         │
    │         ├──▶ Key Vault (Webhook URL取得)
    │         └──▶ Slack (警報通知)
    │
    └──▶ Azure Monitor アラート
              │
              └──▶ Logic Apps (Non-compliant検知)
```

## ディレクトリ構成

```
hipac/
├── terraform/
│   ├── main.tf          # プロバイダー・RG・Key Vault・IoT Hub・Storage
│   ├── network.tf       # VNet・Subnet・NSG・Private Endpoint
│   ├── intune.tf        # WHfB強制プロファイル・条件付きアクセス (azapi)
│   ├── monitoring.tf    # Log Analytics・アラート・Logic Apps・Functions
│   ├── variables.tf     # 変数定義
│   └── outputs.tf       # 出力値
├── functions/
│   └── HipacTrigger/
│       ├── HipacTrigger.cs    # 不正解錠検知・故障検知ロジック
│       ├── Program.cs         # DI設定
│       ├── host.json          # Functionsランタイム設定
│       └── HipacTrigger.csproj
├── .github/workflows/
│   └── deploy.yml       # Terraform plan/apply + Functions deploy
└── scripts/
    └── ad_setup.ps1     # オンプレミスAD初期設定
```

---

## 初回デプロイ手順

### 1. Azure サービスプリンシパルの作成（OIDC）

```bash
# リソースグループの作成（Terraform Backend 用）
az group create --name hipac-tfstate-rg --location japaneast

# Storage Account の作成（Terraform State 用）
az storage account create \
  --name hipactfstate \
  --resource-group hipac-tfstate-rg \
  --location japaneast \
  --sku Standard_LRS

az storage container create \
  --name tfstate \
  --account-name hipactfstate

# サービスプリンシパルの作成
az ad sp create-for-rbac \
  --name "hipac-github-oidc" \
  --role Contributor \
  --scopes /subscriptions/<SUBSCRIPTION_ID> \
  --sdk-auth

# Federated Credential の追加（OIDC用）
az ad app federated-credential create \
  --id <APP_ID> \
  --parameters '{
    "name": "hipac-github-oidc",
    "issuer": "https://token.actions.githubusercontent.com",
    "subject": "repo:<ORG>/<REPO>:ref:refs/heads/main",
    "audiences": ["api://AzureADTokenExchange"]
  }'
```

### 2. GitHub Secrets の登録

| シークレット名 | 値 |
|---|---|
| `AZURE_CLIENT_ID` | サービスプリンシパルのアプリケーション ID |
| `AZURE_TENANT_ID` | Entra ID テナント ID |
| `AZURE_SUBSCRIPTION_ID` | Azure サブスクリプション ID |
| `SLACK_WEBHOOK_URL` | Slack Incoming Webhook URL |

```bash
# GitHub CLI を使う場合
gh secret set AZURE_CLIENT_ID       --body "<value>"
gh secret set AZURE_TENANT_ID       --body "<value>"
gh secret set AZURE_SUBSCRIPTION_ID --body "<value>"
gh secret set SLACK_WEBHOOK_URL     --body "https://hooks.slack.com/services/..."
```

### 3. Slack App の設定（手動）

1. [api.slack.com/apps](https://api.slack.com/apps) でアプリを作成
2. **Incoming Webhooks** を有効化
3. `#hipac-alerts` チャンネルへの Webhook URL を取得
4. 上記 GitHub Secrets に登録

### 4. Terraform の初回実行

```bash
cd terraform

# Backend 初期化
terraform init \
  -backend-config="resource_group_name=hipac-tfstate-rg" \
  -backend-config="storage_account_name=hipactfstate" \
  -backend-config="container_name=tfstate" \
  -backend-config="key=hipac.terraform.tfstate"

# 確認
terraform plan \
  -var="slack_webhook_url=https://hooks.slack.com/services/..." \
  -var="intune_tenant_id=<TENANT_ID>" \
  -var="github_repo=<ORG>/<REPO>"

# 適用
terraform apply ...（上記と同じ変数）
```

### 5. オンプレミス AD の設定（手動）

```powershell
# ドメインコントローラーで管理者として実行
.\scripts\ad_setup.ps1 `
  -DomainFQDN "corp.example.com" `
  -OUBaseDN "DC=corp,DC=example,DC=com" `
  -EntraTenantId "<ENTRA_TENANT_ID>"

# WhatIf モード（変更なしの確認実行）
.\scripts\ad_setup.ps1 ... -WhatIf
```

### 6. Intune Certificate Connector のインストール（手動）

1. [https://aka.ms/intunecertconnector](https://aka.ms/intunecertconnector) からダウンロード
2. Windows Server 2019+ 上で管理者権限で実行
3. Intune 管理者アカウントでサービスを有効化

---

## 運用

### リソースの一括削除

すべてのリソースに `hipac-` プレフィックスが付いているため、以下で安全に特定できます：

```bash
# hipac- プレフィックスのリソースグループを確認
az group list --query "[?starts_with(name, 'hipac-')]" -o table

# Terraform による削除
terraform destroy \
  -var="slack_webhook_url=dummy" \
  -var="intune_tenant_id=<TENANT_ID>" \
  -var="github_repo=<ORG>/<REPO>"
```

### アラートの種別

| 種別コード | 意味 | 重要度 |
|---|---|---|
| `UNAUTHORIZED_ENTRY` | 不正解錠（強行突破の疑い） | Critical |
| `DEVICE_OFFLINE` | デバイス通信断・故障 | High |
| `NON_COMPLIANT_LOGIN` | 非準拠デバイスからのログイン試行 | Medium |

---

## セキュリティ注意事項

- Key Vault の Purge Protection が有効です。削除後 90 日間は復元可能です。
- Terraform State には Slack Webhook URL のハッシュが含まれるため、Storage Account へのアクセスを制限してください。
- `ad_setup.ps1` の実行ログは `hipac_ad_setup_YYYYMMDD.log` に保存されます。機密情報が含まれる場合は適切に保管してください。
