
**HIPAC物理拠点入退室管理システム**

システム設計書

|**文書番号**|HIPAC-SD-001|
| :- | :- |
|**バージョン**|1.0.0|
|**作成日**|2026年4月|
|**ステータス**|初版|


HIPAC システム設計書	HIPAC-SD-001 v1.0.0
# **目次**

# **1. システム概要**
HIPAC（Hybrid Identity Physical Access Control）は、Windows Hello for Business（WHfB）を認証の核とし、Microsoft Azure クラウドサービスとオンプレミス Active Directory を統合した物理拠点入退室管理システムである。

本システムは、入退室管理において以下の三位一体の管理を実現する。

- 誰が入ったか（Microsoft Entra ID による ID 管理）
- そのデバイスは安全か（Microsoft Intune によるコンプライアンス管理）
- 物理的に正常か（Azure IoT Hub によるリアルタイム監視）

これらの要素を組み合わせることで、OS とクラウド基盤が密結合した Azure ならではの、単なる物理鍵管理を超えた包括的なセキュリティ管理を実現する。

## **1.1 設計原則**

|**原則**|**内容**|
| -- | -- |
|**最小権限**|各コンポーネントは必要最小限のアクセス権限のみを保持する。マネージドIDを積極採用しシークレットを排除する。|
|**フェイルセーフ**|システム障害時は安全側へ倒す設計とする。Log Analytics への接続失敗時は不正侵入と判定し通知を優先する。|
|**多層防御**|Entra ID 認証・Intune コンプライアンス・物理センサーの3層で検知する。単一障害点を排除する。|
|**監査可能性**|すべての入退室イベントを Log Analytics に集約し、90日間保持する。長期ログは Storage Account に保存する。|
|**Infrastructure as Code**|Terraform による宣言的インフラ管理。全リソースに hipac- プレフィックスを付与し、一括管理・破壊を可能にする。|


# **2. システムアーキテクチャ**
## **2.1 全体構成**
本システムは、クラウド層・オンプレミス層・物理デバイス層の3層から構成される。

|**構成層**|**主要コンポーネント**|
| -- | -- |
|**クラウド層**|Microsoft Entra ID / Microsoft Intune / Azure IoT Hub (S1) / Azure Logic Apps / Azure Functions / Azure Monitor / Log Analytics / Azure Key Vault / Azure Storage Account|
|**オンプレミス層**|Active Directory Domain Services / Active Directory Certificate Services / Intune Certificate Connector / Windows Server (Hybrid Join)|
|**物理デバイス層**|IoT ゲートウェイデバイス / マグネットセンサー（ドア開閉検知）/ 解錠アクチュエーター / Windows PC（WHfB 対応、TPM 2.0 必須）|

## **2.2 データフロー**
正常な入退室フロー（認証成功時）は以下の順序で処理される。

|**順序**|**処理主体**|**内容**|
| -- | -- | -- |
|①|Windows PC（WHfB）|利用者が顔認証・指紋認証・PIN で Windows Hello for Business 認証を実行。TPM でローカル処理。|
|②|Entra ID（条件付きアクセス）|Entra ID が認証トークンを発行。Intune コンプライアンス状態・デバイス Hybrid Join を同時検証。|
|③|IoT ゲートウェイ|認証成功を受けて解錠信号を出力。ドア開放イベント（DoorOpen）を IoT Hub へ送信。|
|④|Azure Functions|IoT Hub イベントを受信。Log Analytics に対し KQL クエリを実行し、5秒以内の Event ID 4624（WHfB ログイン成功）の存在を確認。|
|⑤|Log Analytics|SecurityEvent テーブルから対象デバイスの認証ログを返却。一致する場合は正常入室として記録。|
|⑥|Storage Account|入退室ログを長期保存用 Blob コンテナ（hipac-access-logs）へ書き込み。|

## **2.3 Azure 使用サービス一覧**

|**サービス名**|**SKU / Tier**|**役割**|
| -- | -- | -- |
|Microsoft Entra ID|P1|ユーザー認証基盤・条件付きアクセス・WHfB ポリシー管理|
|Microsoft Intune|Plan 1|Windows PC のコンプライアンス管理・セキュリティポリシー配付|
|Azure IoT Hub|Standard S1|ゲートウェイデバイス管理・双方向通信・死活監視。デバイスツイン利用のため Standard Tier を採用。|
|Azure Monitor / Log Analytics|PerGB2018|イベントログ集約（ログイン成功/失敗・デバイス接続状態）。データ保持 90 日。|
|Azure Logic Apps|Consumption|IoT Hub / Azure Monitor アラートを受信し、Slack API（Webhook）へ通知を投稿するオーケストレーター。|
|Azure Functions|Consumption Y1|不正解錠検知ロジック（KQL 照合）・故障診断ロジックを実行するサーバーレス計算資源。|
|Azure Key Vault|Standard|Slack Webhook URL・デバイス認証キーの安全な保管。Purge Protection 有効、90日 Soft Delete。|
|Azure Storage Account|Standard LRS|Terraform State ファイル管理および長期的な入退室ログ保存。|
|Application Insights|（LAW 連携）|Azure Functions のトレーシング・パフォーマンス監視。Log Analytics ワークスペースに統合。|


# **3. 認証・認可設計**
## **3.1 Windows Hello for Business（WHfB）設計**
WHfB は TPM（Trusted Platform Module）チップを使用して、秘密鍵をデバイス上でのみ保護する生体認証・PIN 認証基盤である。パスワード認証を完全に排除し、フィッシング耐性を持つ認証を実現する。

|**設定項目**|**設定値・説明**|
| -- | -- |
|**TPM 必須**|TPM 2.0 チップ搭載デバイスのみ登録を許可（securityDeviceRequired: true）。TPM なしデバイスは登録不可。|
|**生体認証**|顔認証・指紋認証を有効化。Enhanced Anti-Spoofing を必須とし、なりすまし攻撃を防止。|
|**PIN ポリシー**|最小 8 文字・最大 127 文字。大文字・小文字を必須、特殊文字を許可。90 日で失効、過去 5 回分は再利用不可。|
|**プロファイル名**|HIPAC_WHfB-Enforcement-Policy（Intune プレフィックス規則に準拠）|
|**プロバイダー**|azapi プロバイダー経由で Microsoft Graph REST API を直接呼び出し。microsoftgraph/msgraph プロバイダーの代替として採用（安定性・公式サポートの観点）。|

## **3.2 条件付きアクセスポリシー**
Entra ID の条件付きアクセスにより、Intune 非準拠デバイスおよび Entra Hybrid Join 未完了デバイスからのアクセスを一律ブロックする。

|**ポリシー名**|**HIPAC_Block-NonCompliant-Devices**|
| -- | -- |
|対象ユーザー|全ユーザー（ゲスト含む）|
|対象アプリ|全アプリケーション|
|対象プラットフォーム|Windows のみ|
|許可条件（AND）|① Intune コンプライアンス準拠（compliantDevice）　② Entra Hybrid Join 完了（domainJoinedDevice）|
|セッション制御|サインイン頻度: 8 時間（プライマリ・セカンダリ認証の両方に適用）|

## **3.3 Intune コンプライアンスポリシー**
Intune により管理対象デバイスのセキュリティ要件を定義する。非準拠デバイスは条件付きアクセスによりアクセスをブロックされ、同時に Azure Monitor を通じて Slack へ通知される。

|**要件**|**設定値**|**非準拠時の動作**|
| -- | -- | -- |
|BitLocker|必須|72 時間猶予後にアクセスブロック|
|セキュアブート|必須|72 時間猶予後にアクセスブロック|
|コード整合性（TPM）|必須|72 時間猶予後にアクセスブロック|
|OS 最小バージョン|Windows 11 22H2 以上|即時ブロック|
|ファイアウォール|有効必須|72 時間猶予後にアクセスブロック|
|アンチウイルス|有効必須|72 時間猶予後にアクセスブロック|


# **4. 異常検知・通知設計**
HIPAC は以下の 3 種類の異常を検知し、Slack チャンネルへリアルタイムで通知する。

## **4.1 検知種別一覧**

|**種別コード**|**名称**|**検知条件**|**重要度**|
| -- | -- | -- | -- |
|**UNAUTHORIZED_ENTRY**|不正解錠（強行突破）|ドア開放から 5 秒以内に WHfB ログイン成功（Event ID 4624）が Log Analytics に存在しない場合|**Critical**|
|**DEVICE_OFFLINE**|デバイス通信断・故障|IoT Hub へのキープアライブが 5 分間途絶えた場合。または DeviceDisconnected イベントを受信した場合|**High**|
|**NON_COMPLIANT_LOGIN**|非準拠デバイスのログイン試行|Intune で Non-compliant とされたデバイスからのサインイン試行が SigninLogs に記録された場合|**Medium**|

## **4.2 不正解錠検知フロー（Azure Functions）**
Azure Functions（C# / .NET 8 Isolated Worker）が IoT Hub のイベントをトリガーに起動し、以下の処理を実行する。

- IoT Hub から DoorOpen イベントを受信（EventHubTrigger）
- 発生時刻から 5 秒前までの時間ウィンドウを算出
- Log Analytics に対し KQL クエリを実行（SecurityEvent テーブル、Event ID 4624）
- 対象デバイスの認証ログが存在しない場合、Logic Apps の HTTP トリガー URL を呼び出す
- Logic Apps 経由で Slack に構造化された警報メッセージを POST

|<p>**KQL クエリ設計**</p><p>SecurityEvent テーブルから LogonType 2（対話型）・6（リモート対話型）・11（キャッシュ認証）を対象に抽出。KQL インジェクション対策として、デバイス ID は英数字・ハイフン・アンダースコアのみ許可し、先頭 8 文字の前方一致検索に制限する。</p>|
| :- |

|<p>**フェイルセーフ設計**</p><p>Log Analytics への接続失敗（ネットワーク障害・タイムアウト等）が発生した場合、ログが「存在しない」と判定してフォールバックし、不正解錠として通知する。情報の欠如が安全上の脅威とならないよう設計する。</p>|
| :- |

## **4.3 Slack 通知フォーマット**
Logic Apps が Slack Block Kit 形式で構造化された通知を投稿する。通知には Azure Portal への Deep Link が含まれ、担当者がワンクリックでログ確認画面へ遷移できる。

|<p>**🚨 HIPAC セキュリティアラート**</p><p> </p><p>種別:     不正解錠（強行突破の疑い）</p><p>重要度:   Critical</p><p>場所:     埼玉支店 第2開発室 入口</p><p>時刻:     2026-04-05 14:30:22 UTC</p><p>デバイス: gate-1f-north-01</p><p> </p><p>詳細: システムによる解錠命令を確認できません。</p><p>`      `物理的な衝撃またはこじ開けの可能性があります。</p><p> </p><p>[ Azure Portal でログを確認 ]</p>|
| :- |


# **5. ネットワーク設計**
## **5.1 仮想ネットワーク構成**

|**リソース名**|**アドレス空間**|**用途**|
| -- | -- | -- |
|hipac-vnet|10.10.0.0/16|HIPAC 専用仮想ネットワーク|
|hipac-subnet-functions|10.10.1.0/24|Azure Functions VNet Integration 用サブネット（Microsoft.Web/serverFarms 委任）|
|hipac-subnet-pe|10.10.2.0/24|Private Endpoint 用サブネット（Key Vault・Storage Account）|

## **5.2 NSG ルール（Functions サブネット）**

|**優先度**|**名称**|**方向**|**内容**|
| -- | -- | -- | -- |
|100|AllowIoTHubInbound|Inbound|AzureIoTHub サービスタグから TCP 443/5671/5672 を許可（AMQP / HTTPS）|
|110|AllowLogicAppsOutbound|Outbound|AzureConnectors サービスタグへの TCP 443 を許可|
|120|AllowLogAnalyticsOutbound|Outbound|AzureMonitor サービスタグへの TCP 443 を許可|
|4096|DenyAllOutbound|Outbound|その他すべての送信通信を拒否（最小権限原則）|

## **5.3 Private Endpoint**
Key Vault および Storage Account はパブリックエンドポイントを無効化し、Private Endpoint 経由でのアクセスのみを許可する。Private DNS Zone を構成し、VNet 内からのみ名前解決が可能となる。

|**対象リソース**|**Private DNS Zone**|**サブリソース**|
| -- | -- | -- |
|Azure Key Vault|privatelink.vaultcore.azure.net|vault|
|Azure Storage Account|privatelink.blob.core.windows.net|blob|


# **6. インフラ管理（Terraform）**
## **6.1 ファイル構成**

|**ファイル**|**管理リソース**|
| -- | -- |
|**main.tf**|Provider 設定・Backend 設定（Azure Storage）・Resource Group・Key Vault・IoT Hub (S1)・Storage Account|
|**network.tf**|VNet・Subnet（Functions / Private Endpoint）・NSG・Private Endpoint（KV / Storage）・Private DNS Zone|
|**intune.tf**|WHfB 強制プロファイル・Intune コンプライアンスポリシー・条件付きアクセスポリシー（azapi プロバイダー）|
|**monitoring.tf**|Log Analytics Workspace・診断設定・Monitor アラートルール（KQL）・Action Group・Logic Apps・Azure Functions・Application Insights|
|**variables.tf**|全変数定義（location / environment / slack_webhook_url / intune_tenant_id / github_repo 等）|
|**outputs.tf**|IoT Hub ホスト名・Key Vault URI・Log Analytics ID・Logic Apps コールバック URL 等を出力|

## **6.2 Terraform State 管理**
Terraform State は Azure Storage Account（hipac-tfstate-rg / hipactfstate）で集中管理する。State ファイルには Slack Webhook URL のハッシュが含まれるため、Storage Account へのアクセスは厳密に制限すること。

|**設定項目**|**値**|
| -- | -- |
|リソースグループ|hipac-tfstate-rg|
|Storage Account|hipactfstate|
|Container|tfstate|
|State Key|hipac.terraform.tfstate|

## **6.3 命名規則**
すべての Azure リソースおよびオンプレミス AD オブジェクトに以下のプレフィックスを付与し、一括管理・破壊時の識別を容易にする。

|**プレフィックス**|**対象**|**例**|
| -- | -- | -- |
|**hipac-**|Azure リソース全般|hipac-iothub-prod / hipac-kv-prod / hipac-func-prod|
|**HIPAC_**|Intune プロファイル・AD グループ・GPO|HIPAC_WHfB-Enforcement-Policy / HIPAC_AllowEntry|


# **7. CI/CD パイプライン設計**
GitHub Actions を使用し、Terraform の Plan・Apply および Azure Functions のビルド・デプロイを自動化する。Azure への認証は OIDC（Federated Identity Credential）を使用し、シークレットの管理コストを削減する。

## **7.1 ワークフロー概要**

|**ジョブ名**|**トリガー**|**処理内容**|
| -- | -- | -- |
|terraform-plan|PR → main|terraform init → validate → fmt check → plan を実行し、結果を PR にコメント投稿。既存コメントは更新（スパム防止）。|
|terraform-apply|push → main|terraform apply を自動実行。GitHub Environments（production）による承認ゲートを経由。成功/失敗を Slack へ通知。|
|functions-deploy|push → main（apply 後）|dotnet build → publish → Azure Functions Action でデプロイ。terraform-apply ジョブの完了を待機。|

## **7.2 必要な GitHub Secrets**

|**シークレット名**|**内容**|
| -- | -- |
|**AZURE_CLIENT_ID**|OIDC 用サービスプリンシパルのアプリケーション ID|
|**AZURE_TENANT_ID**|Microsoft Entra ID テナント ID|
|**AZURE_SUBSCRIPTION_ID**|対象 Azure サブスクリプション ID|
|**SLACK_WEBHOOK_URL**|Slack Incoming Webhook URL（Terraform apply 時に Key Vault へ格納）|


# **8. オンプレミス AD 設計**
オンプレミス Active Directory は ad_setup.ps1 スクリプトにより初期設定を行う。Terraform 管理範囲外であり、手動実行が必要な唯一の重要手順である。

## **8.1 OU 構造**

|**OU 名**|**用途**|
| -- | -- |
|**HIPAC**|HIPAC システム管理用ルート OU。すべての HIPAC 関連オブジェクトを格納。|
|**HIPAC\HIPAC_Devices**|HIPAC 管理デバイスのコンピューターオブジェクト。WHfB 強制 GPO のリンク先。|
|**HIPAC\HIPAC_Users**|入退室許可ユーザーおよびセキュリティグループを格納。|
|**HIPAC\HIPAC_Servers**|オンプレミスサーバー（Intune Certificate Connector 等）のコンピューターオブジェクト。|

## **8.2 セキュリティグループ**

|**グループ名**|**説明**|
| -- | -- |
|**HIPAC_AllowEntry**|入退室許可グループ。HIPAC 管理ドアへのアクセスを許可するユーザーを所属させる。|
|**HIPAC_AdminUsers**|HIPAC 管理者グループ。システム設定変更権限を持つユーザーを所属させる。|
|**HIPAC_ManagedDevices**|Intune 登録済みデバイスのコンピューターオブジェクトを所属させる。|
|**HIPAC_WHfBEnabled**|WHfB 有効化グループ。Windows Hello for Business ポリシー適用対象のユーザー・デバイスを所属させる。|

## **8.3 Entra ID Hybrid Join 設定**
ad_setup.ps1 は AD フォレストの構成パーティションに Service Connection Point（SCP）を作成し、デバイスの自動 Hybrid Join を有効化する。SCP には Entra ID テナント ID とドメイン名が格納される。

**手動作業が必要な項目**<p>
① Slack App の Incoming Webhook 有効化<br>
② Intune Certificate Connector のインストール（Windows Server 上で管理者権限が必要）<br>
③ ad_setup.ps1 の実行（ドメインコントローラー上で Domain Admins 権限で実行）
</p>


# **9. セキュリティ設計**
## **9.1 シークレット管理**

|**シークレット**|**保管場所**|**アクセス方法**|
| -- | -- | -- |
|Slack Webhook URL|Azure Key Vault|Logic Apps マネージド ID（Key Vault Access Policy）|
|IoT デバイス認証キー|Azure Key Vault|IoT Hub 接続文字列は Functions App Settings で参照|
|Logic Apps コールバック URL|Azure Key Vault|Functions App Settings の Key Vault 参照構文で取得|
|Azure SP クレデンシャル|GitHub Secrets（OIDC）|OIDC トークン交換。クレデンシャルの永続化なし。|

## **9.2 マネージド ID の利用**
パスワード・シークレットの使用を最小化するため、以下のコンポーネントにシステム割り当てマネージド ID を付与する。

|**コンポーネント**|**付与ロール**|**アクセス先**|
| -- | -- | -- |
|Logic Apps|Key Vault Secret User（Get）|hipac-kv-prod（Webhook URL 取得）|
|Azure Functions|Log Analytics Reader|hipac-law-prod（KQL クエリ実行）|

## **9.3 Key Vault 設定**
- Soft Delete 保持期間: 90 日
- Purge Protection: 有効（保持期間内は完全削除不可）
- Private Endpoint 経由のみアクセス可（パブリックアクセス無効化推奨）
- アクセスポリシー: 最小権限原則に従い、必要な操作のみ許可


# **10. 初回デプロイ手順**
## **10.1 前提条件**
- Azure サブスクリプション（Contributor 以上の権限）
- Microsoft Entra ID P1 ライセンス（条件付きアクセス利用）
- Microsoft Intune ライセンス（Plan 1 以上）
- GitHub リポジトリ（Actions 有効化済み）
- Slack ワークスペース管理者権限
- Terraform CLI v1.7.0 以上

## **10.2 デプロイ手順**

|**順**|**作業**|**詳細**|
| -- | -- | -- |
|1|Terraform Backend 作成|az group create → az storage account create → az storage container create|
|2|OIDC サービスプリンシパル作成|az ad sp create-for-rbac → az ad app federated-credential create（GitHub OIDC 設定）|
|3|GitHub Secrets 登録|AZURE_CLIENT_ID / AZURE_TENANT_ID / AZURE_SUBSCRIPTION_ID / SLACK_WEBHOOK_URL を登録|
|4|Slack App 設定|api.slack.com にて Incoming Webhooks を有効化し、#hipac-alerts チャンネルへの URL を取得|
|5|main ブランチへ push|GitHub Actions が自動起動。terraform-plan → 承認 → terraform-apply → functions-deploy の順で実行。|
|6|AD セットアップ|DC 上で ad_setup.ps1 を Domain Admins 権限で実行。-WhatIf での事前確認を推奨。|
|7|Intune Certificate Connector|aka.ms/intunecertconnector からインストーラーを取得し、Windows Server 上で設定。|
|8|動作確認|テスト用デバイスで WHfB 認証 → ドア開放 → Log Analytics でイベント確認 → Slack 通知なし（正常）を確認。|

## **10.3 リソース一括削除**
すべてのリソースに hipac- プレフィックスが付与されているため、以下のコマンドで安全に対象を特定して削除できる。

```
# hipac- リソースグループを確認
az group list --query "[?starts_with(name, 'hipac-')]" -o table
 
# Terraform による削除
terraform destroy -var="slack_webhook_url=dummy" \
               -var="intune_tenant_id=<ID>" \
               -var="github_repo=<ORG>/<REPO>"
```


# **11. 改訂履歴**

|**バージョン**|**日付**|**変更種別**|**変更内容**|
| -- | -- | -- | -- |
|1.0.0|2026-04|新規作成|初版。システム概要・アーキテクチャ・認証設計・異常検知・インフラ管理・CI/CD・AD 設計・セキュリティ設計を策定。|

社外秘	HIPAC-SD-001
