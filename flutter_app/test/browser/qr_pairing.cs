#:project ../../../backend/RelationshipManager.Api.Tests/RelationshipManager.Api.Tests.csproj
#:property PublishAot=false
#:property GenerateTestingPlatformEntryPoint=false

// Run from flutter_app after building the release web app.
using System.Diagnostics;
using RelationshipManager.Api.Tests;

var root = Directory.CreateTempSubdirectory("con-pairing-");
var web = Path.Combine(root.FullName, "wwwroot");
try
{
    Directory.CreateSymbolicLink(web, Path.GetFullPath("build/web"));
    await using var factory = new TestWebApplicationFactory { ContentRootPath = root.FullName };
    factory.ConfigOverrides["Logging:LogLevel:Default"] = "Warning";
    using var client = await factory.StartAsync();
    using var browser = Process.Start(new ProcessStartInfo("node")
    {
        ArgumentList = { "test/browser/qr_pairing.cjs", client.BaseAddress!.AbsoluteUri }
    })!;
    await browser.WaitForExitAsync();
    return browser.ExitCode;
}
finally
{
    if (Directory.Exists(web)) Directory.Delete(web);
    root.Delete();
}
