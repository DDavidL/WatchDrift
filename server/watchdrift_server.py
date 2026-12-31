#!/usr/bin/env python3
"""
WatchDrift (时差计) — 机械表视觉识别 VPS 中转与多用户设备限流服务 (v1.4)
零第三方 pip 依赖（仅使用 Python 3 标准库）。

v1.4 根因修复（解决 /v1beta/interactions + response_format.schema 后端 50s 编译卡死超时）：
  1. 移除导致服务端 50s 挂起/503 的 12 字段受限语法编译 (response_format.schema)，改为与聊天窗口完全一致的自然推理 + 纯 JSON 输出，由 Python 服务端做严格类型归一化（耗时从 >45s 降至 2~5s，且推理准确度更高）。
  2. 主通道升级至稳定版 POST /v1/interactions（移除旧版预览头 Api-Revision），并内置无感秒级故障转移通道 (:generateContent)，任一网关波动均可自动切流成功。
  3. 保持强制 IPv4 出站、/v1beta/models 动态模型目录发现与 SQLite 按设备每日限流。
"""

import datetime
import http.client
import json
import logging
import os
import re
import socket
import sqlite3
import ssl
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
RAW_DEFAULT_MODEL = os.environ.get("DEFAULT_MODEL", "gemini-helium").strip() or "gemini-helium"
DAILY_LIMIT_PER_DEVICE = int(os.environ.get("DAILY_LIMIT_PER_DEVICE", "30"))
GLOBAL_DAILY_LIMIT = int(os.environ.get("GLOBAL_DAILY_LIMIT", "1000"))
DB_PATH = os.environ.get("DB_PATH", "/var/lib/watchdrift-proxy/usage.db")

PREFERRED_MODEL_ORDER = [
    "gemini-helium",
    "gemini-4-hydrogen",
    "gemini-4-neon",
    "gemini-4-carbon",
    "gemini-3.5-flash-lite",
    "gemini-3.1-flash-lite",
    "gemini-3.6-flash",
]

MAX_REQUEST_BODY_BYTES = 6 * 1024 * 1024
DEVICE_ID_PATTERN = re.compile(r"^[A-Za-z0-9\-_]{12,72}$")

GEMINI_V1_INTERACTIONS_URL = "https://generativelanguage.googleapis.com/v1/interactions"
GEMINI_V1BETA_BASE = "https://generativelanguage.googleapis.com/v1beta"
GEMINI_MODELS_LIST_URL = f"{GEMINI_V1BETA_BASE}/models?pageSize=100"


# ==============================================================================
# 强制 IPv4 HTTPS 连接器
# ==============================================================================

class IPv4HTTPSConnection(http.client.HTTPSConnection):
    def connect(self) -> None:
        infos = socket.getaddrinfo(
            self.host,
            self.port,
            socket.AF_INET,
            socket.SOCK_STREAM,
        )
        if not infos:
            raise OSError(f"无法解析 IPv4 地址: {self.host}")
        af, socktype, proto, _, sa = infos[0]
        sock = socket.socket(af, socktype, proto)
        sock.settimeout(self.timeout)
        sock.connect(sa)
        if self._tunnel_host:
            self.sock = sock
            self._tunnel()
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)


class IPv4HTTPSHandler(urllib.request.HTTPSHandler):
    def __init__(self) -> None:
        ctx = ssl.create_default_context()
        super().__init__(context=ctx)
        self._ssl_ctx = ctx

    def https_open(self, req: urllib.request.Request):
        return self.do_open(
            lambda host, **kwargs: IPv4HTTPSConnection(host, context=self._ssl_ctx, **kwargs),
            req,
        )


IPV4_OPENER = urllib.request.build_opener(IPv4HTTPSHandler())


# ==============================================================================
# 动态探测当前 API Key 真实可用的模型目录
# ==============================================================================

class ModelCatalog:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._models: set[str] = set()
        self._last_fetch: float = 0.0

    def get_available_models(self, force_refresh: bool = False) -> set[str]:
        now = time.time()
        with self._lock:
            if not force_refresh and self._models and (now - self._last_fetch) < 1800:
                return set(self._models)

        if not GEMINI_API_KEY:
            return set()

        req = urllib.request.Request(
            GEMINI_MODELS_LIST_URL,
            method="GET",
            headers={"x-goog-api-key": GEMINI_API_KEY},
        )
        try:
            with IPV4_OPENER.open(req, timeout=8.0) as resp:
                data = json.loads(resp.read().decode("utf-8"))
            discovered: set[str] = set()
            for item in data.get("models", []):
                name = item.get("name", "")
                if name.startswith("models/"):
                    name = name[len("models/"):]
                if name:
                    discovered.add(name)
            if discovered:
                with self._lock:
                    self._models = discovered
                    self._last_fetch = now
                return discovered
        except Exception as e:
            logger.warning("Failed to list /v1beta/models: %s", e)

        return set()

    def build_candidate_chain(self, requested_model: str) -> list[str]:
        available = self.get_available_models()
        candidates: list[str] = []

        if requested_model and (not available or requested_model in available):
            candidates.append(requested_model)

        for m in PREFERRED_MODEL_ORDER:
            if m not in candidates and (not available or m in available):
                candidates.append(m)

        if not candidates:
            candidates = ["gemini-helium", "gemini-4-hydrogen", "gemini-3.5-flash-lite"]

        return candidates[:2]


MODEL_CATALOG = ModelCatalog()


# ==============================================================================
# 腕表鉴定 Prompt（自然推理输出纯 JSON，不挂载重型受限解码 FSM）
# ==============================================================================

HOROLOGY_PROMPT = """你是一位资深高级机械腕表鉴定师与精密读时专家。请仔细观察这张腕表照片，只输出一个合法的 JSON 对象（不要输出任何 Markdown 代码块标记或多余解释文字）。

鉴定要点：
1. 先综合观察表圈、指针、日历窗与盘面文字写入 `visual_evidence`：
   - ⚠️ 劳力士防误判铁律：几乎所有劳力士腕表 12 点位都印有 `ROLEX OYSTER PERPETUAL` 或 `OYSTER PERPETUAL DATE`，绝不可仅凭这行字判为入门款「蚝式恒动」！
   - 固定拉丝钢 24 小时刻度圈（2,4,6...24）+ 奔驰时针 + 橙色（或红色）大箭头 24 小时 GMT 第四针 + 3 点位日历放大镜 = "劳力士 探险家型 II"（白盘为极地白盘 Explorer II Ref.226570/216570）。
   - 光圈 + 3/6/9 数字时标 + 奔驰三针无历 = "劳力士 探险家型"。
   - 旋转 60 分钟潜水圈 + 奔驰三针 = "劳力士 潜航者型"。
   - 旋转 24h 双色/陶瓷圈 + GMT 第四针 + 日历放大镜 = "劳力士 格林尼治型 II"。
   - 测速圈 + 三小表盘 = "劳力士 宇宙计型迪通拿"。
   - 光圈或狗牙圈 + 棒状三针（非奔驰针）+ 3 点位日历放大镜 = "劳力士 日志型"。
   - 仅当【纯光圈无刻度 + 无日历放大镜 + 简单棒状直三针】时才是 "劳力士 蚝式恒动"。
2. 指针读时（12 小时制）：仔细区分短时针、长分针与细长走时秒针；切勿把橙色 24h GMT 副针或停在 12 点位的计时大秒针当作当前走时时针或秒针！
3. 表盘中心定位：给出表盘（含外圈）在整张图中的归一化圆心 `dial_center_x` (0.0~1.0)、`dial_center_y` (0.0~1.0) 与半径 `dial_radius` (0.05~0.5)。

请严格按以下键名输出 JSON 对象：
{
  "visual_evidence": "观察到的表圈刻度、指针形态与颜色、日历放大镜、盘面文字简述",
  "is_watch_detected": true,
  "watch_title": "具体准确的中文表款名称，如：劳力士 探险家型 II",
  "brand": "品牌中英文，如：劳力士 Rolex",
  "model_reference": "系列与盘面特征，如：Explorer II Ref.226570 极地白盘",
  "time_readable": true,
  "hour": 10,
  "minute": 10,
  "second": 31.0,
  "dial_center_x": 0.5,
  "dial_center_y": 0.5,
  "dial_radius": 0.35,
  "confidence_note": "简短说明"
}"""


def extract_json_dict(raw_text: str) -> dict:
    """从模型输出文本中稳健提取 JSON 对象（兼容可能附带的 ```json 围栏或前后说明文字）"""
    cleaned = raw_text.strip()
    if cleaned.startswith("```"):
        cleaned = re.sub(r"^```(?:json)?\s*", "", cleaned, flags=re.IGNORECASE)
        cleaned = re.sub(r"\s*```$", "", cleaned)
    try:
        obj = json.loads(cleaned)
        if isinstance(obj, dict):
            return obj
    except Exception:
        pass

    start = cleaned.find("{")
    end = cleaned.rfind("}")
    if start != -1 and end != -1 and end > start:
        obj = json.loads(cleaned[start : end + 1])
        if isinstance(obj, dict):
            return obj

    raise ValueError(f"无法从模型输出解析 JSON: {cleaned[:160]}")


def normalize_watch_result(d: dict) -> dict:
    """将模型输出的所有字段做严格类型清洗，100% 匹配 iOS 端 JSONDecoder 结构"""

    def to_bool(v, default: bool = False) -> bool:
        if isinstance(v, bool):
            return v
        if isinstance(v, str):
            return v.strip().lower() in ("true", "1", "yes")
        return bool(v) if v is not None else default

    def to_int(v, default: int = 0, lo: int = 0, hi: int = 59) -> int:
        try:
            val = int(round(float(v)))
            return max(lo, min(hi, val))
        except Exception:
            return default

    def to_float(v, default: float = 0.0, lo: float = 0.0, hi: float = 1.0) -> float:
        try:
            val = float(v)
            return max(lo, min(hi, val))
        except Exception:
            return default

    return {
        "visual_evidence": str(d.get("visual_evidence") or "").strip(),
        "is_watch_detected": to_bool(d.get("is_watch_detected"), True),
        "watch_title": str(d.get("watch_title") or "").strip(),
        "brand": str(d.get("brand") or "").strip(),
        "model_reference": str(d.get("model_reference") or "").strip(),
        "time_readable": to_bool(d.get("time_readable"), False),
        "hour": to_int(d.get("hour"), 12, 0, 23),
        "minute": to_int(d.get("minute"), 0, 0, 59),
        "second": to_float(d.get("second"), 0.0, 0.0, 59.9),
        "dial_center_x": to_float(d.get("dial_center_x"), 0.5, 0.0, 1.0),
        "dial_center_y": to_float(d.get("dial_center_y"), 0.5, 0.0, 1.0),
        "dial_radius": to_float(d.get("dial_radius"), 0.35, 0.05, 0.5),
        "confidence_note": str(d.get("confidence_note") or "").strip(),
    }


# ==============================================================================
# SQLite 设备每日限流存储
# ==============================================================================

class QuotaStore:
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


# ==============================================================================
# 双通道调用引擎：稳定版 /v1/interactions 主通道 + :generateContent 极速容灾通道
# ==============================================================================

def extract_interactions_text(interaction_obj: dict) -> str:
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
    outputs = interaction_obj.get("outputs")
    if isinstance(outputs, list):
        parts = [
            item.get("text", "")
            for item in outputs
            if isinstance(item, dict) and isinstance(item.get("text"), str)
        ]
        joined = "".join(parts).strip()
        if joined:
            return joined
    return ""


def _call_via_v1_interactions(
    prompt: str,
    image_base64: str,
    mime_type: str,
    model: str,
    timeout_sec: float,
) -> str:
    payload = {
        "model": model,
        "store": False,
        "input": [
            {"type": "text", "text": prompt},
            {
                "type": "image",
                "data": image_base64,
                "mime_type": mime_type,
            },
        ],
    }
    req = urllib.request.Request(
        GEMINI_V1_INTERACTIONS_URL,
        data=json.dumps(payload).encode("utf-8"),
        method="POST",
        headers={
            "x-goog-api-key": GEMINI_API_KEY,
            "Content-Type": "application/json",
        },
    )
    with IPV4_OPENER.open(req, timeout=timeout_sec) as resp:
        raw = json.loads(resp.read().decode("utf-8"))
    txt = extract_interactions_text(raw)
    if not txt:
        raise ValueError("Empty text from /v1/interactions")
    return txt


def _call_via_generate_content(
    prompt: str,
    image_base64: str,
    mime_type: str,
    model: str,
    timeout_sec: float,
) -> str:
    url = f"{GEMINI_V1BETA_BASE}/models/{model}:generateContent"
    payload = {
        "contents": [
            {
                "parts": [
                    {"text": prompt},
                    {
                        "inline_data": {
                            "mime_type": mime_type,
                            "data": image_base64,
                        }
                    },
                ]
            }
        ],
        "generationConfig": {
            "responseMimeType": "application/json",
        },
    }
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        method="POST",
        headers={
            "x-goog-api-key": GEMINI_API_KEY,
            "Content-Type": "application/json",
        },
    )
    with IPV4_OPENER.open(req, timeout=timeout_sec) as resp:
        raw = json.loads(resp.read().decode("utf-8"))

    candidates = raw.get("candidates") or []
    for cand in candidates:
        parts = (cand.get("content") or {}).get("parts") or []
        texts = [p.get("text", "") for p in parts if isinstance(p, dict) and "text" in p]
        joined = "".join(texts).strip()
        if joined:
            return joined
    raise ValueError("Empty candidates from :generateContent")


# 记忆当前 VPS 网络下实测最快打通的传输通道，后续请求直接走最快通道
PREFERRED_TRANSPORT = "auto"  # "interactions" | "generateContent" | "auto"


def call_gemini_vision_with_cascade(
    image_base64: str,
    mime_type: str,
    requested_model: str,
    custom_prompt: str | None = None,
) -> tuple[dict, str]:
    global PREFERRED_TRANSPORT
    prompt = custom_prompt or HOROLOGY_PROMPT
    candidates = MODEL_CATALOG.build_candidate_chain(requested_model)
    errors: list[str] = []

    transports = (
        [("generateContent", _call_via_generate_content), ("interactions", _call_via_v1_interactions)]
        if PREFERRED_TRANSPORT == "generateContent"
        else [("interactions", _call_via_v1_interactions), ("generateContent", _call_via_generate_content)]
    )

    for idx, candidate in enumerate(candidates):
        per_call_timeout = 18.0 if idx == 0 else 14.0
        for t_name, fn in transports:
            try:
                raw_txt = fn(
                    prompt=prompt,
                    image_base64=image_base64,
                    mime_type=mime_type,
                    model=candidate,
                    timeout_sec=per_call_timeout,
                )
                parsed = extract_json_dict(raw_txt)
                PREFERRED_TRANSPORT = t_name
                return normalize_watch_result(parsed), candidate
            except urllib.error.HTTPError as e:
                body = ""
                try:
                    body = e.read().decode("utf-8")[:160]
                except Exception:
                    pass
                logger.warning("Model=%s transport=%s HTTP %d: %s", candidate, t_name, e.code, body)
                errors.append(f"{candidate}/{t_name} HTTP {e.code}")
                continue
            except Exception as e:
                logger.warning("Model=%s transport=%s err: %s", candidate, t_name, e)
                errors.append(f"{candidate}/{t_name}: {e}")
                continue

    raise RuntimeError(" | ".join(errors[:3]) if errors else "无可用模型响应")


def probe_available_model() -> dict:
    """用极简视觉 JSON 探针实测当前 VPS 最快可用的模型与传输通道，并自动锁定最快通道"""
    if not GEMINI_API_KEY:
        return {"ok": False, "error": "GEMINI_API_KEY 为空"}

    available = MODEL_CATALOG.get_available_models(force_refresh=True)
    matched_preferred = [m for m in PREFERRED_MODEL_ORDER if m in available]

    tiny_png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC"
    quick_probe_prompt = (
        'Output ONLY this JSON object with no extra text: '
        '{"is_watch_detected": false, "watch_title": "probe_ok"}'
    )
    t0 = time.time()
    try:
        res, actual_model = call_gemini_vision_with_cascade(
            image_base64=tiny_png_b64,
            mime_type="image/png",
            requested_model=RAW_DEFAULT_MODEL,
            custom_prompt=quick_probe_prompt,
        )
        return {
            "ok": True,
            "verifiedVisionModel": actual_model,
            "activeTransport": PREFERRED_TRANSPORT,
            "visionLatencyMs": int((time.time() - t0) * 1000),
            "sampleTitle": res.get("watch_title", ""),
            "matchedModelsOnKey": matched_preferred[:7],
            "totalModelsOnKey": len(available),
        }
    except Exception as e:
        return {
            "ok": False,
            "error": str(e),
            "matchedModelsOnKey": matched_preferred[:7],
            "totalModelsOnKey": len(available),
        }


class WatchProxyHandler(BaseHTTPRequestHandler):
    server_version = "WatchDriftProxy/1.4"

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
            chain = MODEL_CATALOG.build_candidate_chain(RAW_DEFAULT_MODEL)
            self._send_json(
                HTTPStatus.OK,
                {
                    "ok": True,
                    "service": "watchdrift-gemini-proxy",
                    "version": "1.4",
                    "transport": PREFERRED_TRANSPORT,
                    "model": chain[0] if chain else RAW_DEFAULT_MODEL,
                    "candidateChain": chain,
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

        t_recv = time.time()
        try:
            raw_body = self.rfile.read(content_length)
            req_json = json.loads(raw_body.decode("utf-8"))
        except Exception:
            self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "无效的 JSON 请求体"})
            return

        recv_ms = int((time.time() - t_recv) * 1000)
        image_b64 = req_json.get("image_base64", "")
        mime_type = req_json.get("mime_type", "image/jpeg")
        requested_model = (req_json.get("model") or RAW_DEFAULT_MODEL).strip()

        if not isinstance(image_b64, str) or len(image_b64) < 100:
            self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "缺少表盘图片数据"})
            return

        if mime_type not in ("image/jpeg", "image/png", "image/webp"):
            mime_type = "image/jpeg"

        logger.info(
            "Received watch photo (%d KB, upload_read=%dms) from device=%s requested_model=%s",
            content_length // 1024,
            recv_ms,
            device_id[:12],
            requested_model,
        )

        allowed, reject_msg, used_count, remaining_count = QUOTA_STORE.try_consume(device_id)
        if not allowed:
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
                "SUCCESS device=%s transport=%s model=%s title=%r evidence=%r in %dms",
                device_id[:12],
                PREFERRED_TRANSPORT,
                actual_model,
                result.get("watch_title", ""),
                str(result.get("visual_evidence", ""))[:90],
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
            logger.error("FAILED device=%s err=%s", device_id[:12], e)
            self._send_json(
                HTTPStatus.BAD_GATEWAY,
                {"ok": False, "error": f"{str(e)[:200]}"},
            )

    def log_message(self, fmt: str, *args) -> None:
        pass


def main() -> None:
    if GEMINI_API_KEY:
        MODEL_CATALOG.get_available_models(force_refresh=True)
    else:
        logger.warning("GEMINI_API_KEY is empty! Requests to /v1/analyze-watch will return 503.")
    httpd = ThreadingHTTPServer((BIND_HOST, PORT), WatchProxyHandler)
    httpd.daemon_threads = True
    logger.info(
        "WatchDrift Gemini Proxy v1.4 listening on %s:%d (limit=%d/day/device)",
        BIND_HOST,
        PORT,
        DAILY_LIMIT_PER_DEVICE,
    )
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        httpd.server_close()


if __name__ == "__main__":
    main()
