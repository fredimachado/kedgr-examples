namespace Todo.Tests;

[Collection(AppHostCollection.Name)]
public sealed class AppHostPublishTests
{
    [Fact]
    public async Task PublishedManifestDeclaresTheApiMigrations()
    {
        using var cts = new CancellationTokenSource(AppHostGateTests.Timeout);
        var outputDirectory = Directory.CreateTempSubdirectory("todo-dotnet-publish-").FullName;
        try
        {
            await AspireHost.PublishAsync(AppHostGateTests.AppHostPath, outputDirectory, cts.Token);
            var manifest = await File.ReadAllTextAsync(Path.Combine(outputDirectory, "kedgr.yml"), cts.Token);
            var apiManifest = System.Text.RegularExpressions.Regex.Match(
                manifest.Replace("\r\n", "\n"), @"(?m)^  api:\n(?:    .*\n|\n)*").Value;
            var overlay = await File.ReadAllTextAsync(
                Path.Combine(Path.GetDirectoryName(AppHostGateTests.AppHostPath)!, ".kedgr", "kedgr.dev.yml"),
                cts.Token);

            Assert.Multiple(
                () => Assert.Contains("""
                        migrations:
                          version: ["dotnet", "/app/Todo.Api.dll", "migrate", "version"]
                          apply: ["dotnet", "/app/Todo.Api.dll", "migrate"]
                          revert: ["dotnet", "/app/Todo.Api.dll", "migrate", "down-to", "{target}"]
                          timeout: "2m"
                    """, apiManifest),
                () => Assert.DoesNotContain("pre_deploy", overlay));
        }
        finally
        {
            Directory.Delete(outputDirectory, recursive: true);
        }
    }
}
