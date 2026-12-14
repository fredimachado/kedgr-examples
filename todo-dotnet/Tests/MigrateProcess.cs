using System.Diagnostics;

namespace Todo.Tests;

internal static class MigrateProcess
{
    private static readonly string ApiDll = Path.Combine(AppContext.BaseDirectory, "Todo.Api.dll");
    private static readonly TimeSpan WatchdogTimeout = TimeSpan.FromMinutes(2);

    internal static Task<MigrateResult> RunAsync(
        string tododbConnectionString,
        CancellationToken cancellationToken = default) =>
        RunAsync(tododbConnectionString, [], cancellationToken);

    internal static async Task<MigrateResult> RunAsync(
        string tododbConnectionString,
        string[] subcommand,
        CancellationToken cancellationToken = default)
    {
        if (!File.Exists(ApiDll))
        {
            throw new InvalidOperationException(
                $"Prebuilt migrator binary not found at '{ApiDll}'. Build Todo.Tests before running migrate.");
        }

        // Run the already-built DLL so concurrent migrators never contend on CSC writing Todo.Api.dll.
        var start = new ProcessStartInfo
        {
            FileName = "dotnet",
            ArgumentList = { ApiDll, "migrate" },
            WorkingDirectory = AppContext.BaseDirectory,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        foreach (var arg in subcommand)
        {
            start.ArgumentList.Add(arg);
        }

        start.Environment["ConnectionStrings__tododb"] = tododbConnectionString;
        // Keep ASP.NET from binding an HTTP port in migrate mode if startup races.
        start.Environment["ASPNETCORE_URLS"] = "";

        using var process = new Process { StartInfo = start };
        if (!process.Start())
        {
            throw new InvalidOperationException("Failed to start migrate process.");
        }

        var stdoutTask = process.StandardOutput.ReadToEndAsync(CancellationToken.None);
        var stderrTask = process.StandardError.ReadToEndAsync(CancellationToken.None);

        using var watchdog = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        watchdog.CancelAfter(WatchdogTimeout);

        try
        {
            await process.WaitForExitAsync(watchdog.Token);
        }
        catch (OperationCanceledException)
        {
            try
            {
                process.Kill(entireProcessTree: true);
            }
            catch (InvalidOperationException)
            {
                // Process exited before Kill ran.
            }

            await process.WaitForExitAsync(CancellationToken.None);

            if (!cancellationToken.IsCancellationRequested)
            {
                var command = subcommand.Length == 0
                    ? "migrate"
                    : $"migrate {string.Join(' ', subcommand)}";
                throw new TimeoutException(
                    $"Process 'dotnet Todo.Api.dll {command}' did not exit within {WatchdogTimeout}.");
            }

            throw;
        }

        await Task.WhenAll(stdoutTask, stderrTask);
        return new MigrateResult(process.ExitCode, stdoutTask.Result, stderrTask.Result);
    }
}

internal sealed record MigrateResult(int ExitCode, string StdOut, string StdErr);
