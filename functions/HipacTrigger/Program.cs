using Microsoft.Azure.Functions.Worker;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Hosting;

var host = new HostBuilder()
    .ConfigureFunctionsWorkerDefaults()
    .ConfigureServices(services =>
    {
        services.AddApplicationInsightsTelemetryWorkerService();
        services.ConfigureFunctionsApplicationInsights();

        // IHttpClientFactory（Logic Apps コール用）
        // タイムアウトを明示的に設定してぶら下がり接続を防ぐ
        services.AddHttpClient("LogicApps", client =>
        {
            client.Timeout = TimeSpan.FromSeconds(30);
            client.DefaultRequestHeaders.Add("User-Agent", "HIPAC-Functions/1.0");
        });
    })
    .Build();

host.Run();
