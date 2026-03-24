#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs Prometheus + Grafana on the monitoring host.
    Scrapes NetLimiter and Windows exporters from remote hosts.
    Run this on the Grafana host (10.0.0.197).
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Install-Stack.ps1
#>

$ErrorActionPreference = 'Stop'

# ── Configuration ──────────────────────────────────────────────────────────────
$BaseDir        = 'C:\NL-Monitor'
$PromVersion    = '3.10.0'
$GrafanaVersion = '12.4.0'
$NssmVersion    = '2.24'
$PromPort       = 9090
$GrafanaPort    = 3000

# Add all NetLimiter hosts here (will scrape their exporters)
$NlHosts = @(
    '10.0.0.45'
    # '10.0.0.XX'  # uncomment for additional hosts
)

$NlExporterPort  = 9119
$WinExporterPort = 9182

# ── Helpers ────────────────────────────────────────────────────────────────────
function Write-Step  { param([string]$m) Write-Host "`n=== $m ===" -ForegroundColor Cyan }
function Write-Ok    { param([string]$m) Write-Host "  [OK] $m" -ForegroundColor Green }
function Write-Skip  { param([string]$m) Write-Host "  [SKIP] $m" -ForegroundColor Yellow }
function Write-Fail  { param([string]$m) Write-Host "  [FAIL] $m" -ForegroundColor Red }

function Test-ServiceRunning {
    param([string]$Name)
    try { (Get-Service -Name $Name -ErrorAction Stop).Status -eq 'Running' } catch { $false }
}

function Wait-ServiceHealthy {
    param([string]$Url, [int]$TimeoutSec = 90)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        try {
            $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 5
            if ($r.StatusCode -eq 200) { return $true }
        } catch { Start-Sleep -Seconds 2 }
    }
    return $false
}

# ── 1. NSSM ────────────────────────────────────────────────────────────────────
Write-Step '1/5  NSSM service wrapper'
$nssmExe = "$BaseDir\nssm.exe"
New-Item -ItemType Directory -Path $BaseDir -Force | Out-Null

if (Test-Path $nssmExe) { Write-Skip 'NSSM already present' }
else {
    $nssmZip = "$env:TEMP\nssm.zip"
    Invoke-WebRequest -Uri "https://nssm.cc/release/nssm-$NssmVersion.zip" `
        -OutFile $nssmZip -UseBasicParsing
    Expand-Archive -Path $nssmZip -DestinationPath "$env:TEMP\nssm" -Force
    Copy-Item "$env:TEMP\nssm\nssm-$NssmVersion\win64\nssm.exe" $nssmExe -Force
    Remove-Item $nssmZip, "$env:TEMP\nssm" -Recurse -Force
    Write-Ok 'NSSM installed'
}

# ── 2. Prometheus ─────────────────────────────────────────────────────────────
Write-Step '2/5  Prometheus'
$promDir = "$BaseDir\prometheus"
$promExe = "$promDir\prometheus.exe"
$promSvc = 'Prometheus'

if (Test-Path $promExe) {
    Write-Skip 'Prometheus binary already present'
} else {
    $promZip = "$env:TEMP\prometheus.zip"
    Write-Host "  Downloading Prometheus $PromVersion..."
    Invoke-WebRequest `
        -Uri "https://github.com/prometheus/prometheus/releases/download/v$PromVersion/prometheus-$PromVersion.windows-amd64.zip" `
        -OutFile $promZip -UseBasicParsing
    Write-Host '  Extracting...'
    Expand-Archive -Path $promZip -DestinationPath $BaseDir -Force
    Rename-Item "$BaseDir\prometheus-$PromVersion.windows-amd64" 'prometheus' -ErrorAction SilentlyContinue
    Remove-Item $promZip -Force
    Write-Ok 'Prometheus downloaded'
}

# Build scrape targets dynamically from $NlHosts
$nlTargets = ($NlHosts | ForEach-Object { "`"$_`:$NlExporterPort`" }) -join ', '
$winTargets = ($NlHosts | ForEach-Object { "`"$_`:$WinExporterPort`" }) -join ', '

@"
global:
  scrape_interval: 15s
  evaluation_interval: 15s

scrape_configs:
  - job_name: "netlimiter"
    scrape_interval: 5s
    static_configs:
      - targets: [$nlTargets]
        labels:
          environment: "production"

  - job_name: "windows"
    scrape_interval: 15s
    static_configs:
      - targets: [$winTargets]
        labels:
          environment: "production"
"@ | Set-Content "$promDir\prometheus.yml" -Encoding UTF8

Write-Ok 'Prometheus config written'

if (-not (Test-ServiceRunning $promSvc)) {
    & $nssmExe install $promSvc $promExe `
        "--config.file=`"$promDir\prometheus.yml`" --storage.tsdb.path=`"$promDir\data`" --web.listen-address=`":$PromPort`"" `
        | Out-Null
    & $nssmExe set $promSvc AppDirectory $promDir | Out-Null
    & $nssmExe set $promSvc Start SERVICE_AUTO_START | Out-Null
    & $nssmExe set $promSvc DisplayName 'Prometheus' | Out-Null
    Start-Service $promSvc -ErrorAction SilentlyContinue
    Write-Ok "Service '$promSvc' started on :$PromPort"
} else {
    Write-Skip "Service '$promSvc' already running"
}

# ── 3. Grafana ────────────────────────────────────────────────────────────────
Write-Step '3/5  Grafana'
$grafanaSvc = 'GrafanaServer'

if (Test-ServiceRunning $grafanaSvc) {
    Write-Skip 'Grafana already running'
} else {
    $grafanaMsi = "$env:TEMP\grafana.msi"
    Write-Host "  Downloading Grafana $GrafanaVersion..."
    Invoke-WebRequest `
        -Uri "https://dl.grafana.com/oss/release/grafana-$GrafanaVersion.windows-amd64.msi" `
        -OutFile $grafanaMsi -UseBasicParsing
    Write-Host '  Installing silently...'
    Start-Process msiexec.exe -ArgumentList "/i `"$grafanaMsi`" /qn /norestart" -Wait
    Remove-Item $grafanaMsi -Force
    Write-Ok 'Grafana installed'
}

# ── 4. Wait for services ──────────────────────────────────────────────────────
Write-Step '4/5  Health checks'

Write-Host '  Waiting for Prometheus...'
$promReady = Wait-ServiceHealthy -Url "http://localhost:$PromPort/-/healthy" -TimeoutSec 60
if ($promReady) { Write-Ok 'Prometheus healthy' } else { Write-Fail 'Prometheus not responding' }

Write-Host '  Waiting for Grafana...'
$grafanaReady = Wait-ServiceHealthy -Url "http://localhost:$GrafanaPort/api/health" -TimeoutSec 90
if ($grafanaReady) { Write-Ok 'Grafana healthy' } else { Write-Fail 'Grafana not responding' }

# ── 5. Auto-configure Grafana ─────────────────────────────────────────────────
if ($grafanaReady) {
    Write-Step '5/5  Grafana auto-configuration'
    $headers = @{
        'Content-Type'  = 'application/json'
        'Authorization' = 'Basic ' + [Convert]::ToBase64String(
            [Text.Encoding]::ASCII.GetBytes('admin:admin'))
    }

    # Add Prometheus datasource
    $dsBody = @{
        name      = 'Prometheus'
        type      = 'prometheus'
        url       = "http://localhost:$PromPort"
        access    = 'proxy'
        isDefault = $true
    } | ConvertTo-Json

    try {
        Invoke-RestMethod -Uri "http://localhost:$GrafanaPort/api/datasources" `
            -Method Post -Headers $headers -Body $dsBody | Out-Null
        Write-Ok 'Prometheus datasource added'
    } catch {
        if ($_.Exception.Response.StatusCode.value__ -eq 409) {
            Write-Skip 'Datasource already exists'
        } else { Write-Fail "Datasource: $($_.Exception.Message)" }
    }

    # Import NetLimiter dashboard
    $dashBody = @'
{
  "dashboard": {
    "title": "NetLimiter Network Monitor",
    "uid": "netlimiter-dashboard",
    "tags": ["netlimiter", "network", "windows"],
    "timezone": "browser",
    "schemaVersion": 39,
    "editable": true,
    "templating": {
      "list": [
        {
          "name": "host",
          "type": "query",
          "datasource": {"type": "prometheus", "uid": "PBFA97CFB590B2093"},
          "query": "label_values(netlimiter_download_rate_bytes_per_sec, instance)",
          "refresh": 2,
          "includeAll": true,
          "multi": true,
          "current": {"text": "All", "value": "$__all"}
        }
      ]
    },
    "panels": [
      {
        "title": "Monitored Hosts",
        "type": "stat",
        "gridPos": {"h": 4, "w": 4, "x": 0, "y": 0},
        "targets": [{"expr": "count(count by (instance) (netlimiter_exporter_connected == 1))", "legendFormat": "Hosts"}],
        "fieldConfig": {"defaults": {"thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "green", "value": 1}]}}}
      },
      {
        "title": "All Exporters Connected",
        "type": "stat",
        "gridPos": {"h": 4, "w": 6, "x": 4, "y": 0},
        "targets": [{"expr": "min(netlimiter_exporter_connected{instance=~\"$host\"}) == 1", "legendFormat": "Status"}],
        "fieldConfig": {
          "defaults": {
            "mappings": [
              {"options": {"0": {"text": "DOWN", "color": "red"}}, "type": "value"},
              {"options": {"1": {"text": "ALL UP", "color": "green"}}, "type": "value"}
            ],
            "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": null}, {"color": "green", "value": 1}]}
          }
        }
      },
      {
        "title": "Total Download Rate",
        "type": "stat",
        "gridPos": {"h": 4, "w": 7, "x": 10, "y": 0},
        "targets": [{"expr": "sum(netlimiter_download_rate_bytes_per_sec{instance=~\"$host\"})", "legendFormat": "Download"}],
        "fieldConfig": {"defaults": {"unit": "Bps"}}
      },
      {
        "title": "Total Upload Rate",
        "type": "stat",
        "gridPos": {"h": 4, "w": 7, "x": 17, "y": 0},
        "targets": [{"expr": "sum(netlimiter_upload_rate_bytes_per_sec{instance=~\"$host\"})", "legendFormat": "Upload"}],
        "fieldConfig": {"defaults": {"unit": "Bps"}}
      },
      {
        "title": "Download Rate by App",
        "type": "timeseries",
        "gridPos": {"h": 10, "w": 12, "x": 0, "y": 4},
        "targets": [{"expr": "sum by (app, instance) (netlimiter_download_rate_bytes_per_sec{instance=~\"$host\"})", "legendFormat": "{{app}} @ {{instance}}"}],
        "fieldConfig": {"defaults": {"unit": "Bps"}}
      },
      {
        "title": "Upload Rate by App",
        "type": "timeseries",
        "gridPos": {"h": 10, "w": 12, "x": 12, "y": 4},
        "targets": [{"expr": "sum by (app, instance) (netlimiter_upload_rate_bytes_per_sec{instance=~\"$host\"})", "legendFormat": "{{app}} @ {{instance}}"}],
        "fieldConfig": {"defaults": {"unit": "Bps"}}
      },
      {
        "title": "Top 10 Downloaders (current)",
        "type": "table",
        "gridPos": {"h": 8, "w": 12, "x": 0, "y": 14},
        "targets": [{"expr": "topk(10, sum by (app, instance) (netlimiter_download_rate_bytes_per_sec{instance=~\"$host\"}))", "format": "table", "instant": true}],
        "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": true, "__name__": true}, "renameByName": {"app": "Application", "instance": "Host", "Value": "Download (B/s)"}}}],
        "fieldConfig": {"overrides": [{"matcher": {"id": "byName", "options": "Download (B/s)"}, "properties": [{"id": "unit", "value": "Bps"}]}]}
      },
      {
        "title": "Top 10 Uploaders (current)",
        "type": "table",
        "gridPos": {"h": 8, "w": 12, "x": 12, "y": 14},
        "targets": [{"expr": "topk(10, sum by (app, instance) (netlimiter_upload_rate_bytes_per_sec{instance=~\"$host\"}))", "format": "table", "instant": true}],
        "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": true, "__name__": true}, "renameByName": {"app": "Application", "instance": "Host", "Value": "Upload (B/s)"}}}],
        "fieldConfig": {"overrides": [{"matcher": {"id": "byName", "options": "Upload (B/s)"}, "properties": [{"id": "unit", "value": "Bps"}]}]}
      },
      {
        "title": "Cumulative Download by App",
        "type": "timeseries",
        "gridPos": {"h": 10, "w": 12, "x": 0, "y": 22},
        "targets": [{"expr": "sum by (app, instance) (netlimiter_bytes_received_total{instance=~\"$host\"})", "legendFormat": "{{app}} @ {{instance}}"}],
        "fieldConfig": {"defaults": {"unit": "bytes"}}
      },
      {
        "title": "Cumulative Upload by App",
        "type": "timeseries",
        "gridPos": {"h": 10, "w": 12, "x": 12, "y": 22},
        "targets": [{"expr": "sum by (app, instance) (netlimiter_bytes_sent_total{instance=~\"$host\"})", "legendFormat": "{{app}} @ {{instance}}"}],
        "fieldConfig": {"defaults": {"unit": "bytes"}}
      }
    ]
  },
  "overwrite": true
}
'@
    try {
        Invoke-RestMethod -Uri "http://localhost:$GrafanaPort/api/dashboards/db" `
            -Method Post -Headers $headers -Body $dashBody | Out-Null
        Write-Ok 'NetLimiter dashboard imported'
    } catch {
        Write-Fail "Dashboard: $($_.Exception.Message)"
    }
} else {
    Write-Step '5/5  Grafana auto-configuration'
    Write-Fail 'Skipped - Grafana not healthy'
}

# ── Summary ───────────────────────────────────────────────────────────────────
Write-Host ''
Write-Host '============================================' -ForegroundColor Green
Write-Host '  MONITORING STACK INSTALLED' -ForegroundColor Green
Write-Host '============================================' -ForegroundColor Green
Write-Host ''
Write-Host "  Grafana:    http://localhost:$GrafanaPort  (admin/admin)"
Write-Host "  Prometheus: http://localhost:$PromPort"
Write-Host ''
Write-Host '  Scraping targets:' -ForegroundColor Cyan
foreach ($h in $NlHosts) {
    Write-Host "    $h`:$NlExporterPort  (NetLimiter)"
    Write-Host "    $h`:$WinExporterPort  (Windows)"
}
Write-Host ''
Write-Host '  Dashboard: Dashboards -> NetLimiter Network Monitor' -ForegroundColor Yellow
Write-Host '  To add hosts later, edit prometheus.yml and restart Prometheus service.' -ForegroundColor Yellow
Write-Host '  Change Grafana admin password immediately!' -ForegroundColor Red
Write-Host ''
