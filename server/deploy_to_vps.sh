#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# 时差计 (WatchDrift) — 一键部署 Gemini 视觉中转服务到 VPS (默认 ssh googlevps : 9356)
# 用法（在你的 Mac 终端运行）：
#   ./server/deploy_to_vps.sh googlevps
# 如需更换已保存在 VPS 上的 Gemini API Key：
#   ./server/deploy_to_vps.sh googlevps --update-key
# ==============================================================================

VPS_HOST="${1:-googlevps}"
FLAG_ARG="${2:-}"
PORT="${PORT:-9356}"
DAILY_LIMIT="${DAILY_LIMIT_PER_DEVICE:-30}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SERVER_PY="$SCRIPT_DIR/watchdrift_server.py"
INFO_PLIST="$REPO_ROOT/WatchDrift/Info.plist"

if [[ ! -f "$SERVER_PY" ]]; then
  echo "❌ 未找到服务端文件: $SERVER_PY"
  exit 1
fi

echo "🔗 正在通过 ssh ${VPS_HOST} 测试连接..."
if ! ssh -o ConnectTimeout=10 "$VPS_HOST" "echo ok" >/dev/null; then
  echo "❌ 无法连接 ssh ${VPS_HOST}，请确认在你的 Mac 终端能正常执行: ssh ${VPS_HOST}"
  exit 1
fi
echo "✅ SSH 连接 ${VPS_HOST} 成功！"

# 检测远端是否已有配置好的 GEMINI_API_KEY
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
  read -r -s -p "🔑 请粘贴你的 Gemini API Key（输入过程不显示字符，粘贴后直接按回车）: " NEW_GEMINI_KEY
  echo ""
  NEW_GEMINI_KEY="$(printf '%s' "$NEW_GEMINI_KEY" | tr -d '\r\n[:space:]')"
  if [[ -z "$NEW_GEMINI_KEY" ]]; then
    echo "❌ API Key 不能为空，请重新运行脚本并粘贴有效的 Gemini API Key。"
    exit 1
  fi
else
  echo "ℹ️ 检测到 VPS 已存有 GEMINI_API_KEY（如需更换可加 --update-key 参数）。"
fi

echo "📤 正在上传 watchdrift_server.py 至 ${VPS_HOST}..."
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

echo "⚙️ 正在配置 systemd 守护服务并启动端口 TCP ${PORT}..."
VPS_PUBLIC_IP="$(ssh "$VPS_HOST" "PORT=${PORT} bash -s" <<'REMOTE_SH'
set -euo pipefail
if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "REMOTE_ERR: VPS 未安装 python3" >&2
  exit 1
fi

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

# 若系统内部启用了 ufw 防火墙，放行对应 TCP 端口
if command -v ufw >/dev/null 2>&1; then
  if $SUDO ufw status 2>/dev/null | grep -q "Status: active"; then
    $SUDO ufw allow "${PORT}/tcp" >/dev/null 2>&1 || true
  fi
fi

sleep 1
if ! curl -fsSL --max-time 5 "http://127.0.0.1:${PORT}/health" >/dev/null; then
  $SUDO journalctl -u watchdrift-proxy -n 25 --no-pager >&2
  exit 1
fi

PUB_IP="$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null \
  || curl -4 -fsSL --max-time 5 https://ifconfig.me 2>/dev/null \
  || curl -4 -fsSL --max-time 5 https://icanhazip.com 2>/dev/null \
  || echo "")"
printf '%s' "$PUB_IP" | tr -d '\r\n[:space:]'
REMOTE_SH
)"

if [[ -z "$VPS_PUBLIC_IP" ]]; then
  echo "⚠️ 服务已在 VPS 内启动成功，但未能自动查询到公网 IPv4，请在 App「设置」手动填入 http://你的VPS公网IP:${PORT}"
  exit 0
fi

PROXY_URL="http://${VPS_PUBLIC_IP}:${PORT}"
echo "🌐 检测到 VPS 公网服务地址: ${PROXY_URL}"

echo "📡 正在从你的 Mac 本机测试公网 TCP ${PORT} 连通性..."
if HEALTH_RESP="$(curl -fsSL --max-time 8 "${PROXY_URL}/health" 2>/dev/null)"; then
  echo "✅ 公网连通测试通过！返回: ${HEALTH_RESP}"
else
  echo "⚠️ VPS 内部服务已启动，但从本机访问 ${PROXY_URL}/health 超时。"
  echo "   请检查云平台安全组/防火墙入站规则是否已对 0.0.0.0/0 放行 TCP ${PORT}。"
fi

# 在 Mac 上自动将中转地址写入本地 Info.plist（并标记 skip-worktree 防止将你的公网 IP 提交到公开 Git 仓库）
if [[ -f "$INFO_PLIST" && -x "/usr/libexec/PlistBuddy" ]]; then
  git -C "$REPO_ROOT" update-index --no-skip-worktree "WatchDrift/Info.plist" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Set :WatchDriftDefaultProxyURL ${PROXY_URL}" "$INFO_PLIST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :WatchDriftDefaultProxyURL string ${PROXY_URL}" "$INFO_PLIST"
  git -C "$REPO_ROOT" update-index --skip-worktree "WatchDrift/Info.plist" >/dev/null 2>&1 || true
  echo "✅ 已将 ${PROXY_URL} 自动注入你本地 Xcode 工程（不会上传到 GitHub）！"
fi

echo ""
echo "======================================================================"
echo "🎉 VPS 中转服务部署完成！"
echo "   服务地址: ${PROXY_URL}"
echo "   下一步：切回 Xcode 按一下 Cmd + R 重新运行到手机，"
echo "          App 会自动默认连接你的 VPS（无需在手机键盘手敲 IP 地址）！"
echo "======================================================================"
