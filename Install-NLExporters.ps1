#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs NetLimiter Prometheus Exporter + Windows Exporter on a NetLimiter host.
    Run this on the machine running NetLimiter (e.g. 10.0.0.45).
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Install-NLExporters.ps1
#>

$ErrorActionPreference = 'Stop'

# ── Configuration ──────────────────────────────────────────────────────────────
$BaseDir         = 'C:\NL-Monitor'
$WeVersion       = '0.31.5'
$ExporterPort    = 9119
$WePort          = 9182

# ── Helpers ────────────────────────────────────────────────────────────────────
function Write-Step  { param([string]$m) Write-Host "`n=== $m ===" -ForegroundColor Cyan }
function Write-Ok    { param([string]$m) Write-Host "  [OK] $m" -ForegroundColor Green }
function Write-Skip  { param([string]$m) Write-Host "  [SKIP] $m" -ForegroundColor Yellow }
function Write-Fail  { param([string]$m) Write-Host "  [FAIL] $m" -ForegroundColor Red }

function Test-ServiceRunning {
    param([string]$Name)
    try { (Get-Service -Name $Name -ErrorAction Stop).Status -eq 'Running' } catch { $false }
}

# ── 1. .NET 8 SDK ─────────────────────────────────────────────────────────────
Write-Step '1/3  .NET 8 SDK'

$dotnetExe = (Get-Command dotnet -ErrorAction SilentlyContinue).Source
if ($dotnetExe) {
    $ver = & dotnet --version 2>$null
    if ($ver -match '^8\.') { Write-Skip ".NET $ver already installed"; $dotnetExe = 'skip' }
}
if ($dotnetExe -ne 'skip') {
    $installer = "$env:TEMP\dotnet-sdk-8.0-win-x64.exe"
    Write-Host '  Downloading .NET 8 SDK...'
    Invoke-WebRequest `
        -Uri "https://builds.dotnet.microsoft.com/dotnet/Sdk/8.0.419/dotnet-sdk-8.0.419-win-x64.exe" `
        -OutFile $installer -UseBasicParsing
    Write-Host '  Installing silently...'
    Start-Process -FilePath $installer -ArgumentList '/install', '/quiet', '/norestart' -Wait
    Remove-Item $installer -Force
    $env:PATH = [System.Environment]::GetEnvironmentVariable('PATH','Machine') + ';' +
                [System.Environment]::GetEnvironmentVariable('PATH','User')
    Write-Ok 'Installed .NET 8 SDK'
}

# ── 2. Build & Register NetLimiter Exporter ────────────────────────────────────
Write-Step '2/3  NetLimiter Prometheus Exporter'
$srcDir = "$BaseDir\src"
$pubDir = "$BaseDir\exporter"
$svcName = 'NLExporter'

if (Test-Path "$pubDir\NetLimiterExporter.exe") {
    Write-Skip 'Exporter binary already built'
} else {
    New-Item -ItemType Directory -Path $srcDir, $pubDir -Force | Out-Null

    # Explicit nuget.config to guarantee source
    @'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
  </packageSources>
</configuration>
'@ | Set-Content "$srcDir\nuget.config" -Encoding UTF8

    @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <Nullable>enable</Nullable>
    <PublishSingleFile>true</PublishSingleFile>
    <SelfContained>false</SelfContained>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="NetLimiter" Version="4.1.2" />
    <PackageReference Include="prometheus-net" Version="8.2.1" />
    <PackageReference Include="prometheus-net.AspNetCore" Version="8.2.1" />
  </ItemGroup>
</Project>
"@ | Set-Content "$srcDir\NetLimiterExporter.csproj" -Encoding UTF8

    @'
using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using NetLimiter.Service;
using Prometheus;

namespace NetLimiterExporter;

class Program
{
    static int Main(string[] args)
    {
        int port = 9119;
        if (args.Length > 0 && int.TryParse(args[0], out int p)) port = p;

        var server = new MetricServer(port);
        server.Start();
        Console.WriteLine($"NetLimiter exporter on :{port}/metrics");

        var cts = new CancellationTokenSource();
        Console.CancelKeyPress += (_, e) => { e.Cancel = true; cts.Cancel(); };
        new Collector().Run(cts.Token);
        return 0;
    }
}

class Collector
{
    private static readonly Gauge DlRate = Metrics.CreateGauge(
        "netlimiter_download_rate_bytes_per_sec", "Download rate",
        new GaugeConfiguration { LabelNames = new[] { "app", "filter_name" } });
    private static readonly Gauge UlRate = Metrics.CreateGauge(
        "netlimiter_upload_rate_bytes_per_sec", "Upload rate",
        new GaugeConfiguration { LabelNames = new[] { "app", "filter_name" } });
    private static readonly Gauge BytesIn = Metrics.CreateGauge(
        "netlimiter_bytes_received_total", "Total received",
        new GaugeConfiguration { LabelNames = new[] { "app", "filter_name" } });
    private static readonly Gauge BytesOut = Metrics.CreateGauge(
        "netlimiter_bytes_sent_total", "Total sent",
        new GaugeConfiguration { LabelNames = new[] { "app", "filter_name" } });
    private static readonly Gauge Connected = Metrics.CreateGauge(
        "netlimiter_exporter_connected", "NL service connected");

    public void Run(CancellationToken token)
    {
        var prev = new Dictionary<string, (ulong In, ulong Out)>();
        while (!token.IsCancellationRequested)
        {
            try
            {
                using var client = new NLClient();
                client.Connect();
                Connected.Set(1);

                var loader = client.CreateNodeLoader();
                loader.Filters.SelectAll();
                loader.Load();

                var cur = new Dictionary<string, (ulong In, ulong Out)>();
                foreach (var node in loader.Filters.Nodes)
                {
                    var filter = client.Filters.FirstOrDefault(f => f.InternalId == node.FilterId);
                    if (filter == null) continue;

                    string app = ExtractApp(filter);
                    string fname = filter.Name ?? "unknown";
                    string key = $"{app}|{fname}";
                    ulong bIn = node.Transferred.In, bOut = node.Transferred.Out;
                    cur[key] = (bIn, bOut);

                    BytesIn.WithLabels(app, fname).Set((double)bIn);
                    BytesOut.WithLabels(app, fname).Set((double)bOut);

                    if (prev.TryGetValue(key, out var p))
                    {
                        double dI = (double)(bIn - p.In) / 5.0;
                        double dO = (double)(bOut - p.Out) / 5.0;
                        if (dI >= 0) DlRate.WithLabels(app, fname).Set(dI);
                        if (dO >= 0) UlRate.WithLabels(app, fname).Set(dO);
                    }
                }
                foreach (var k in prev.Keys.Except(cur.Keys))
                {
                    var parts = k.Split('|', 2);
                    if (parts.Length == 2) { DlRate.WithLabels(parts[0], parts[1]).Set(0); UlRate.WithLabels(parts[0], parts[1]).Set(0); }
                }
                prev = cur;
            }
            catch (Exception ex)
            {
                Connected.Set(0);
                Console.Error.WriteLine($"[ERR] {ex.Message}");
                prev.Clear();
            }
            Thread.Sleep(5000);
        }
    }

    static string ExtractApp(Filter f)
    {
        foreach (var fn in f.Functions)
            if (fn is FFPathEqual pe)
                foreach (var v in pe.Values)
                    if (!string.IsNullOrEmpty(v))
                        try { return System.IO.Path.GetFileNameWithoutExtension(v).ToLowerInvariant(); } catch { }
        return (f.Name ?? "unknown").ToLowerInvariant().Replace(" ", "_");
    }
}
'@ | Set-Content "$srcDir\Program.cs" -Encoding UTF8

    Write-Host '  Restoring packages...'
    & dotnet restore $srcDir 2>&1
    Write-Host '  Publishing...'
    & dotnet publish $srcDir -c Release -o $pubDir --nologo
    if (-not (Test-Path "$pubDir\NetLimiterExporter.exe")) { throw "Build failed" }
    Write-Ok 'Exporter built'
}

# Register as service using sc.exe (built into Windows)
if (-not (Test-ServiceRunning $svcName)) {
    $binPath = "`"$pubDir\NetLimiterExporter.exe`" $ExporterPort"
    sc.exe create $svcName binPath= $binPath start= auto DisplayName= 'NetLimiter Prometheus Exporter' | Out-Null
    sc.exe failure $svcName reset= 0 actions= restart/5000 | Out-Null
    Start-Service $svcName -ErrorAction SilentlyContinue
    Write-Ok "Service '$svcName' registered and started on port $ExporterPort"
} else {
    Write-Skip "Service '$svcName' already running"
}

# ── 3. Windows Exporter ───────────────────────────────────────────────────────
Write-Step '3/3  Windows Exporter'
$weSvc = 'windows_exporter'

if (Test-ServiceRunning $weSvc) {
    Write-Skip 'Windows Exporter already running'
} else {
    $weMsi = "$env:TEMP\windows_exporter.msi"
    Write-Host "  Downloading Windows Exporter $WeVersion..."
    Invoke-WebRequest `
        -Uri "https://github.com/prometheus-community/windows_exporter/releases/download/v$WeVersion/windows_exporter-$WeVersion-amd64.msi" `
        -OutFile $weMsi -UseBasicParsing
    Write-Host '  Installing silently...'
    Start-Process msiexec.exe -ArgumentList "/i `"$weMsi`" /qn /norestart LISTEN_PORT=$WePort" -Wait
    Remove-Item $weMsi -Force
    Write-Ok "Windows Exporter installed on port $WePort"
}

# ── Firewall ───────────────────────────────────────────────────────────────────
Write-Step 'Firewall rules'
foreach ($port in @($ExporterPort, $WePort)) {
    $ruleName = "NL-Monitor-$port"
    if (-not (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP `
            -LocalPort $port -Action Allow -Profile Any | Out-Null
        Write-Ok "Inbound rule for TCP $port"
    } else {
        Write-Skip "Firewall rule for $port exists"
    }
}

# ── Summary ───────────────────────────────────────────────────────────────────
$localIP = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.InterfaceAlias -notmatch 'loopback' -and $_.IPAddress -ne '127.0.0.1' } | Select-Object -First 1).IPAddress

Write-Host ''
Write-Host '============================================' -ForegroundColor Green
Write-Host '  EXPORTERS INSTALLED' -ForegroundColor Green
Write-Host '============================================' -ForegroundColor Green
Write-Host ''
Write-Host "  NetLimiter Exporter: http://${localIP}:$ExporterPort/metrics"
Write-Host "  Windows Exporter:    http://${localIP}:$WePort/metrics"
Write-Host ''
Write-Host '  Services:' -ForegroundColor Cyan
Write-Host "    - NLExporter        (NetLimiter exporter)"
Write-Host "    - windows_exporter  (Windows Exporter)"
Write-Host ''
Write-Host "  Next: Set up Prometheus + Grafana on 10.0.0.197 (Debian)" -ForegroundColor Yellow
Write-Host ''
