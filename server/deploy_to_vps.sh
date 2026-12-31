#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# 时差计 (WatchDrift) — 一键部署/升级并诊断 VPS 中转服务 (默认 ssh googlevps : 9356)
# ==============================================================================

VPS_HOST="${1:-googlevps}"
FLAG_ARG="${2:-}"
PORT="${PORT:-9356}"
DAILY_LIMIT="${DAILY_LIMIT_PER_DEVICE:-30}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SERVER_PY="$SCRIPT_DIR/watchdrift_server.py"
INFO_PLIST="$REPO_ROOT/WatchDrift/Info.plist"

echo "🔗 正在连接 ssh ${VPS_HOST} ..."
if ! ssh -o ConnectTimeout=10 "$VPS_HOST" "echo ok" >/dev/null; then
  echo "❌ 无法连接 ssh ${VPS_HOST}"
  exit 1
fi

echo "📋 先查看 VPS 上一轮服务最近的错误日志（定位刚才超时/503的具体原因）："
ssh "$VPS_HOST" '
  if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi
  $SUDO journalctl -u watchdrift-proxy -n 15 --no-pager 2>/dev/null || true
'
echo "----------------------------------------------------------------------"

HAS_EXISTING_KEY="$(ssh "$VPS_HOST" '
  if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi
  if $SUDO test -f /etc/watchdrift-proxy.env && $SUDO grep -q "^GEMINI_API_KEY=.\+" /etc/watchdrift-proxy.env; then
    echo "yes"
  else
    echo "no"
  fi
')"

NEW_GEMINI_KEY=""
if [[ "$HAS_EXISTING_KEY" != "yes" || "$FLAG_ARG" == "--update-key" ]]; then
  echo ""
  read -r -s -p "🔑 请粘贴你的 Gemini API Key（输入过程不显示字符，粘贴后按回车）: " NEW_GEMINI_KEY
  echo ""
  NEW_GEMINI_KEY="$(printf '%s' "$NEW_GEMINI_KEY" | tr -d '\r\n[:space:]')"
  if [[ -z "$NEW_GEMINI_KEY" ]]; then
    echo "❌ API Key 不能为空"
    exit 1
  fi
fi

echo "📤 正在上传 watchdrift_server.py (v1.5 原生 curl HTTP/2 + 7路并发优选版) ..."
ssh "$VPS_HOST" "cat > /tmp/watchdrift_server.py" < "$SERVER_PY"

if [[ -n "$NEW_GEMINI_KEY" ]]; then
  printf 'GEMINI_API_KEY=%s\nPORT=%s\nBIND_HOST=0.0.0.0\nDEFAULT_MODEL=gemini-helium\nDAILY_LIMIT_PER_DEVICE=%s\nGLOBAL_DAILY_LIMIT=1000\nDB_PATH=/var/lib/watchdrift-proxy/usage.db\n' \
    "$NEW_GEMINI_KEY" "$PORT" "$DAILY_LIMIT" \
    | ssh "$VPS_HOST" '
        if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi
        cat > /tmp/watchdrift-proxy.env
        $SUDO mv /tmp/watchdrift-proxy.env /etc/watchdrift-proxy.env
        $SUDO chmod 600 /etc/watchdrift-proxy.env
      '
fi

echo "⚙️ 正在重启 systemd 守护服务..."
VPS_PUBLIC_IP="$(ssh "$VPS_HOST" "PORT=${PORT} bash -s" <<'REMOTE_SH'
set -euo pipefail
if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

$SUDO mkdir -p /opt/watchdrift-proxy /var/lib/watchdrift-proxy
$SUDO mv /tmp/watchdrift_server.py /opt/watchdrift-proxy/watchdrift_server.py
$SUDO chmod 755 /opt/watchdrift-proxy/watchdrift_server.py

cat <<'EOF' > /tmp/watchdrift-proxy.service
[Unit]
Description=WatchDrift Gemini Vision Proxy Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=/etc/watchdrift-proxy.env
ExecStart=/usr/bin/env python3 /opt/watchdrift-proxy/watchdrift_server.py
Restart=always
RestartSec=3
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

$SUDO mv /tmp/watchdrift-proxy.service /etc/systemd/system/watchdrift-proxy.service
$SUDO systemctl daemon-reload
$SUDO systemctl enable watchdrift-proxy >/dev/null 2>&1 || true
$SUDO systemctl restart watchdrift-proxy

sleep 1
PUB_IP="$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null \
  || curl -4 -fsSL --max-time 5 https://ifconfig.me 2>/dev/null \
  || echo "")"
printf '%s' "$PUB_IP" | tr -d '\r\n[:space:]'
REMOTE_SH
)"

echo "🧪 正在 VPS 上并发实测 7 路模型与双网关（最多 13 秒返回全量明细）..."
VERIFY_JSON="$(ssh "$VPS_HOST" "curl -fsSL --max-time 25 http://127.0.0.1:${PORT}/verify-gemini" || echo '{"ok":false,"error":"自检请求失败"}')"
echo "👉 7 路并发实测矩阵:"
printf '%s\n' "$VERIFY_JSON" | python3 -m json.tool 2>/dev/null || echo "$VERIFY_JSON"

if [[ -n "$VPS_PUBLIC_IP" ]]; then
  PROXY_URL="http://${VPS_PUBLIC_IP}:${PORT}"
  if [[ -f "$INFO_PLIST" && -x "/usr/libexec/PlistBuddy" ]]; then
    git -C "$REPO_ROOT" update-index --no-skip-worktree "WatchDrift/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Set :WatchDriftDefaultProxyURL ${PROXY_URL}" "$INFO_PLIST" 2>/dev/null \
      || /usr/libexec/PlistBuddy -c "Add :WatchDriftDefaultProxyURL string ${PROXY_URL}" "$INFO_PLIST"
    git -C "$REPO_ROOT" update-index --skip-worktree "WatchDrift/Info.plist" >/dev/null 2>&1 || true
  fi
fi

echo "======================================================================"
echo "🎉 若上方【视觉管道实测结果】显示 \"ok\": true，说明 VPS 识图已 100% 跑通！"
echo "   再切回 Xcode 按 Cmd + R 更新手机 App，点「AI 重新识别表款」即可！"
echo "======================================================================"
