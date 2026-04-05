<#
.SYNOPSIS
    HIPAC オンプレミス Active Directory 初期セットアップスクリプト

.DESCRIPTION
    以下の設定を自動化します：
    - HIPAC 専用 OU の作成
    - セキュリティグループの作成
    - Entra ID Hybrid Join 用の SCP 設定
    - WHfB 登録用 Group Policy Object の適用
    - Intune Certificate Connector の前提確認

.PARAMETER DomainFQDN
    AD ドメインの FQDN（例：corp.example.com）

.PARAMETER OUBaseDN
    OU を作成するベース DN（例：DC=corp,DC=example,DC=com）

.PARAMETER EntraTenantId
    Microsoft Entra ID テナント ID

.EXAMPLE
    .\ad_setup.ps1 -DomainFQDN "corp.example.com" `
                   -OUBaseDN "DC=corp,DC=example,DC=com" `
                   -EntraTenantId "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"

.NOTES
    実行前提：
    - Domain Admins または相当の権限で実行すること
    - RSAT (ActiveDirectory モジュール) がインストール済みであること
    - Windows Server 2019 以上推奨
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9\-\.]+\.[a-zA-Z]{2,}$')]
    [string]$DomainFQDN,

    [Parameter(Mandatory)]
    [string]$OUBaseDN,

    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')]
    [string]$EntraTenantId,

    [Parameter()]
    [switch]$WhatIf
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region ログ関数

function Write-HipacLog {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Info', 'Success', 'Warning', 'Error')][string]$Level = 'Info'
    )
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $prefix = switch ($Level) {
        'Info'    { '[INFO   ]' }
        'Success' { '[SUCCESS]' }
        'Warning' { '[WARN   ]' }
        'Error'   { '[ERROR  ]' }
    }
    $color = switch ($Level) {
        'Info'    { 'Cyan'    }
        'Success' { 'Green'   }
        'Warning' { 'Yellow'  }
        'Error'   { 'Red'     }
    }
    Write-Host "$timestamp $prefix $Message" -ForegroundColor $color
    Add-Content -Path "$PSScriptRoot\hipac_ad_setup_$(Get-Date -Format 'yyyyMMdd').log" `
                -Value "$timestamp $prefix $Message"
}

#endregion

#region 前提チェック

function Test-Prerequisites {
    Write-HipacLog "前提条件チェックを開始します..." -Level Info

    # モジュール確認
    if (-not (Get-Module -ListAvailable -Name ActiveDirectory)) {
        throw "ActiveDirectory モジュールが見つかりません。RSAT をインストールしてください。`n" +
              "Install-WindowsFeature RSAT-AD-PowerShell"
    }
    Import-Module ActiveDirectory -Verbose:$false

    # 権限確認
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal   = New-Object System.Security.Principal.WindowsPrincipal($currentUser)
    if (-not $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "このスクリプトは管理者権限で実行してください。"
    }

    # DC 接続確認
    try {
        $null = Get-ADDomain -Identity $DomainFQDN
        Write-HipacLog "AD ドメイン「$DomainFQDN」への接続を確認しました。" -Level Success
    }
    catch {
        throw "AD ドメイン「$DomainFQDN」に接続できません: $_"
    }
}

#endregion

#region OU 作成

function New-HipacOUStructure {
    Write-HipacLog "HIPAC OU 構造を作成します..." -Level Info

    $ouDefinitions = @(
        @{ Name = 'HIPAC';          Path = $OUBaseDN;                          Description = 'HIPAC システム管理用ルート OU' },
        @{ Name = 'HIPAC_Devices';  Path = "OU=HIPAC,$OUBaseDN";               Description = 'HIPAC 管理デバイス' },
        @{ Name = 'HIPAC_Users';    Path = "OU=HIPAC,$OUBaseDN";               Description = 'HIPAC 入退室許可ユーザー' },
        @{ Name = 'HIPAC_Servers';  Path = "OU=HIPAC,$OUBaseDN";               Description = 'HIPAC オンプレミスサーバー' }
    )

    foreach ($ou in $ouDefinitions) {
        $targetPath = "OU=$($ou.Name),$($ou.Path)"
        if (Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$targetPath'" -ErrorAction SilentlyContinue) {
            Write-HipacLog "OU「$($ou.Name)」は既に存在します。スキップします。" -Level Warning
        }
        else {
            if ($PSCmdlet.ShouldProcess($targetPath, "OU を作成")) {
                New-ADOrganizationalUnit `
                    -Name        $ou.Name `
                    -Path        $ou.Path `
                    -Description $ou.Description `
                    -ProtectedFromAccidentalDeletion $true
                Write-HipacLog "OU「$($ou.Name)」を作成しました。" -Level Success
            }
        }
    }
}

#endregion

#region セキュリティグループ作成

function New-HipacSecurityGroups {
    Write-HipacLog "HIPAC セキュリティグループを作成します..." -Level Info

    $groupDefinitions = @(
        @{
            Name        = 'HIPAC_AllowEntry'
            Description = '入退室許可グループ - HIPAC 管理ドアへのアクセスを許可するユーザー'
            Scope       = 'Global'
        },
        @{
            Name        = 'HIPAC_AdminUsers'
            Description = 'HIPAC 管理者グループ - システム設定変更権限を持つユーザー'
            Scope       = 'Global'
        },
        @{
            Name        = 'HIPAC_ManagedDevices'
            Description = 'HIPAC 管理デバイスグループ - Intune 登録済みデバイスのコンピューターオブジェクト'
            Scope       = 'Global'
        },
        @{
            Name        = 'HIPAC_WHfBEnabled'
            Description = 'WHfB 有効化グループ - Windows Hello for Business ポリシー適用対象'
            Scope       = 'Global'
        }
    )

    $groupOU = "OU=HIPAC_Users,OU=HIPAC,$OUBaseDN"

    foreach ($group in $groupDefinitions) {
        if (Get-ADGroup -Filter "Name -eq '$($group.Name)'" -ErrorAction SilentlyContinue) {
            Write-HipacLog "グループ「$($group.Name)」は既に存在します。スキップします。" -Level Warning
        }
        else {
            if ($PSCmdlet.ShouldProcess($group.Name, "セキュリティグループを作成")) {
                New-ADGroup `
                    -Name          $group.Name `
                    -GroupScope    $group.Scope `
                    -GroupCategory Security `
                    -Path          $groupOU `
                    -Description   $group.Description
                Write-HipacLog "グループ「$($group.Name)」を作成しました。" -Level Success
            }
        }
    }
}

#endregion

#region Entra ID Hybrid Join SCP 設定

function Set-HybridJoinSCP {
    Write-HipacLog "Entra ID Hybrid Join 用 SCP (Service Connection Point) を設定します..." -Level Info

    $configPartitionDN = (Get-ADRootDSE).configurationNamingContext
    $scpDN = "CN=62a0ff2e-97b9-4513-943f-0d221bd30080,CN=Device Registration Configuration,CN=Services,$configPartitionDN"

    $scpExists = Get-ADObject -Filter "DistinguishedName -eq '$scpDN'" -ErrorAction SilentlyContinue

    if ($scpExists) {
        Write-HipacLog "SCP は既に設定されています。テナント ID を更新します。" -Level Warning
        if ($PSCmdlet.ShouldProcess($scpDN, "SCP テナント ID を更新")) {
            Set-ADObject -Identity $scpDN -Replace @{
                keywords = "azureADId:$EntraTenantId", "azureADName:$DomainFQDN"
            }
            Write-HipacLog "SCP テナント ID を更新しました。" -Level Success
        }
    }
    else {
        if ($PSCmdlet.ShouldProcess($scpDN, "SCP を新規作成")) {
            $scpProperties = @{
                DistinguishedName = $scpDN
                ObjectClass       = 'serviceConnectionPoint'
                keywords          = "azureADId:$EntraTenantId", "azureADName:$DomainFQDN"
            }
            New-ADObject `
                -Name        '62a0ff2e-97b9-4513-943f-0d221bd30080' `
                -Type        serviceConnectionPoint `
                -Path        "CN=Device Registration Configuration,CN=Services,$configPartitionDN" `
                -OtherAttributes @{ keywords = $scpProperties.keywords }
            Write-HipacLog "Hybrid Join SCP を作成しました。テナント ID: $EntraTenantId" -Level Success
        }
    }
}

#endregion

#region GPO 設定（WHfB 強制）

function Set-HipacGroupPolicy {
    Write-HipacLog "HIPAC WHfB 強制 GPO を設定します..." -Level Info

    $gpoName = 'HIPAC_WHfB-Enforcement'

    if (Get-GPO -Name $gpoName -ErrorAction SilentlyContinue) {
        Write-HipacLog "GPO「$gpoName」は既に存在します。設定を確認してください。" -Level Warning
    }
    else {
        if ($PSCmdlet.ShouldProcess($gpoName, "GPO を作成")) {
            $gpo = New-GPO -Name $gpoName -Comment 'HIPAC: Windows Hello for Business 強制ポリシー'

            # WHfB の有効化
            Set-GPRegistryValue -Guid $gpo.Id `
                -Key   'HKLM\SOFTWARE\Policies\Microsoft\PassportForWork' `
                -ValueName 'Enabled' `
                -Type  DWord `
                -Value 1

            # TPM 必須
            Set-GPRegistryValue -Guid $gpo.Id `
                -Key   'HKLM\SOFTWARE\Policies\Microsoft\PassportForWork' `
                -ValueName 'RequireSecurityDevice' `
                -Type  DWord `
                -Value 1

            # PIN の最小長（8文字）
            Set-GPRegistryValue -Guid $gpo.Id `
                -Key   'HKLM\SOFTWARE\Policies\Microsoft\PassportForWork\PINComplexity' `
                -ValueName 'MinimumPINLength' `
                -Type  DWord `
                -Value 8

            # 生体認証の許可
            Set-GPRegistryValue -Guid $gpo.Id `
                -Key   'HKLM\SOFTWARE\Policies\Microsoft\PassportForWork\Biometrics' `
                -ValueName 'EnableESSwithSupportedPeripherals' `
                -Type  DWord `
                -Value 1

            # HIPAC デバイス OU にリンク
            $deviceOU = "OU=HIPAC_Devices,OU=HIPAC,$OUBaseDN"
            New-GPLink -Guid $gpo.Id -Target $deviceOU -LinkEnabled Yes

            Write-HipacLog "GPO「$gpoName」を作成し、OU「HIPAC_Devices」にリンクしました。" -Level Success
        }
    }
}

#endregion

#region Intune Certificate Connector 前提確認

function Test-IntuneCertConnector {
    Write-HipacLog "Intune Certificate Connector の前提条件を確認します..." -Level Info

    $connectorPath = 'C:\Program Files\Microsoft Intune\NDESConnector\Microsoft.Intune.NDESConnector.exe'
    if (Test-Path $connectorPath) {
        Write-HipacLog "Intune Certificate Connector は既にインストール済みです。" -Level Success
    }
    else {
        Write-HipacLog @"
⚠️  Intune Certificate Connector が未インストールです。

【手動インストール手順】
1. https://aka.ms/intunecertconnector からインストーラーをダウンロード
2. Windows Server 2019+ 上で管理者権限で実行
3. インストール後、Intune 管理者アカウントでサービスを有効化
4. このサーバーがドメイン参加済みであることを確認

詳細: https://docs.microsoft.com/intune/certificates-scep-configure
"@ -Level Warning
    }
}

#endregion

#region メイン処理

function Invoke-HipacSetup {
    Write-HipacLog "========================================"    -Level Info
    Write-HipacLog "  HIPAC AD 初期セットアップ開始"            -Level Info
    Write-HipacLog "  ドメイン : $DomainFQDN"                   -Level Info
    Write-HipacLog "  テナント : $EntraTenantId"                 -Level Info
    Write-HipacLog "========================================"    -Level Info

    try {
        Test-Prerequisites
        New-HipacOUStructure
        New-HipacSecurityGroups
        Set-HybridJoinSCP
        Set-HipacGroupPolicy
        Test-IntuneCertConnector

        Write-HipacLog "========================================"    -Level Success
        Write-HipacLog "  HIPAC AD セットアップが完了しました。"     -Level Success
        Write-HipacLog "========================================"    -Level Success

        Write-HipacLog @"

【次のステップ（手動作業）】
1. HIPAC_AllowEntry グループに入退室許可ユーザーを追加
2. HIPAC_ManagedDevices グループに Intune 登録済みデバイスを追加
3. Intune Certificate Connector のインストール（未実施の場合）
4. Azure Portal で Entra ID > デバイス > ハイブリッド結合の状態を確認
5. gpupdate /force を各クライアントPCで実行（WHfB GPO 適用）
"@ -Level Info
    }
    catch {
        Write-HipacLog "セットアップ中にエラーが発生しました: $_" -Level Error
        throw
    }
}

Invoke-HipacSetup

#endregion
