#!/usr/bin/env python3
"""
WatchDrift (时差计) — 机械表视觉识别 VPS 中转与多用户设备限流服务
零第三方 pip 依赖（仅使用 Python 3 标准库 http.server + urllib + sqlite3），极低内存占用（<20MB）。

核心能力：
  1. 自动适配 Google AI Studio Interactions API 真实模型 ID（默认 gemini-4-hydrogen，支持 gemini-4-neon / gemini-4-carbon / gemini-3.8-flash），
     当指定高阶模型因 API Key 免费档额度限制 (429/403) 或别名不可用 (404) 时，自动无缝回退至可用模型。
  2. 默认开启 generation_config={"thinking_level": "high"} + 图片 resolution="ultra_high"（2240 视觉 Token），
     对齐聊天界面「高」推理档位的腕表细节辨识精度。
  3. 基于 SQLite WAL 的按手机 Keychain 匿名设备 ID 每日限流 + 全局熔断 + 失败自动退还配额。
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

# Google AI Studio 官方通用 Gemini 4 高速多模态模型为 gemini-4-hydrogen
RAW_DEFAULT_MODEL = os.environ.get("DEFAULT_MODEL", "gemini-4-hydrogen").strip() or "gemini-4-hydrogen"
# 兼容旧配置文件中写的 gemini-helium，自动映射到 AI Studio 公开 API 对应的 gemini-4-hydrogen
MODEL_ALIAS_MAP = {
    "gemini-helium": "gemini-4-hydrogen",
}
DEFAULT_MODEL = MODEL_ALIAS_MAP.get(RAW_DEFAULT_MODEL, RAW_DEFAULT_MODEL)

DAILY_LIMIT_PER_DEVICE = int(os.environ.get("DAILY_LIMIT_PER_DEVICE", "30"))
GLOBAL_DAILY_LIMIT = int(os.environ.get("GLOBAL_DAILY_LIMIT", "1000"))
DB_PATH = os.environ.get("DB_PATH", "/var/lib/watchdrift-proxy/usage.db")

ALLOWED_MODELS = {
    "gemini-4-hydrogen",
    "gemini-4-neon",
    "gemini-4-carbon",
    "gemini-3.8-flash",
    "gemini-helium",
}
FALLBACK_CASCADE = [
    "gemini-4-hydrogen",
    "gemini-3.8-flash",
]

MAX_REQUEST_BODY_BYTES = 6 * 1024 * 1024  # 6 MB 上限，支持 1600px 高清表盘照片
DEVICE_ID_PATTERN = re.compile(r"^[A-Za-z0-9\-_]{12,72}$")

GEMINI_INTERACTIONS_URL = "https://generativelanguage.googleapis.com/v1beta/interactions"

HOROLOGY_PROMPT = """你是一位资深瑞士与日本高级机械腕表鉴定师与精密读时专家。请仔细观察这张高清腕表照片，按步骤严谨推理并提取结构化信息：

【第一步：关键视觉特征逐项核对（填入 visual_evidence）】
请先仔细观察并写出你看到的细节：
- 表圈（Bezel）：是固定拉丝精钢 24 小时数字刻度圈（如 2,4,6...24）？还是单向旋转陶瓷潜水圈（10,20,30,40,50）？双色 24h 旋转圈？测速计（Tachymeter）计时圈？三角坑纹狗牙圈？还是纯光滑抛光圈？
- 指针数量与形态：是三针还是四针？时针是否是奔驰针（Mercedes hand）、雪花针（Snowflake）、阔箭针、太妃针或棒状直针？是否有第四根彩色（如橙色或红色大箭头）24 小时 GMT 副针？
- 日历与复杂功能：3 点位（或其他位置）是否有日历窗及小窗凸透镜（Cyclops 放大镜）？是否有计时小表盘？
- 表盘颜色与铭文：表盘底色（如极地白盘、黑盘、蓝盘等），6 点位上方或 12 点位下方印有哪些具体系列单词？

【第二步：腕表精准命名（填入 watch_title）】
- ⚠️ 劳力士（Rolex）鉴定防错铁律：几乎所有劳力士运动款与经典款（探险家型 I / II、潜航者水鬼、格林尼治型 II、日志型、迪通拿、游艇名仕、海使型）在 12 点位下方都印有 `ROLEX OYSTER PERPETUAL` 或 `ROLEX OYSTER PERPETUAL DATE`（意为蚝式恒动防水自动表壳）！**绝对禁止**仅因看到 `OYSTER PERPETUAL` 字样就将其判为入门款「劳力士 蚝式恒动」！
  * 固定钢圈 24 小时刻度 + 奔驰针 + 橙色（或红色）24 小时 GMT 第四针 + 3 点位日历放大镜 = **"劳力士 探险家型 II"**（Explorer II，白盘为极地白盘如 Ref.226570/216570/16570，黑盘同理）。
  * 光圈 + 3/6/9 阿拉伯数字时标 + 奔驰三针无日历 = **"劳力士 探险家型"**（Explorer）。
  * 单向旋转 60 分钟潜水圈 + 奔驰三针 = **"劳力士 潜航者型"**（Submariner，有历/无历水鬼）。
  * 双向 24 小时旋转圈 + 第四根 GMT 针 + 日历放大镜 = **"劳力士 格林尼治型 II"**（GMT-Master II）。
  * 测速圈 + 三个计时副盘 = **"劳力士 宇宙计型迪通拿"**（Daytona）。
  * 光圈或狗牙圈 + 棒状三针（非奔驰针）+ 3 点位日历放大镜 = **"劳力士 日志型"**（Datejust）。
  * 只有【纯光圈无任何数字刻度 + 无日历窗无放大镜 + 简单棒状三针（非奔驰针）】才是真正的 **"劳力士 蚝式恒动"**。
- 其他品牌同理给出最具体准确的中文常用表款名（如："欧米茄 超霸专业月球表"、"欧米茄 海马 300 米潜水表"、"帝舵 碧湾 1958"、"帝舵 碧湾专业型"、"万国 葡萄牙计时"、"冠蓝狮 雪花盘" 等）。

【第三步：表盘指针精确读时（12 小时制）】
- 仔细区分【时针】（短针，劳力士运动款为带奔驰圆环的短针）、【分针】（长针）与【正常走时秒针】（细长秒针，通常带夜光圆点；或小三针/计时码表的独立常动小秒盘秒针）。
- 切勿把探险家型 II / GMT 腕表的橙色/红色大箭头 24 小时针，或停在 12 点位的计时大秒针误认为当前走时时针或秒针！
- `hour` 范围 1~12，`minute` 范围 0~59，`second` 范围 0.0~59.5（精确到 0.5 秒）。

【第四步：表盘主体特写圆心定位】
- 给出表盘（包含外圈 Bezel）在整张图中的归一化中心坐标 `dial_center_x` (0.0~1.0)、`dial_center_y` (0.0~1.0) 以及归一化半径 `dial_radius` (0.05~0.5)。"""

RESPONSE_SCHEMA = {
    "type": "object",
    "properties": {
        "visual_evidence": {
            "type": "string",
            "description": "观察到的表圈刻度类型、指针形状与数量（如是否有橙色GMT第四针、奔驰针）、日历放大镜及6点位系列铭文",
        },
        "is_watch_detected": {"type": "boolean"},
        "watch_title": {"type": "string", "description": "具体准确的中文表款名称，如：劳力士 探险家型 II"},
        "brand": {"type": "string", "description": "品牌中英文，如：劳力士 Rolex"},
        "model_reference": {"type": "string", "description": "具体系列与盘面型号特征，如：Explorer II Ref.226570 极地白盘"},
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
        "visual_evidence",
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


def _single_gemini_call(
    image_base64: str,
    mime_type: str,
    model: str,
    use_ultra_high_res: bool = True,
) -> dict:
    image_part = {
        "type": "image",
        "data": image_base64,
        "mime_type": mime_type,
    }
    if use_ultra_high_res:
        image_part["resolution"] = "ultra_high"

    payload = {
        "model": model,
        "store": False,
        "input": [
            {"type": "text", "text": HOROLOGY_PROMPT},
            image_part,
        ],
        "generation_config": {
            "thinking_level": "high",
        },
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

    with urllib.request.urlopen(req, timeout=55.0) as resp:
        raw = resp.read().decode("utf-8")

    interaction_json = json.loads(raw)
    output_text = extract_output_text(interaction_json)
    if not output_text:
        raise ValueError("Empty model_output from Gemini Interactions API")
    return json.loads(output_text)


def call_gemini_vision_with_cascade(
    image_base64: str,
    mime_type: str,
    requested_model: str,
) -> tuple[dict, str]:
    """
    先尝试用户指定的模型（自动将 gemini-helium 映射为 AI Studio 对应的 gemini-4-hydrogen），
    若该模型在当前 API Key 档位下不可用（404/403/429），自动顺延尝试 FALLBACK_CASCADE。
    """
    primary = MODEL_ALIAS_MAP.get(requested_model, requested_model)
    candidate_chain = [primary] + [m for m in FALLBACK_CASCADE if m != primary]

    last_error = None
    for candidate in candidate_chain:
        try:
            res = _single_gemini_call(
                image_base64=image_base64,
                mime_type=mime_type,
                model=candidate,
                use_ultra_high_res=True,
            )
            return res, candidate
        except urllib.error.HTTPError as e:
            err_body = ""
            try:
                err_body = e.read().decode("utf-8")[:240]
            except Exception:
                pass
            logger.warning("Model %s returned HTTP %d: %s", candidate, e.code, err_body)
            # 若个别模型不支持 resolution=ultra_high 报 400，降级为 high 重试同模型一次
            if e.code == 400 and "resolution" in err_body.lower():
                try:
                    res = _single_gemini_call(
                        image_base64=image_base64,
                        mime_type=mime_type,
                        model=candidate,
                        use_ultra_high_res=False,
                    )
                    return res, candidate
                except Exception as inner_e:
                    last_error = inner_e
                    continue
            last_error = RuntimeError(f"{candidate} HTTP {e.code}: {err_body[:140]}")
            if e.code in (400, 403, 404, 429, 500, 503):
                continue
            raise last_error
        except Exception as e:
            logger.warning("Model %s failed: %s", candidate, e)
            last_error = e
            continue

    raise last_error or RuntimeError("所有候选 Gemini 模型调用均失败")


def probe_available_model() -> dict:
    """用极小文本请求实测当前 GEMINI_API_KEY 在 Google 服务器上的真实可用性"""
    if not GEMINI_API_KEY:
        return {"ok": False, "error": "GEMINI_API_KEY 为空"}

    for candidate in ["gemini-4-hydrogen", "gemini-4-neon", "gemini-3.8-flash"]:
        t0 = time.time()
        payload = {
            "model": candidate,
            "store": False,
            "input": "Reply OK",
            "generation_config": {"thinking_level": "low"},
        }
        req = urllib.request.Request(
            GEMINI_INTERACTIONS_URL,
            data=json.dumps(payload).encode("utf-8"),
            method="POST",
            headers={
                "x-goog-api-key": GEMINI_API_KEY,
                "Content-Type": "application/json",
                "Api-Revision": "2026-05-20",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=15.0) as resp:
                raw = json.loads(resp.read().decode("utf-8"))
            txt = extract_output_text(raw)
            return {
                "ok": True,
                "verifiedModel": candidate,
                "upstreamLatencyMs": int((time.time() - t0) * 1000),
                "sampleReply": txt[:30],
            }
        except urllib.error.HTTPError as e:
            err_txt = ""
            try:
                err_txt = e.read().decode("utf-8")[:160]
            except Exception:
                pass
            last_err = f"{candidate} HTTP {e.code}: {err_txt}"
        except Exception as e:
            last_err = f"{candidate}: {e}"

    return {"ok": False, "error": last_err}


class WatchProxyHandler(BaseHTTPRequestHandler):
    server_version = "WatchDriftProxy/1.2"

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
                    "version": "1.2",
                    "model": DEFAULT_MODEL,
                    "dailyLimitPerDevice": DAILY_LIMIT_PER_DEVICE,
                    "deviceRemainingToday": remaining,
                    "geminiConfigured": bool(GEMINI_API_KEY),
                    "serverTimeUnix": round(time.time(), 3),
                },
            )
            return

        if self.path.startswith("/verify-gemini"):
            self._send_json(HTTPStatus.OK, probe_available_model())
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
                {"ok": False, "error": "上传表盘图片体积超出限制（最大 6MB）"},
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
        if requested_model not in ALLOWED_MODELS:
            requested_model = DEFAULT_MODEL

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
            result, actual_model = call_gemini_vision_with_cascade(
                image_base64=image_b64,
                mime_type=mime_type,
                requested_model=requested_model,
            )
            elapsed_ms = int((time.time() - t0) * 1000)
            logger.info(
                "Analyzed watch for device=%s model=%s title=%r evidence=%r in %dms",
                device_id[:12],
                actual_model,
                result.get("watch_title", ""),
                str(result.get("visual_evidence", ""))[:80],
                elapsed_ms,
            )
            response_payload = dict(result)
            response_payload["ok"] = True
            response_payload["model_used"] = actual_model
            response_payload["latency_ms"] = elapsed_ms
            response_payload["quota"] = {
                "limit": DAILY_LIMIT_PER_DEVICE,
                "used": used_count,
                "remaining": remaining_count,
            }
            self._send_json(HTTPStatus.OK, response_payload)
        except Exception as e:
            QUOTA_STORE.refund_one(device_id)
            logger.exception("Gemini request failed")
            self._send_json(
                HTTPStatus.BAD_GATEWAY,
                {"ok": False, "error": f"上游 Gemini 调用失败: {str(e)[:180]}"},
            )

    def log_message(self, fmt: str, *args) -> None:
        pass


def main() -> None:
    if not GEMINI_API_KEY:
        logger.warning("GEMINI_API_KEY is empty! Requests to /v1/analyze-watch will return 503.")
    httpd = ThreadingHTTPServer((BIND_HOST, PORT), WatchProxyHandler)
    httpd.daemon_threads = True
    logger.info(
        "WatchDrift Gemini Proxy v1.2 listening on %s:%d (default=%s, limit=%d/day/device)",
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
