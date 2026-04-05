using System;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;
using Azure.Identity;
using Azure.Monitor.Query;
using Azure.Monitor.Query.Models;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Extensions.Logging;

namespace Hipac.Functions;

/// <summary>
/// HIPAC 異常検知 Azure Functions
///
/// 責務:
///   1. 不正解錠検知 - マグネットセンサー Open イベント受信時に WHfB ログを照合
///   2. デバイス故障検知 - DeviceConnected / DeviceDisconnected イベントの整形通知
/// </summary>
public class HipacTrigger
{
    private readonly ILogger<HipacTrigger> _logger;
    private readonly IHttpClientFactory _httpClientFactory;

    // 環境変数から取得（Terraform の app_settings で注入）
    private static readonly string LogAnalyticsWorkspaceId =
        Environment.GetEnvironmentVariable("LogAnalyticsWorkspaceId")
        ?? throw new InvalidOperationException("LogAnalyticsWorkspaceId is not configured.");

    private static readonly string LogicAppsCallbackUrl =
        Environment.GetEnvironmentVariable("LogicAppsCallbackUrl")
        ?? throw new InvalidOperationException("LogicAppsCallbackUrl is not configured.");

    private static readonly int IntrusionWindowSec =
        int.TryParse(Environment.GetEnvironmentVariable("IntrusionDetectionWindowSec"), out var w) ? w : 5;

    public HipacTrigger(ILogger<HipacTrigger> logger, IHttpClientFactory httpClientFactory)
    {
        _logger = logger;
        _httpClientFactory = httpClientFactory;
    }

    // =========================================================================
    // メイン IoT Hub トリガー
    // IoT Hub の events エンドポイントから全イベントを受信する
    // =========================================================================
    [Function("HipacIoTHubTrigger")]
    public async Task RunAsync(
        [EventHubTrigger(
            eventHubName: "messages/events",
            Connection = "IoTHubConnection",
            ConsumerGroup = "%IoTHubConsumerGroup%")]
        string[] eventPayloads,
        FunctionContext context)
    {
        foreach (var payload in eventPayloads)
        {
            try
            {
                var iotEvent = JsonSerializer.Deserialize<IoTDeviceEvent>(payload, JsonOptions);
                if (iotEvent is null)
                {
                    _logger.LogWarning("HIPAC: IoT イベントのデシリアライズに失敗しました。Payload: {Payload}", payload);
                    continue;
                }

                _logger.LogInformation(
                    "HIPAC: イベント受信 DeviceId={DeviceId} EventType={EventType} Time={Time}",
                    iotEvent.DeviceId, iotEvent.EventType, iotEvent.Timestamp);

                await DispatchEventAsync(iotEvent);
            }
            catch (JsonException ex)
            {
                _logger.LogError(ex, "HIPAC: JSON パースエラー。Payload={Payload}", payload);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "HIPAC: イベント処理中に予期しないエラーが発生しました。");
                throw; // Functions のリトライポリシーを適用するために再スロー
            }
        }
    }

    // =========================================================================
    // イベント種別ディスパッチ
    // =========================================================================
    private async Task DispatchEventAsync(IoTDeviceEvent iotEvent)
    {
        switch (iotEvent.EventType)
        {
            case "DoorOpen":
                await HandleDoorOpenEventAsync(iotEvent);
                break;

            case "DeviceDisconnected":
                await HandleDeviceDisconnectedAsync(iotEvent);
                break;

            case "DeviceConnected":
                _logger.LogInformation(
                    "HIPAC: デバイス接続回復 DeviceId={DeviceId}", iotEvent.DeviceId);
                break;

            default:
                _logger.LogDebug("HIPAC: 未処理のイベント種別 EventType={EventType}", iotEvent.EventType);
                break;
        }
    }

    // =========================================================================
    // A. 不正解錠検知
    //    ドアが開いた際、直近 N 秒以内に WHfB ログイン成功（Event ID 4624）が
    //    Log Analytics に存在するかを確認する
    // =========================================================================
    private async Task HandleDoorOpenEventAsync(IoTDeviceEvent iotEvent)
    {
        _logger.LogInformation(
            "HIPAC: ドア開放検知 DeviceId={DeviceId} Location={Location}",
            iotEvent.DeviceId, iotEvent.Location);

        var hasValidLogin = await CheckWhfbLoginWithinWindowAsync(
            iotEvent.DeviceId,
            iotEvent.Timestamp,
            IntrusionWindowSec);

        if (!hasValidLogin)
        {
            _logger.LogWarning(
                "HIPAC: ⚠️ 不正解錠を検知！ DeviceId={DeviceId} Location={Location} Time={Time}",
                iotEvent.DeviceId, iotEvent.Location, iotEvent.Timestamp);

            await TriggerLogicAppsAlertAsync(new HipacAlertPayload
            {
                AlertType    = "UNAUTHORIZED_ENTRY",
                Severity     = "Critical",
                Location     = iotEvent.Location ?? "不明",
                DetectedAt   = iotEvent.Timestamp,
                DeviceId     = iotEvent.DeviceId,
                Description  = $"システムによる解錠命令を確認できません。" +
                               $"物理的な衝撃またはこじ開けの可能性があります。" +
                               $"（検知ウィンドウ: {IntrusionWindowSec}秒）",
                PortalDeepLink = BuildAlertDeepLink(iotEvent.DeviceId, iotEvent.Timestamp)
            });
        }
        else
        {
            _logger.LogInformation(
                "HIPAC: 正常解錠を確認 DeviceId={DeviceId}", iotEvent.DeviceId);
        }
    }

    // =========================================================================
    // KQL クエリ: 直近 N 秒以内の WHfB ログイン成功（Event ID 4624）を確認
    //
    // KQL の説明:
    //   SecurityEvent テーブルから EventID=4624（対話型ログオン）かつ
    //   LogonType=6（WHfB はリモート対話型として記録）または
    //   AuthenticationPackageName="Kerberos" を持つレコードを
    //   指定デバイスID / 指定時刻ウィンドウで絞り込む
    // =========================================================================
    private async Task<bool> CheckWhfbLoginWithinWindowAsync(
        string deviceId,
        DateTimeOffset eventTime,
        int windowSeconds)
    {
        var windowStart = eventTime.AddSeconds(-windowSeconds);

        // Log Analytics KQL クエリ
        var kqlQuery = $"""
            SecurityEvent
            | where TimeGenerated between (datetime({windowStart:O}) .. datetime({eventTime:O}))
            | where EventID == 4624
            | where LogonType in (2, 6, 11)
            | where AuthenticationPackageName in ("Kerberos", "Negotiate")
            | where Computer startswith "{SanitizeDevicePrefix(deviceId)}"
            | where isnotempty(SubjectUserName)
            | where SubjectUserName !endswith "$"
            | project TimeGenerated, Computer, SubjectUserName, LogonType, AuthenticationPackageName
            | take 1
            """;

        _logger.LogDebug("HIPAC: KQL クエリ実行\n{Query}", kqlQuery);

        try
        {
            // マネージド ID 認証（Terraform で role_assignment 済み）
            var credential = new DefaultAzureCredential();
            var logsClient = new LogsQueryClient(credential);

            var response = await logsClient.QueryWorkspaceAsync(
                LogAnalyticsWorkspaceId,
                kqlQuery,
                QueryTimeRange.All); // クエリ内で時間範囲を指定済み

            var table = response.Value.Table;
            var hasResult = table.Rows.Count > 0;

            _logger.LogInformation(
                "HIPAC: Log Analytics クエリ結果 DeviceId={DeviceId} HasLogin={HasLogin} RowCount={Count}",
                deviceId, hasResult, table.Rows.Count);

            return hasResult;
        }
        catch (Exception ex)
        {
            // Log Analytics への接続失敗はフェイルセーフとして「不正」扱い
            _logger.LogError(ex,
                "HIPAC: Log Analytics クエリ失敗。フェイルセーフとして不正解錠と判定します。DeviceId={DeviceId}",
                deviceId);
            return false;
        }
    }

    // =========================================================================
    // B. デバイス故障検知
    //    DeviceDisconnected イベントを受信し、詳細なエラーメッセージを整形して通知
    // =========================================================================
    private async Task HandleDeviceDisconnectedAsync(IoTDeviceEvent iotEvent)
    {
        _logger.LogWarning(
            "HIPAC: デバイス接続断 DeviceId={DeviceId} Location={Location} Time={Time}",
            iotEvent.DeviceId, iotEvent.Location, iotEvent.Timestamp);

        var disconnectReason = DiagnoseDisconnectReason(iotEvent);

        await TriggerLogicAppsAlertAsync(new HipacAlertPayload
        {
            AlertType    = "DEVICE_OFFLINE",
            Severity     = "High",
            Location     = iotEvent.Location ?? "不明",
            DetectedAt   = iotEvent.Timestamp,
            DeviceId     = iotEvent.DeviceId,
            Description  = $"デバイス「{iotEvent.DeviceId}」との通信が途絶えました。\n" +
                           $"診断結果: {disconnectReason}\n" +
                           $"最終オンライン時刻: {iotEvent.Timestamp:yyyy-MM-dd HH:mm:ss} UTC",
            PortalDeepLink = BuildIoTHubDeepLink(iotEvent.DeviceId)
        });
    }

    /// <summary>
    /// 切断理由を IoT Hub のエラーコードから診断する
    /// </summary>
    private string DiagnoseDisconnectReason(IoTDeviceEvent iotEvent)
    {
        return iotEvent.ErrorCode switch
        {
            "404001" => "デバイスが見つかりません（未登録または削除済み）",
            "401000" => "認証エラー（証明書の有効期限切れまたは無効）",
            "429001" => "スロットリング（接続頻度が上限を超過）",
            "500001" => "内部サーバーエラー（IoT Hub 側の問題）",
            "504001" => "接続タイムアウト（ネットワーク障害の疑い）",
            null     => "タイムアウト（キープアライブ無応答）",
            _        => $"不明なエラー（コード: {iotEvent.ErrorCode}）"
        };
    }

    // =========================================================================
    // Logic Apps 経由で Slack に通知（HTTP POST）
    // =========================================================================
    private async Task TriggerLogicAppsAlertAsync(HipacAlertPayload alert)
    {
        var jsonPayload = JsonSerializer.Serialize(alert, JsonOptions);
        var content = new StringContent(jsonPayload, Encoding.UTF8, "application/json");

        var client = _httpClientFactory.CreateClient("LogicApps");

        try
        {
            var response = await client.PostAsync(LogicAppsCallbackUrl, content);
            response.EnsureSuccessStatusCode();

            _logger.LogInformation(
                "HIPAC: Logic Apps 通知成功 AlertType={AlertType} StatusCode={Status}",
                alert.AlertType, response.StatusCode);
        }
        catch (HttpRequestException ex)
        {
            _logger.LogError(ex,
                "HIPAC: Logic Apps 通知失敗 AlertType={AlertType} Url={Url}",
                alert.AlertType, LogicAppsCallbackUrl);
            // 通知失敗は例外として上位に伝播させ、Functions のリトライを発動
            throw;
        }
    }

    // =========================================================================
    // Azure Portal Deep Link ビルダー
    // =========================================================================

    /// <summary>
    /// Log Analytics でのログ検索画面への Deep Link を生成
    /// </summary>
    private static string BuildAlertDeepLink(string deviceId, DateTimeOffset eventTime)
    {
        var query = Uri.EscapeDataString(
            $"SecurityEvent | where Computer contains \"{deviceId}\" | where TimeGenerated > ago(1h)");
        var workspaceId = Uri.EscapeDataString(LogAnalyticsWorkspaceId);
        return $"https://portal.azure.com/#blade/Microsoft_Azure_Monitoring_Logs/LogsBlade/" +
               $"resourceId/%2Fsubscriptions%2F{workspaceId}/query/{query}";
    }

    /// <summary>
    /// IoT Hub デバイス詳細画面への Deep Link を生成
    /// </summary>
    private static string BuildIoTHubDeepLink(string deviceId)
    {
        var encodedDeviceId = Uri.EscapeDataString(deviceId);
        return $"https://portal.azure.com/#blade/Microsoft_Azure_IotHub/IotHubMenuBlade/" +
               $"devices/deviceId/{encodedDeviceId}";
    }

    /// <summary>
    /// KQL インジェクション対策：デバイスIDの先頭プレフィックスのみを使用
    /// </summary>
    private static string SanitizeDevicePrefix(string deviceId)
    {
        // 英数字・ハイフン・アンダースコアのみを許可
        var sanitized = System.Text.RegularExpressions.Regex
            .Replace(deviceId, @"[^a-zA-Z0-9\-_]", "");
        // 先頭8文字のプレフィックスで前方一致検索
        return sanitized.Length > 8 ? sanitized[..8] : sanitized;
    }

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = false
    };
}

// =============================================================================
// DTOs（データ転送オブジェクト）
// =============================================================================

/// <summary>
/// IoT Hub から受信するデバイスイベントの共通モデル
/// </summary>
public record IoTDeviceEvent
{
    public string DeviceId    { get; init; } = string.Empty;

    /// <summary>
    /// DoorOpen / DeviceConnected / DeviceDisconnected
    /// </summary>
    public string EventType   { get; init; } = string.Empty;

    public DateTimeOffset Timestamp { get; init; } = DateTimeOffset.UtcNow;

    /// <summary>
    /// 設置場所（例：1F北口、埼玉支店第2開発室）
    /// </summary>
    public string? Location   { get; init; }

    /// <summary>
    /// IoT Hub 切断エラーコード（DeviceDisconnected 時のみ）
    /// </summary>
    public string? ErrorCode  { get; init; }

    /// <summary>
    /// センサー固有のメタデータ（拡張用）
    /// </summary>
    public Dictionary<string, string>? Metadata { get; init; }
}

/// <summary>
/// Logic Apps（→ Slack）への通知ペイロード
/// </summary>
public record HipacAlertPayload
{
    /// <summary>
    /// UNAUTHORIZED_ENTRY / DEVICE_OFFLINE / NON_COMPLIANT_LOGIN
    /// </summary>
    public string AlertType     { get; init; } = string.Empty;
    public string Severity      { get; init; } = string.Empty;
    public string Location      { get; init; } = string.Empty;
    public DateTimeOffset DetectedAt { get; init; }
    public string DeviceId      { get; init; } = string.Empty;
    public string Description   { get; init; } = string.Empty;

    /// <summary>
    /// Azure Portal への Deep Link（トラブルシューティング用）
    /// </summary>
    public string PortalDeepLink { get; init; } = string.Empty;
}
