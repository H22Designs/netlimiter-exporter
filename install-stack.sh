#!/usr/bin/env bash
set -euo pipefail

# ── Configuration ──────────────────────────────────────────────────────────────
PROM_VERSION="3.10.0"
NL_HOSTS=("10.0.0.45")       # add more IPs here later
NL_EXPORTER_PORT=9119
WIN_EXPORTER_PORT=9182
PROM_PORT=9090
GRAFANA_PORT=3000

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'
step()  { echo -e "\n${CYAN}=== $1 ===${NC}"; }
ok()    { echo -e "  ${GREEN}[OK]${NC} $1"; }
skip()  { echo -e "  ${YELLOW}[SKIP]${NC} $1"; }
fail()  { echo -e "  ${RED}[FAIL]${NC} $1"; }

# ── 1. Prometheus ─────────────────────────────────────────────────────────────
step "1/4  Prometheus ${PROM_VERSION}"

PROM_DIR="/opt/prometheus"
PROM_BIN="${PROM_DIR}/prometheus"

if [[ -x "$PROM_BIN" ]]; then
    skip "Prometheus already installed"
else
    echo "  Downloading..."
    cd /tmp
    wget -q "https://github.com/prometheus/prometheus/releases/download/v${PROM_VERSION}/prometheus-${PROM_VERSION}.linux-amd64.tar.gz"
    tar xzf "prometheus-${PROM_VERSION}.linux-amd64.tar.gz"
    mv "prometheus-${PROM_VERSION}.linux-amd64" "$PROM_DIR"
    rm -f "prometheus-${PROM_VERSION}.linux-amd64.tar.gz"
    ok "Prometheus downloaded"
fi

# Build scrape targets
NL_TARGETS=""
WIN_TARGETS=""
for h in "${NL_HOSTS[@]}"; do
    NL_TARGETS="${NL_TARGETS:+${NL_TARGETS}, }\"${h}:${NL_EXPORTER_PORT}\""
    WIN_TARGETS="${WIN_TARGETS:+${WIN_TARGETS}, }\"${h}:${WIN_EXPORTER_PORT}\""
done

cat > "${PROM_DIR}/prometheus.yml" <<EOF
global:
  scrape_interval: 15s
  evaluation_interval: 15s

scrape_configs:
  - job_name: "netlimiter"
    scrape_interval: 5s
    static_configs:
      - targets: [${NL_TARGETS}]
        labels:
          environment: "production"

  - job_name: "windows"
    scrape_interval: 15s
    static_configs:
      - targets: [${WIN_TARGETS}]
        labels:
          environment: "production"
EOF
ok "Prometheus config written"

# Prometheus systemd service
if systemctl is-active --quiet prometheus 2>/dev/null; then
    skip "Prometheus service already running"
else
    cat > /etc/systemd/system/prometheus.service <<EOF
[Unit]
Description=Prometheus Monitoring
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStart=${PROM_BIN} \\
  --config.file=${PROM_DIR}/prometheus.yml \\
  --storage.tsdb.path=${PROM_DIR}/data \\
  --web.listen-address=:${PROM_PORT}
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now prometheus
    ok "Prometheus service started on :${PROM_PORT}"
fi

# ── 2. Grafana ────────────────────────────────────────────────────────────────
step "2/4  Grafana"

if command -v grafana-server &>/dev/null; then
    skip "Grafana already installed"
else
    echo "  Adding Grafana APT repo..."
    apt-get install -y -qq apt-transport-https software-properties-common wget gnupg2 &>/dev/null
    wget -qO- https://apt.grafana.com/gpg.key | gpg --dearmor -o /usr/share/keyrings/grafana.gpg
    echo "deb [signed-by=/usr/share/keyrings/grafana.gpg] https://apt.grafana.com stable main" \
        > /etc/apt/sources.list.d/grafana.list
    apt-get update -qq
    apt-get install -y -qq grafana
    ok "Grafana installed"
fi

if systemctl is-active --quiet grafana-server 2>/dev/null; then
    skip "Grafana service already running"
else
    systemctl enable --now grafana-server
    ok "Grafana service started on :${GRAFANA_PORT}"
fi

# ── 3. Health checks ──────────────────────────────────────────────────────────
step "3/4  Health checks"

wait_for() {
    local url="$1" name="$2" tries=0
    while ! curl -sf "$url" &>/dev/null; do
        tries=$((tries+1))
        [[ $tries -ge 30 ]] && { fail "$name not responding"; return 1; }
        sleep 2
    done
    ok "$name healthy"
}

wait_for "http://localhost:${PROM_PORT}/-/healthy" "Prometheus"
wait_for "http://localhost:${GRAFANA_PORT}/api/health" "Grafana"

# ── 4. Auto-configure Grafana ─────────────────────────────────────────────────
step "4/4  Grafana auto-configuration"

HEADERS=(-H "Content-Type: application/json" -H "Authorization: Basic YWRtaW46YWRtaW4=")
GF="http://localhost:${GRAFANA_PORT}"

# Add Prometheus datasource
DS_RESULT=$(curl -sf -o /dev/null -w "%{http_code}" "${HEADERS[@]}" \
    -X POST "${GF}/api/datasources" \
    -d "{\"name\":\"Prometheus\",\"type\":\"prometheus\",\"url\":\"http://localhost:${PROM_PORT}\",\"access\":\"proxy\",\"isDefault\":true}" \
    2>/dev/null || true)

if [[ "$DS_RESULT" == "200" ]]; then
    ok "Prometheus datasource added"
elif [[ "$DS_RESULT" == "409" ]]; then
    skip "Datasource already exists"
else
    fail "Datasource creation (HTTP ${DS_RESULT})"
fi

# Import dashboard
DASHBOARD='{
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
          "datasource": {"type": "prometheus"},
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
        "title": "Top 10 Downloaders",
        "type": "table",
        "gridPos": {"h": 8, "w": 12, "x": 0, "y": 14},
        "targets": [{"expr": "topk(10, sum by (app, instance) (netlimiter_download_rate_bytes_per_sec{instance=~\"$host\"}))", "format": "table", "instant": true}],
        "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": true, "__name__": true}, "renameByName": {"app": "Application", "instance": "Host", "Value": "Download (B/s)"}}}],
        "fieldConfig": {"overrides": [{"matcher": {"id": "byName", "options": "Download (B/s)"}, "properties": [{"id": "unit", "value": "Bps"}]}]}
      },
      {
        "title": "Top 10 Uploaders",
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
}'

DASH_RESULT=$(curl -sf -o /dev/null -w "%{http_code}" "${HEADERS[@]}" \
    -X POST "${GF}/api/dashboards/db" \
    -d "$DASHBOARD" 2>/dev/null || true)

if [[ "$DASH_RESULT" == "200" ]]; then
    ok "NetLimiter dashboard imported"
else
    fail "Dashboard import (HTTP ${DASH_RESULT})"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo -e "${GREEN}============================================${NC}"
echo -e "${GREEN}  MONITORING STACK INSTALLED${NC}"
echo -e "${GREEN}============================================${NC}"
echo ""
echo "  Grafana:    http://$(hostname -I | awk '{print $1}'):${GRAFANA_PORT}  (admin/admin)"
echo "  Prometheus: http://$(hostname -I | awk '{print $1}'):${PROM_PORT}"
echo ""
echo -e "${CYAN}  Scraping targets:${NC}"
for h in "${NL_HOSTS[@]}"; do
    echo "    ${h}:${NL_EXPORTER_PORT}  (NetLimiter)"
    echo "    ${h}:${WIN_EXPORTER_PORT}  (Windows)"
done
echo ""
echo -e "${YELLOW}  Dashboard: Dashboards -> NetLimiter Network Monitor${NC}"
echo -e "${YELLOW}  To add hosts: edit /opt/prometheus/prometheus.yml, then: systemctl restart prometheus${NC}"
echo -e "${RED}  Change Grafana admin password immediately!${NC}"
echo ""
