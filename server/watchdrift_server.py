#!/usr/bin/env python3
"""
WatchDrift (时差计) — 机械表视觉识别 VPS 中转与多用户设备限流服务
零第三方 pip 依赖（仅使用 Python 3 标准库 http.server + urllib + sqlite3），极低内存占用（<20MB）。

环境变量配置（默认由 /etc/watchdrift-proxy.env 注入）：
  GEMINI_API_KEY          必填，Google AI Studio API Key
  PORT                    监听端口，默认 9356
  BIND_HOST               监听地址，默认 0.0.0.0
  DEFAULT_MODEL           默认模型，默认 gemini-helium
  DAILY_LIMIT_PER_DEVICE  单台 iOS 设备（Keychain UUID）每日最大识别次数，默认 30
  GLOBAL_DAILY_LIMIT      全平台所有设备单日总调用熔断上限，默认 1000
  DB_PATH                 SQLite 限流数据库路径，默认 /var/lib/watchdrift-proxy/usage.db
"""

import datetime
import json
import logging
import os
import re
import sqlite3
import threading
import time
import urllib.error
import urllib.request
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
logger = logging.getLogger("watchdrift-proxy")

PORT = int(os.environ.get("PORT", "9356"))
BIND_HOST = os.environ.get("BIND_HOST", "0.0.0.0")
GEMINI_API_KEY = os.environ.get("GEMINI_API_KEY", "").strip()
DEFAULT_MODEL = os.environ.get("DEFAULT_MODEL", "gemini-helium").strip() or "gemini-helium"
DAILY_LIMIT_PER_DEVICE = int(os.environ.get("DAILY_LIMIT_PER_DEVICE", "30"))
GLOBAL_DAILY_LIMIT = int(os.environ.get("GLOBAL_DAILY_LIMIT", "1000"))
DB_PATH = os.environ.get("DB_PATH", "/var/lib/watchdrift-proxy/usage.db")

ALLOWED_MODELS = {"gemini-helium", "gemini-4-neon", "gemini-4-carbon"}
MAX_REQUEST_BODY_BYTES = 4 * 1024 * 1024  # 4 MB 上限，防止恶意大图耗尽内存
DEVICE_ID_PATTERN = re.compile(r"^[A-Za-z0-9\-_]{12,72}$")

GEMINI_INTERACTIONS_URL = "https://generativelanguage.googleapis.com/v1beta/interactions"

HOROLOGY_PROMPT = """你是一位资深瑞士与日本高级机械腕表鉴定师与精密读时专家。请仔细观察这张腕表照片并提取以下信息：
1. 腕表身份识别：观察表盘 Logo、系列铭文、指针形状（如奔驰针、雪花针、阔箭针、太妃针）、表圈刻度（如 24 小时固定钢圈、陶瓷潜水圈、测速计 Tachymeter）、日历放大镜等特征，给出最准确的中文常见表款名称作为 `watch_title`（例如："劳力士 探险家型 II"、"劳力士 潜航者型黑水鬼"、"欧米茄 超霸专业月球表"、"帝舵 碧湾 1958"、"万国 葡萄牙计时"、"浪琴 康卡斯潜水"、"冠蓝狮 雪花盘"）。若只能确定品牌无法确定具体系列，只填品牌中文名；若完全看不出品牌，返回空字符串。
2. 表盘指针精确读时（12 小时制）：
   - 仔细区分【时针】（较短）、【分针】（较长）与【正常走时秒针】（细长中置秒针，或小三针/计时表盘上的独立常动小秒针）。
   - 注意：切勿把 GMT 24 小时副针（例如探险家型 II 的橙色大箭头 24 小时针）或停在 12 点位的计时码表大秒针误认为当前走时时针或秒针！
   - `hour` 范围 1~12，`minute` 范围 0~59，`second` 范围 0.0~59.5（精确到 0.5 秒）。
3. 表盘主体特写定位：给出圆形/方形表盘（包含外圈表圈 Bezel）在整张图中的归一化中心坐标 `dial_center_x` (0.0~1.0)、`dial_center_y` (0.0~1.0) 以及归一化半径 `dial_radius` (0.05~0.5)。"""

RESPONSE_SCHEMA = {
    "type": "object",
    "properties": {
        "is_watch_detected": {"type": "boolean"},
        "watch_title": {"type": "string", "description": "中文表款名称，如：劳力士 探险家型 II"},
        "brand": {"type": "string", "description": "品牌中英文，如：劳力士 Rolex"},
        "model_reference": {"type": "string", "description": "系列或参考型号特征，如：Explorer II Ref.226570 白盘"},
        "time_readable": {"type": "boolean"},
        "hour": {"type": "integer", "description": "12小时制时针读数 1-12"},
        "minute": {"type": "integer", "description": "分针读数 0-59"},
        "second": {"type": "number", "description": "秒针读数 0.0-59.5"},
        "dial_center_x": {"type": "number", "description": "表盘中心归一化横坐标 0.0-1.0"},
        "dial_center_y": {"type": "number", "description": "表盘中心归一化纵坐标 0.0-1.0"},
        "dial_radius": {"type": "number", "description": "表盘包含表圈的归一化半径 0.1-0.5"},
        "confidence_note": {"type": "string", "description": "简短读时与鉴定说明"},
    },
    "required": [
        "is_watch_detected",
        "watch_title",
        "brand",
        "model_reference",
        "time_readable",
        "hour",
        "minute",
        "second",
        "dial_center_x",
        "dial_center_y",
        "dial_radius",
        "confidence_note",
    ],
}


class QuotaStore:
    """基于 SQLite 的线程安全设备每日限流存储"""

    def __init__(self, db_path: str):
        self.db_path = db_path
        self._lock = threading.Lock()
        os.makedirs(os.path.dirname(os.path.abspath(db_path)), exist_ok=True)
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, timeout=5.0)
        conn.execute("PRAGMA journal_mode=WAL;")
        return conn

    def _init_db(self) -> None:
        with self._lock, self._connect() as conn:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS daily_device_usage (
                    device_id TEXT NOT NULL,
                    utc_date TEXT NOT NULL,
                    used_count INTEGER NOT NULL DEFAULT 0,
                    updated_at INTEGER NOT NULL,
                    PRIMARY KEY (device_id, utc_date)
                )
                """
            )
            conn.commit()

    @staticmethod
    def _today_utc() -> str:
        return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")

    def peek_device_remaining(self, device_id: str) -> int:
        if not device_id or not DEVICE_ID_PATTERN.match(device_id):
            return DAILY_LIMIT_PER_DEVICE
        today = self._today_utc()
        with self._lock, self._connect() as conn:
            row = conn.execute(
                "SELECT used_count FROM daily_device_usage WHERE device_id = ? AND utc_date = ?",
                (device_id, today),
            ).fetchone()
            used = int(row[0]) if row else 0
            return max(0, DAILY_LIMIT_PER_DEVICE - used)

    def try_consume(self, device_id: str) -> tuple[bool, str, int, int]:
        """
        原子预扣减配额。
        返回: (allowed, reject_reason, used_after, remaining_after)
        """
        today = self._today_utc()
        now_ts = int(time.time())
        with self._lock, self._connect() as conn:
            total_row = conn.execute(
                "SELECT COALESCE(SUM(used_count), 0) FROM daily_device_usage WHERE utc_date = ?",
                (today,),
            ).fetchone()
            global_used = int(total_row[0]) if total_row else 0
            if global_used >= GLOBAL_DAILY_LIMIT:
                return (
                    False,
                    "服务端今日总识别额度已达保护上限，请稍后再试或直接手动微调读秒。",
                    DAILY_LIMIT_PER_DEVICE,
                    0,
                )

            row = conn.execute(
                "SELECT used_count FROM daily_device_usage WHERE device_id = ? AND utc_date = ?",
                (device_id, today),
            ).fetchone()
            used = int(row[0]) if row else 0
            if used >= DAILY_LIMIT_PER_DEVICE:
                return (
                    False,
                    f"本设备今日免费 AI 识别次数已达上限（{DAILY_LIMIT_PER_DEVICE} 次/天），可放大照片手动微调读秒。",
                    used,
                    0,
                )

            new_used = used + 1
            conn.execute(
                """
                INSERT INTO daily_device_usage (device_id, utc_date, used_count, updated_at)
                VALUES (?, ?, 1, ?)
                ON CONFLICT(device_id, utc_date)
                DO UPDATE SET used_count = used_count + 1, updated_at = excluded.updated_at
                """,
                (device_id, today, now_ts),
            )
            conn.commit()
            return True, "", new_used, max(0, DAILY_LIMIT_PER_DEVICE - new_used)

    def refund_one(self, device_id: str) -> None:
        """若上游 Gemini 请求异常失败，退回本次预扣减配额，不浪费用户次数"""
        today = self._today_utc()
        with self._lock, self._connect() as conn:
            conn.execute(
                """
                UPDATE daily_device_usage
                SET used_count = MAX(0, used_count - 1)
                WHERE device_id = ? AND utc_date = ?
                """,
                (device_id, today),
            )
            conn.commit()


QUOTA_STORE = QuotaStore(DB_PATH)


def extract_output_text(interaction_obj: dict) -> str:
    direct = interaction_obj.get("output_text")
    if isinstance(direct, str) and direct.strip():
        return direct.strip()
    steps = interaction_obj.get("steps")
    if isinstance(steps, list):
        for step in reversed(steps):
            if not isinstance(step, dict) or step.get("type") != "model_output":
                continue
            contents = step.get("content")
            if not isinstance(contents, list):
                continue
            parts = [
                item.get("text", "")
                for item in contents
                if isinstance(item, dict) and item.get("type") == "text"
            ]
            joined = "".join(parts).strip()
            if joined:
                return joined
    return ""


def call_gemini_vision(image_base64: str, mime_type: str, model: str) -> dict:
    payload = {
        "model": model,
        "store": False,
        "input": [
            {"type": "text", "text": HOROLOGY_PROMPT},
            {"type": "image", "data": image_base64, "mime_type": mime_type},
        ],
        "response_format": {
            "type": "text",
            "mime_type": "application/json",
            "schema": RESPONSE_SCHEMA,
        },
    }

    body_bytes = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        GEMINI_INTERACTIONS_URL,
        data=body_bytes,
        method="POST",
        headers={
            "x-goog-api-key": GEMINI_API_KEY,
            "Content-Type": "application/json",
            "Api-Revision": "2026-05-20",
        },
    )

    with urllib.request.urlopen(req, timeout=25.0) as resp:
        raw = resp.read().decode("utf-8")

    interaction_json = json.loads(raw)
    output_text = extract_output_text(interaction_json)
    if not output_text:
        raise ValueError("Empty model_output from Gemini Interactions API")
    return json.loads(output_text)


class WatchProxyHandler(BaseHTTPRequestHandler):
    server_version = "WatchDriftProxy/1.0"

    def _send_json(self, status_code: int, data: dict) -> None:
        encoded = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def do_GET(self) -> None:
        if self.path.startswith("/health") or self.path == "/":
            device_id = (self.headers.get("X-Device-ID") or "").strip()
            remaining = QUOTA_STORE.peek_device_remaining(device_id)
            self._send_json(
                HTTPStatus.OK,
                {
                    "ok": True,
                    "service": "watchdrift-gemini-proxy",
                    "model": DEFAULT_MODEL,
                    "dailyLimitPerDevice": DAILY_LIMIT_PER_DEVICE,
                    "deviceRemainingToday": remaining,
                    "geminiConfigured": bool(GEMINI_API_KEY),
                    "serverTimeUnix": round(time.time(), 3),
                },
            )
            return
        self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "Not found"})

    def do_POST(self) -> None:
        if self.path != "/v1/analyze-watch":
            self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "Unknown endpoint"})
            return

        if not GEMINI_API_KEY:
            self._send_json(
                HTTPStatus.SERVICE_UNAVAILABLE,
                {"ok": False, "error": "VPS 服务端尚未配置 GEMINI_API_KEY"},
            )
            return

        device_id = (self.headers.get("X-Device-ID") or "").strip()
        if not DEVICE_ID_PATTERN.match(device_id):
            self._send_json(
                HTTPStatus.BAD_REQUEST,
                {"ok": False, "error": "缺少合法的设备标识 X-Device-ID"},
            )
            return

        try:
            content_length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            content_length = 0

        if content_length <= 0 or content_length > MAX_REQUEST_BODY_BYTES:
            self._send_json(
                HTTPStatus.REQUEST_ENTITY_TOO_LARGE,
                {"ok": False, "error": "上传表盘图片体积超出限制（最大 4MB）"},
            )
            return

        try:
            raw_body = self.rfile.read(content_length)
            req_json = json.loads(raw_body.decode("utf-8"))
        except Exception:
            self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "无效的 JSON 请求体"})
            return

        image_b64 = req_json.get("image_base64", "")
        mime_type = req_json.get("mime_type", "image/jpeg")
        requested_model = req_json.get("model", DEFAULT_MODEL)
        model = requested_model if requested_model in ALLOWED_MODELS else DEFAULT_MODEL

        if not isinstance(image_b64, str) or len(image_b64) < 100:
            self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "缺少表盘图片数据"})
            return

        if mime_type not in ("image/jpeg", "image/png", "image/webp"):
            mime_type = "image/jpeg"

        allowed, reject_msg, used_count, remaining_count = QUOTA_STORE.try_consume(device_id)
        if not allowed:
            logger.warning("Quota exceeded for device=%s", device_id[:12])
            self._send_json(
                HTTPStatus.TOO_MANY_REQUESTS,
                {
                    "ok": False,
                    "error": reject_msg,
                    "quota": {
                        "limit": DAILY_LIMIT_PER_DEVICE,
                        "used": used_count,
                        "remaining": 0,
                    },
                },
            )
            return

        t0 = time.time()
        try:
            result = call_gemini_vision(image_base64=image_b64, mime_type=mime_type, model=model)
            elapsed_ms = int((time.time() - t0) * 1000)
            logger.info(
                "Analyzed watch for device=%s model=%s title=%r in %dms (remaining=%d)",
                device_id[:12],
                model,
                result.get("watch_title", ""),
                elapsed_ms,
                remaining_count,
            )
            response_payload = dict(result)
            response_payload["ok"] = True
            response_payload["model_used"] = model
            response_payload["latency_ms"] = elapsed_ms
            response_payload["quota"] = {
                "limit": DAILY_LIMIT_PER_DEVICE,
                "used": used_count,
                "remaining": remaining_count,
            }
            self._send_json(HTTPStatus.OK, response_payload)
        except urllib.error.HTTPError as e:
            QUOTA_STORE.refund_one(device_id)
            err_detail = ""
            try:
                err_detail = e.read().decode("utf-8")[:180]
            except Exception:
                pass
            logger.error("Gemini HTTP %d: %s", e.code, err_detail)
            self._send_json(
                HTTPStatus.BAD_GATEWAY,
                {"ok": False, "error": f"上游 Gemini 接口返回 HTTP {e.code}"},
            )
        except Exception as e:
            QUOTA_STORE.refund_one(device_id)
            logger.exception("Gemini request failed")
            self._send_json(
                HTTPStatus.BAD_GATEWAY,
                {"ok": False, "error": f"中转识别异常: {str(e)[:120]}"},
            )

    def log_message(self, fmt: str, *args) -> None:
        # 使用结构化 logger 替代默认 stderr 访问日志，避免泄露敏感头
        pass


def main() -> None:
    if not GEMINI_API_KEY:
        logger.warning("GEMINI_API_KEY is empty! Requests to /v1/analyze-watch will return 503.")
    httpd = ThreadingHTTPServer((BIND_HOST, PORT), WatchProxyHandler)
    httpd.daemon_threads = True
    logger.info(
        "WatchDrift Gemini Proxy listening on %s:%d (model=%s, limit=%d/day/device)",
        BIND_HOST,
        PORT,
        DEFAULT_MODEL,
        DAILY_LIMIT_PER_DEVICE,
    )
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        logger.info("Shutting down...")
        httpd.server_close()


if __name__ == "__main__":
    main()
