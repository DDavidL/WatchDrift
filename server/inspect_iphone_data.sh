#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# 时差计 (WatchDrift) — 从已连接 Mac 的 iPhone 真机只读导出并诊断走时测算数据库
# 用法（保持 iPhone 解锁连接 Mac，在 Mac 终端运行）：
#   ~/WatchDrift/server/inspect_iphone_data.sh
# ==============================================================================

BUNDLE_ID="${BUNDLE_ID:-com.watchdrift.app.49j7m8pvf6}"
DUMP_DIR="/tmp/watchdrift_iphone_inspect"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "❌ 请在连接了 iPhone 的 Mac 终端中运行此脚本。"
  exit 1
fi

echo "🔍 正在查找已连接的 iPhone 真机..."
TMP_JSON="$(mktemp /tmp/wd_dev.XXXXXX.json)"
trap 'rm -f "$TMP_JSON"' EXIT

xcrun devicectl list devices --json-output "$TMP_JSON" >/dev/null 2>&1 || true

DEVICE_INFO="$(python3 - "$TMP_JSON" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
    candidates = []
    for d in data.get("result", {}).get("devices", []):
        hw = d.get("hardwareProperties", {})
        conn = d.get("connectionProperties", {})
        props = d.get("deviceProperties", {})
        if hw.get("platform") != "iOS" or hw.get("reality") == "simulator":
            continue
        tunnel = conn.get("tunnelState", "")
        transport = conn.get("transportType", "")
        if tunnel == "unavailable" and transport not in ("wired", "localNetwork"):
            continue
        core_id = d.get("identifier") or hw.get("udid") or ""
        name = props.get("name") or "iPhone"
        score = (100 if transport == "wired" else 40) + (30 if tunnel == "connected" else 0)
        if core_id:
            candidates.append((score, core_id, name))
    if candidates:
        candidates.sort(reverse=True)
        _, cid, name = candidates[0]
        print(f"{cid}|{name}")
except Exception:
    pass
PY
)"

if [[ -z "$DEVICE_INFO" ]]; then
  echo "❌ 未检测到已解锁并连接的 iPhone，请将手机解锁亮屏后重试。"
  exit 1
fi

IFS='|' read -r IPHONE_ID IPHONE_NAME <<< "$DEVICE_INFO"
echo "✅ 已连接设备: ${IPHONE_NAME} (${IPHONE_ID})"

rm -rf "$DUMP_DIR"
mkdir -p "$DUMP_DIR"

echo "📥 正在从手机只读导出 App 数据库与表盘采样元数据 (Bundle: ${BUNDLE_ID})..."
xcrun devicectl device copy from \
  --device "$IPHONE_ID" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE_ID" \
  --source "Library/Application Support" \
  --destination "$DUMP_DIR/AppSupport" >/dev/null

xcrun devicectl device copy from \
  --device "$IPHONE_ID" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE_ID" \
  --source "Documents/WatchPhotos" \
  --destination "$DUMP_DIR/WatchPhotos" >/dev/null 2>&1 || true

python3 - "$DUMP_DIR" <<'PY'
import os
import sys
import math
import shutil
import sqlite3
import datetime

dump_dir = sys.argv[1]
# 兼容 devicectl 不同版本嵌套目录结构
store_path = None
for root, _, files in os.walk(os.path.join(dump_dir, "AppSupport")):
    for fn in files:
        if fn == "default.store":
            store_path = os.path.join(root, fn)
            break

if not store_path or not os.path.exists(store_path):
    print("❌ 未找到 default.store 数据库文件，请检查目录:", dump_dir)
    sys.exit(1)

photos_dir = None
for root, _, files in os.walk(os.path.join(dump_dir, "WatchPhotos")):
    if any(fn.endswith(".jpg") for fn in files):
        photos_dir = root
        break

APPLE_EPOCH_OFFSET = 978307200.0  # 2001-01-01 00:00:00 UTC
SECONDS_12H = 43200.0

def wrap_signed_12h(diff: float) -> float:
    half = SECONDS_12H / 2.0
    mod = math.fmod(diff + half, SECONDS_12H)
    if mod < 0:
        mod += SECONDS_12H
    return mod - half

def fmt_dt(apple_ts: float) -> str:
    dt = datetime.datetime.fromtimestamp(apple_ts + APPLE_EPOCH_OFFSET)
    return dt.strftime("%Y-%m-%d %H:%M:%S.") + f"{int((dt.microsecond / 100000)):d}"

def local_12h_seconds(apple_ts: float) -> float:
    dt = datetime.datetime.fromtimestamp(apple_ts + APPLE_EPOCH_OFFSET)
    return (dt.hour % 12) * 3600.0 + dt.minute * 60.0 + dt.second + dt.microsecond / 1e6

conn = sqlite3.connect(store_path)
conn.row_factory = sqlite3.Row

def rget(row, *candidates, default=None):
    keys = {k.upper(): k for k in row.keys()}
    for c in candidates:
        if c.upper() in keys:
            val = row[keys[c.upper()]]
            if val is not None:
                return val
    return default

tables = [r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()]
sess_table = next((t for t in tables if "TRACKINGSESSION" in t.upper()), None)
snap_table = next((t for t in tables if "WATCHSNAPSHOT" in t.upper()), None)

if not sess_table or not snap_table:
    print("❌ 数据库表结构未找到，当前表:", tables)
    sys.exit(1)

sessions = conn.execute(f"SELECT * FROM {sess_table}").fetchall()
sessions.sort(key=lambda r: float(rget(r, "ZUPDATEDAT", "ZCREATEDAT", default=0.0)), reverse=True)

print("\n" + "=" * 78)
print(f"📊 共从手机读取到 {len(sessions)} 条测算记录")
print("=" * 78)

latest_photo_copied = None

for s_idx, sess in enumerate(sessions, start=1):
    pk = rget(sess, "Z_PK")
    title = rget(sess, "ZTITLE", default="(无标题)")
    sub = rget(sess, "ZSUBTITLE", default="")
    print(f"\n【记录 {s_idx}】{title}  {sub}")
    all_snaps = conn.execute(f"SELECT * FROM {snap_table}").fetchall()
    snaps = [r for r in all_snaps if rget(r, "ZSESSION", "ZTRACKINGSESSION") == pk]
    snaps.sort(key=lambda r: float(rget(r, "ZCAPTUREDATATOMIC", default=0.0)))

    print(f"  采样点数量: {len(snaps)}")
    cum_drift = 0.0
    prev_ts = None
    prev_dial_sec = None
    start_ts = float(rget(snaps[0], "ZCAPTUREDATATOMIC", default=0.0)) if snaps else 0.0

    for idx, sn in enumerate(snaps):
        ts = float(rget(sn, "ZCAPTUREDATATOMIC", default=0.0))
        offset = float(rget(sn, "ZDEVICECLOCKOFFSETSECONDS", default=0.0))
        synced = bool(rget(sn, "ZISNTPSYNCED", default=0))
        dh = int(rget(sn, "ZDIALHOUR", default=0))
        dm = int(rget(sn, "ZDIALMINUTE", default=0))
        ds = float(rget(sn, "ZDIALSECOND", default=0.0))
        disp_h = 12 if (dh % 12 == 0) else (dh % 12)
        dial_str = f"{disp_h:02d}:{dm:02d}:{ds:04.1f}"
        dial_12h = (dh % 12) * 3600.0 + dm * 60.0 + ds

        shutter_12h = local_12h_seconds(ts)
        abs_diff_vs_clock = wrap_signed_12h(dial_12h - shutter_12h)

        full_fn = rget(sn, "ZFULLPHOTOFILENAME", default="")
        closeup_fn = rget(sn, "ZCLOSEUPPHOTOFILENAME", default="")
        file_save_str = "无文件"
        save_delay_str = ""
        if photos_dir and full_fn:
            fp = os.path.join(photos_dir, full_fn)
            if os.path.exists(fp):
                mtime = os.path.getmtime(fp)
                file_dt = datetime.datetime.fromtimestamp(mtime)
                file_save_str = file_dt.strftime("%H:%M:%S.") + f"{int(file_dt.microsecond/100000):d}"
                save_delay = mtime - (ts + APPLE_EPOCH_OFFSET)
                save_delay_str = f" (点保存距快门 {save_delay:+.1f}s)"
                if s_idx == 1 and idx == len(snaps) - 1:
                    dst_full = "/tmp/watchdrift_latest_full.jpg"
                    dst_close = "/tmp/watchdrift_latest_closeup.jpg"
                    shutil.copy2(fp, dst_full)
                    cp = os.path.join(photos_dir, closeup_fn)
                    if os.path.exists(cp):
                        shutil.copy2(cp, dst_close)
                    latest_photo_copied = (dst_full, dst_close)

        print(f"  --------------------------------------------------------------------")
        print(f"  #{idx + 1} | 快门标准时刻: {fmt_dt(ts)}  (NTP={synced}, 手机偏移={offset:+.3f}s)")
        print(f"     | 照片保存落盘: {file_save_str}{save_delay_str}")
        print(f"     | 记录表显读数: {dial_str}   --> [表显 - 快门时刻 = {abs_diff_vs_clock:+.1f} 秒]")
        if idx > 0 and prev_ts is not None and prev_dial_sec is not None:
            seg_elapsed = ts - prev_ts
            exp_dial = math.fmod(prev_dial_sec + seg_elapsed, SECONDS_12H)
            seg_drift = wrap_signed_12h(dial_12h - exp_dial)
            cum_drift += seg_drift
            seg_rate = seg_drift / (seg_elapsed / 86400.0) if seg_elapsed > 0 else 0.0
            tot_elapsed = ts - start_ts
            tot_rate = cum_drift / (tot_elapsed / 86400.0) if tot_elapsed > 0 else 0.0
            print(f"     | 区间经过时长: {seg_elapsed/3600.0:.2f} 小时 ({seg_elapsed:.1f}s)")
            print(f"     | 本段新增误差: {seg_drift:+.1f} 秒 (本段折算日差 {seg_rate:+.2f} s/d)")
            print(f"     | 累计总走时差: {cum_drift:+.1f} 秒 (总平均日差 {tot_rate:+.2f} s/d)")
        ai_note = str(rget(sn, "ZAINOTE", default="")).strip()
        user_note = str(rget(sn, "ZUSERNOTE", default="")).strip()
        if ai_note:
            print(f"     | AI识别状态 : {ai_note}")
        if user_note:
            print(f"     | 用户备注   : {user_note}")

        prev_ts = ts
        prev_dial_sec = dial_12h

print("\n" + "=" * 78)
if latest_photo_copied:
    print(f"🖼 最新一次拍摄的高清原图已导出到本机: {latest_photo_copied[0]}")
    print(f"🖼 最新一次拍摄的表盘特写已导出到本机: {latest_photo_copied[1]}")
print("=" * 78)
PY
