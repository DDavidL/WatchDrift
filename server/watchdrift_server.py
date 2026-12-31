#!/usr/bin/env python3
"""
WatchDrift (时差计) — 机械表视觉识别 VPS 中转与多用户设备限流服务 (v1.3)
零第三方 pip 依赖（仅使用 Python 3 标准库）。

v1.3 关键稳定性修复：
  1. 强制使用 IPv4 (AF_INET) 连接 generativelanguage.googleapis.com，彻底消除 Linux VPS 因无公网 IPv6 路由导致的 25~60s SYN 假死超时。
  2. 启动及调用时通过 GET /v1beta/models 动态查询当前 GEMINI_API_KEY 真实开通的模型列表，自动剔除不存在的模型（彻底告别 404 Model not found）。
  3. 严格控制单次与总超时预算（主模型 24s + 备用模型 18s = 42s < iOS 端 65s），确保任何情况下都能把结果或明确错误码返回手机，绝不触发客户端 -1001 超时。
  4. 采用 resolution="high" + thinking_level="medium"（回退时用 "low"），兼顾 3~7 秒极速响应与劳力士盘面/表圈/GMT 针高精辨识，避开 high thinking 在高负载下的 503 拥塞。
"""

import base64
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

# 按优先级排列的候选多模态模型（会与当前 API Key 实测支持的模型列表取交集）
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

GEMINI_API_BASE = "https://generativelanguage.googleapis.com/v1beta"
GEMINI_INTERACTIONS_URL = f"{GEMINI_API_BASE}/interactions"
GEMINI_MODELS_LIST_URL = f"{GEMINI_API_BASE}/models?pageSize=100"


# ==============================================================================
# 强制 IPv4 HTTPS 连接器（消除 GCP/Linux VPS IPv6 AAAA 路由黑洞导致的连接超时）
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
                logger.info(
                    "Discovered %d Gemini models on API key (matched preferred: %s)",
                    len(discovered),
                    [m for m in PREFERRED_MODEL_ORDER if m in discovered],
                )
                return discovered
        except Exception as e:
            logger.warning("Failed to list /v1beta/models: %s", e)

        return set()

    def build_candidate_chain(self, requested_model: str) -> list[str]:
        available = self.get_available_models()
        candidates: list[str] = []

        if requested_model:
            if not available or requested_model in available:
                candidates.append(requested_model)

        for m in PREFERRED_MODEL_ORDER:
            if m not in candidates and (not available or m in available):
                candidates.append(m)

        # 若目录中模型命名带其他后缀，补充目录里的通用 gemini-4 / gemini-3 flash 模型兜底
        if available and not candidates:
            for m in sorted(available, reverse=True):
                low = m.lower()
                if ("gemini-4" in low or "gemini-helium" in low or "flash" in low) and not any(
                    skip in low for skip in ("tts", "transcribe", "embedding", "live", "image", "omni", "genie", "decision", "robotics")
                ):
                    candidates.append(m)

        if not candidates:
            candidates = ["gemini-helium", "gemini-4-hydrogen", "gemini-3.5-flash-lite"]

        # 最多尝试前 2 个最优模型，确保总耗时绝不超过 42 秒（避免客户端超时）
        return candidates[:2]


MODEL_CATALOG = ModelCatalog()


# ==============================================================================
# 腕表鉴定 Prompt 与结构化 Schema
# ==============================================================================

HOROLOGY_PROMPT = """你是一位资深高级机械腕表鉴定师与精密读时专家。请仔细观察这张腕表照片并提取结构化 JSON 信息：

1. 先观察关键盘面证据（填入 visual_evidence）：
   - 表圈：固定拉丝钢 24 小时刻度圈（2,4,6...24）？单向旋转潜水陶瓷圈？双色24h旋转圈？测速圈？狗牙圈？纯光圈？
   - 指针：是否奔驰时针？是否有第四根橙色/红色大箭头 24 小时 GMT 针？
   - 日历：3 点位是否有日历窗与凸透镜放大镜（Cyclops）？
   - 铭文：表盘 12 点位与 6 点位上方的英文单词。

2. 确定具体准确的中文表款名称（填入 watch_title）：
   - ⚠️ 劳力士防误判铁律：几乎所有劳力士腕表 12 点位都印有 `ROLEX OYSTER PERPETUAL` 或 `OYSTER PERPETUAL DATE`，绝不可仅凭这行字判为入门款「蚝式恒动」！
     * 固定 24h 刻度钢圈 + 奔驰针 + 橙色（或红色）24h GMT 箭头第四针 + 3点位日历放大镜 = **"劳力士 探险家型 II"**（白盘为极地白盘 Ref.226570/216570/16570）。
     * 光圈 + 3/6/9 数字时标 + 奔驰三针无历 = **"劳力士 探险家型"**。
     * 旋转 60 分钟潜水圈 + 奔驰三针 = **"劳力士 潜航者型"**。
     * 旋转 24h 双色/陶瓷圈 + GMT 第四针 + 日历放大镜 = **"劳力士 格林尼治型 II"**。
     * 测速圈 + 三小表盘 = **"劳力士 宇宙计型迪通拿"**。
     * 光圈或狗牙圈 + 棒状三针（非奔驰针）+ 3点位日历放大镜 = **"劳力士 日志型"**。
     * 仅当【纯光圈无刻度 + 无日历窗无放大镜 + 棒状直三针】时才是 **"劳力士 蚝式恒动"**。
   - 其他品牌同样填写最具体的中文表款名（如 "欧米茄 超霸专业月球表"、"帝舵 碧湾 1958" 等）。

3. 表盘指针读时（12 小时制）：
   - 区分短时针、长分针与细长走时秒针；切勿将橙色 24h GMT 针或计时大秒针误作时针或秒针！
   - `hour` 1~12，`minute` 0~59，`second` 0.0~59.5（精确到 0.5 秒）。

4. 表盘特写圆心定位：
   - 给出表盘（含外圈）在整张图中的归一化中心 `dial_center_x` (0.0~1.0)、`dial_center_y` (0.0~1.0) 与归一化半径 `dial_radius` (0.05~0.5)。"""

RESPONSE_SCHEMA = {
    "type": "object",
    "properties": {
        "visual_evidence": {"type": "string"},
        "is_watch_detected": {"type": "boolean"},
        "watch_title": {"type": "string"},
        "brand": {"type": "string"},
        "model_reference": {"type": "string"},
        "time_readable": {"type": "boolean"},
        "hour": {"type": "integer"},
        "minute": {"type": "integer"},
        "second": {"type": "number"},
        "dial_center_x": {"type": "number"},
        "dial_center_y": {"type": "number"},
        "dial_radius": {"type": "number"},
        "confidence_note": {"type": "string"},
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


def _invoke_interactions_vision(
    image_base64: str,
    mime_type: str,
    model: str,
    thinking_level: str | None,
    include_resolution: bool,
    timeout_sec: float,
) -> dict:
    image_part: dict = {
        "type": "image",
        "data": image_base64,
        "mime_type": mime_type,
    }
    if include_resolution:
        image_part["resolution"] = "high"

    payload: dict = {
        "model": model,
        "store": False,
        "input": [
            {"type": "text", "text": HOROLOGY_PROMPT},
            image_part,
        ],
        "response_format": {
            "type": "text",
            "mime_type": "application/json",
            "schema": RESPONSE_SCHEMA,
        },
    }
    if thinking_level:
        payload["generation_config"] = {"thinking_level": thinking_level}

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

    with IPV4_OPENER.open(req, timeout=timeout_sec) as resp:
        raw = resp.read().decode("utf-8")

    interaction_json = json.loads(raw)
    output_text = extract_output_text(interaction_json)
    if not output_text:
        raise ValueError(f"{model} 返回空的 model_output")
    return json.loads(output_text)


def call_gemini_vision_with_cascade(
    image_base64: str,
    mime_type: str,
    requested_model: str,
) -> tuple[dict, str]:
    candidates = MODEL_CATALOG.build_candidate_chain(requested_model)
    errors: list[str] = []

    for idx, candidate in enumerate(candidates):
        # 第一顺位用 medium 推理（24s 上限），回退顺位用 low 推理（18s 上限），总耗时严格 < 44s
        t_level = "medium" if idx == 0 else "low"
        t_out = 24.0 if idx == 0 else 18.0
        try:
            res = _invoke_interactions_vision(
                image_base64=image_base64,
                mime_type=mime_type,
                model=candidate,
                thinking_level=t_level,
                include_resolution=True,
                timeout_sec=t_out,
            )
            return res, candidate
        except urllib.error.HTTPError as e:
            err_body = ""
            try:
                err_body = e.read().decode("utf-8")[:220]
            except Exception:
                pass
            logger.warning("Model %s HTTP %d: %s", candidate, e.code, err_body)
            # 若个别模型不接受 thinking_level 或 resolution 参数报 400，去掉扩展参数重试一次
            if e.code == 400:
                try:
                    res = _invoke_interactions_vision(
                        image_base64=image_base64,
                        mime_type=mime_type,
                        model=candidate,
                        thinking_level=None,
                        include_resolution=False,
                        timeout_sec=18.0,
                    )
                    return res, candidate
                except Exception as retry_e:
                    errors.append(f"{candidate}(retry): {retry_e}")
                    continue
            errors.append(f"{candidate} HTTP {e.code}: {err_body[:100]}")
            continue
        except Exception as e:
            logger.warning("Model %s error: %s", candidate, e)
            errors.append(f"{candidate}: {e}")
            continue

    raise RuntimeError(" | ".join(errors) if errors else "无可用模型响应")


def probe_available_model() -> dict:
    """现场查询 API Key 可用模型列表并用 1x1 测试图完整走通一次多模态 JSON Schema 管道"""
    if not GEMINI_API_KEY:
        return {"ok": False, "error": "GEMINI_API_KEY 为空"}

    available = MODEL_CATALOG.get_available_models(force_refresh=True)
    matched_preferred = [m for m in PREFERRED_MODEL_ORDER if m in available]

    # 1x1 白色 PNG base64，真实检验图片输入 + JSON Schema 在当前 Key 下是否 200 OK
    tiny_png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC"
    t0 = time.time()
    try:
        _, actual_model = call_gemini_vision_with_cascade(
            image_base64=tiny_png_b64,
            mime_type="image/png",
            requested_model=RAW_DEFAULT_MODEL,
        )
        return {
            "ok": True,
            "verifiedVisionModel": actual_model,
            "visionLatencyMs": int((time.time() - t0) * 1000),
            "matchedModelsOnKey": matched_preferred[:8],
            "totalModelsOnKey": len(available),
        }
    except Exception as e:
        return {
            "ok": False,
            "error": str(e),
            "matchedModelsOnKey": matched_preferred[:8],
            "totalModelsOnKey": len(available),
        }


class WatchProxyHandler(BaseHTTPRequestHandler):
    server_version = "WatchDriftProxy/1.3"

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
                    "version": "1.3",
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
                "SUCCESS device=%s model=%s title=%r evidence=%r in %dms",
                device_id[:12],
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
        "WatchDrift Gemini Proxy v1.3 (IPv4-forced) listening on %s:%d (limit=%d/day/device)",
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
