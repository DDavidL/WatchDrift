#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# 时差计 (WatchDrift) — Mac 一键编译签名并安装到已连接 iPhone 脚本
# 已预置 Team ID: 49J7M8PVF6 与唯一 Bundle ID: com.watchdrift.app.49j7m8pvf6
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "❌ 此一键装机脚本需要在你连接了 iPhone 的 Mac 终端中运行。"
  exit 1
fi

# 1. 自动定位完整 Xcode.app（避免系统 xcode-select 指向 CommandLineTools 报错）
if ! xcodebuild -version >/dev/null 2>&1; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  else
    echo "❌ 未检测到 /Applications/Xcode.app，请确认 Mac 已安装 Xcode。"
    exit 1
  fi
fi

echo "🔍 正在检测已连接到 Mac 的 iPhone 真机..."

TMP_JSON="$(mktemp /tmp/watchdrift_devices.XXXXXX.json)"
trap 'rm -f "$TMP_JSON"' EXIT

DEVICE_INFO=""
if xcrun devicectl list devices --json-output "$TMP_JSON" >/dev/null 2>&1; then
  DEVICE_INFO="$(python3 - "$TMP_JSON" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
    devices = data.get("result", {}).get("devices", [])
    candidates = []
    for d in devices:
        hw = d.get("hardwareProperties", {})
        conn = d.get("connectionProperties", {})
        props = d.get("deviceProperties", {})
        if hw.get("platform") != "iOS":
            continue
        if hw.get("reality") == "simulator":
            continue
        pairing = conn.get("pairingState", "")
        tunnel = conn.get("tunnelState", "")
        transport = conn.get("transportType", "")
        udid = hw.get("udid") or d.get("identifier") or ""
        core_id = d.get("identifier") or udid
        name = props.get("name") or "iPhone"
        if not udid:
            continue
        # 过滤完全离线未连接的历史配对设备
        if tunnel == "unavailable" and transport not in ("wired", "localNetwork"):
            continue
        score = 0
        if transport == "wired":
            score += 100
        elif transport == "localNetwork":
            score += 50
        if tunnel == "connected":
            score += 30
        if pairing == "paired":
            score += 20
        if hw.get("deviceType") == "iPhone":
            score += 10
        candidates.append((score, udid, core_id, name))
    if candidates:
        candidates.sort(key=lambda x: x[0], reverse=True)
        _, udid, core_id, name = candidates[0]
        print(f"{udid}|{core_id}|{name}")
except Exception:
    pass
PY
)"
fi

# 回退：通过 xctrace 检测有线连接的真机
if [[ -z "$DEVICE_INFO" ]]; then
  XCTRACE_OUT="$(xcrun xctrace list devices 2>&1 || true)"
  DEVICE_INFO="$(python3 - "$XCTRACE_OUT" <<'PY'
import re, sys
text = sys.argv[1]
in_devices = False
for line in text.splitlines():
    s = line.strip()
    if s == "== Devices ==":
        in_devices = True
        continue
    if s.startswith("=="):
        if in_devices:
            break
        continue
    if not in_devices or not s:
        continue
    if "Mac" in s and ("MacBook" in s or "iMac" in s or "Mac mini" in s or "Mac Studio" in s or "Mac Pro" in s):
        continue
    m = re.match(r"^(.+?)\s+\([0-9.]+\)\s+\(([0-9A-Fa-f-]+)\)$", s)
    if m:
        name, udid = m.group(1), m.group(2)
        print(f"{udid}|{udid}|{name}")
        sys.exit(0)
PY
)"
fi

if [[ -z "$DEVICE_INFO" ]]; then
  echo "⚠️ 未检测到已解锁并配对的 iPhone 真机。请确认："
  echo "   1. iPhone 已用数据线连接 Mac 并处于【解锁亮屏】状态；"
  echo "   2. iPhone 弹窗已点击【信任此电脑】；"
  echo "   3. iPhone【设置 -> 隐私与安全性 -> 开发者模式】已开启。"
  echo "👉 正在为你打开 Xcode 工程，连接就绪后直接按 Cmd + R 即可安装："
  open "$SCRIPT_DIR/WatchDrift.xcodeproj" || true
  exit 1
fi

IFS='|' read -r IPHONE_UDID IPHONE_CORE_ID IPHONE_NAME <<< "$DEVICE_INFO"
echo "✅ 已识别真机: ${IPHONE_NAME} (UDID: ${IPHONE_UDID})"

TEAM_ID="${TEAM_ID:-49J7M8PVF6}"
TEAM_LOWER="$(echo "$TEAM_ID" | tr '[:upper:]' '[:lower:]')"
BUNDLE_ID="${BUNDLE_ID:-com.watchdrift.app.${TEAM_LOWER}}"

echo "🔐 开发者 Team ID: ${TEAM_ID}"
echo "📦 应用 Bundle ID: ${BUNDLE_ID}"
echo "🛠 正在编译并自动签名（首次真机签名约需 20~45 秒）..."

DERIVED_DIR="$SCRIPT_DIR/build/DerivedData"

if ! xcodebuild \
  -project "$SCRIPT_DIR/WatchDrift.xcodeproj" \
  -scheme "WatchDrift" \
  -configuration Debug \
  -destination "platform=iOS,id=${IPHONE_UDID}" \
  -derivedDataPath "$DERIVED_DIR" \
  -allowProvisioningUpdates \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
  CODE_SIGN_STYLE=Automatic \
  build; then
  echo ""
  echo "⚠️ 命令行自动签名需要 Xcode 图形界面首次确认 Apple ID 或注册新设备。"
  echo "👉 正在为你自动打开已配好 Team ID (${TEAM_ID}) 的 Xcode 工程，在顶部选中「${IPHONE_NAME}」按 Cmd + R 即可直接安装！"
  open "$SCRIPT_DIR/WatchDrift.xcodeproj" || true
  exit 1
fi

APP_PATH="$DERIVED_DIR/Build/Products/Debug-iphoneos/WatchDrift.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "❌ 未找到编译产物: $APP_PATH"
  exit 1
fi

echo "📲 正在将「时差计」安装到 ${IPHONE_NAME}..."
xcrun devicectl device install app --device "$IPHONE_CORE_ID" "$APP_PATH"

echo "🚀 正在你的 iPhone 上启动「时差计」..."
if ! xcrun devicectl device process launch --device "$IPHONE_CORE_ID" "$BUNDLE_ID" >/dev/null 2>&1; then
  echo ""
  echo "✅ 「时差计」已成功安装到 ${IPHONE_NAME} 桌面！"
  echo "👉 若首次打开提示“不受信任的开发者”，请在 iPhone 上打开："
  echo "   【设置 -> 通用 -> VPN 与设备管理】-> 点击你的开发者账号 -> 选择【信任】，即可打开使用！"
else
  echo ""
  echo "🎉 安装并启动成功！请查看 ${IPHONE_NAME} 屏幕上的「时差计」。"
fi
