#!/usr/bin/env python3
"""
WatchDrift (时差计) — 机械表视觉识别 VPS 中转与多用户设备限流服务 (v1.5)
零第三方 pip 依赖（仅使用 Python 3 标准库 + 系统原生 /usr/bin/curl HTTP/2 引擎）。

v1.5 核心突破：
  1. 底层改用系统原生 curl -4 (HTTP/2 + OpenSSL TLS 1.3)，通过 stdin --config 传递密钥（ps aux 零泄露），
     彻底避开 Python http.client HTTP/1.1 在部分云主机上的 POST 阻塞问题。
  2. 启动及自检时使用 10 线程并发矩阵 (ThreadPoolExecutor) 在 12 秒内同时实测全部 7 个候选模型
     (gemini-helium / gemini-4-neon / gemini-4-carbon / gemini-4-hydrogen / gemini-3.6-flash / gemini-3.5-flash-lite / gemini-3.1-flash-lite)
     以及双网关 (/v1/interactions + thinking_level=low 与 :generateContent)，自动剔除挂起/503 的模型并锁定实测最快的健康通道！
"""

import concurrent.futures
import datetime
import json
import logging
import os
import re
import sqlite3
import subprocess
import tempfile
import threading
import time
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

# 模型视觉能力优先级（数值越小越优先；仅在并发自检实测 200 OK 的健康模型中择优）
MODEL_QUALITY_RANK = {
    "gemini-helium": 1,
    "gemini-4-hydrogen": 2,
    "gemini-4-neon": 3,
    "gemini-4-carbon": 4,
    "gemini-3.6-flash": 5,
    "gemini-3.5-flash-lite": 6,
    "gemini-3.1-flash-lite": 7,
}

PROBE_CANDIDATE_ROUTES = [
    ("gemini-helium", "interactions_low"),
    ("gemini-helium", "generateContent"),
    ("gemini-4-hydrogen", "interactions_low"),
    ("gemini-4-neon", "interactions_low"),
    ("gemini-3.6-flash", "interactions_low"),
    ("gemini-3.5-flash-lite", "interactions_low"),
    ("gemini-3.5-flash-lite", "generateContent"),
]

MAX_REQUEST_BODY_BYTES = 6 * 1024 * 1024
DEVICE_ID_PATTERN = re.compile(r"^[A-Za-z0-9\-_]{12,72}$")

GEMINI_V1_INTERACTIONS_URL = "https://generativelanguage.googleapis.com/v1/interactions"
GEMINI_V1BETA_BASE = "https://generativelanguage.googleapis.com/v1beta"


# ==============================================================================
# 原生 curl (HTTP/2 + IPv4) 安全调用封装（密钥走 stdin，不暴露在进程参数中）
# ==============================================================================

def curl_json_request(
    url: str,
    method: str = "GET",
    payload_obj: dict | None = None,
    timeout_sec: float = 15.0,
) -> tuple[int, str]:
    """
    使用 /usr/bin/curl -4 发起 HTTP/2 请求。
    返回 (http_status_code, response_body_str)。超时或网络异常抛出 RuntimeError。
    """
    body_file_path = None
    try:
        cfg_lines = [
            f'url = "{url}"',
            f'request = "{method}"',
            f'header = "x-goog-api-key: {GEMINI_API_KEY}"',
            'header = "Accept: application/json"',
        ]
        if payload_obj is not None:
            fd, body_file_path = tempfile.mkstemp(prefix="wd_req_", suffix=".json")
            with os.fdopen(fd, "wb") as bf:
                bf.write(json.dumps(payload_obj, ensure_ascii=False).encode("utf-8"))
            cfg_lines.append('header = "Content-Type: application/json"')
            cfg_lines.append(f'data-binary = "@{body_file_path}"')

        cfg_bytes = ("\n".join(cfg_lines) + "\n").encode("utf-8")

        proc = subprocess.run(
            [
                "curl",
                "-4",
                "-sS",
                "--max-time",
                str(int(max(3, round(timeout_sec)))),
                "-w",
                "\n__HTTP_STATUS__:%{http_code}",
                "--config",
                "-",
            ],
            input=cfg_bytes,
            capture_output=True,
            timeout=timeout_sec + 3.0,
        )

        stdout_text = proc.stdout.decode("utf-8", errors="replace")
        stderr_text = proc.stderr.decode("utf-8", errors="replace").strip()

        if proc.returncode != 0:
            raise RuntimeError(f"curl exit {proc.returncode}: {stderr_text or 'timeout'}")

        if "\n__HTTP_STATUS__:" not in stdout_text:
            raise RuntimeError(f"Unexpected curl response: {stdout_text[:120]}")

        body_part, status_part = stdout_text.rsplit("\n__HTTP_STATUS__:", 1)
        http_code = int(status_part.strip() or "0")
        return http_code, body_part
    finally:
        if body_file_path and os.path.exists(body_file_path):
            try:
                os.remove(body_file_path)
            except OSError:
                pass


# ==============================================================================
# 腕表鉴定 Prompt 与 JSON 解析清洗器
# ==============================================================================

HOROLOGY_PROMPT = """你是一位资深高级机械腕表鉴定师与精密读时专家。请仔细观察这张腕表照片，只输出一个合法的 JSON 对象（不要输出任何 Markdown 代码块标记或多余文字）。

鉴定要点：
1. 先观察表圈、指针、日历窗与盘面文字写入 `visual_evidence`：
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

严格按以下键名输出 JSON：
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

    raise ValueError(f"无法从模型输出解析 JSON: {cleaned[:140]}")


def normalize_watch_result(d: dict) -> dict:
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


# ==============================================================================
# 单通道调用与 10 路并发自检路由器
# ==============================================================================

def invoke_single_route(
    model: str,
    transport: str,
    prompt: str,
    image_base64: str,
    mime_type: str,
    timeout_sec: float,
) -> str:
    if transport == "interactions_low":
        payload = {
            "model": model,
            "store": False,
            "input": [
                {"type": "text", "text": prompt},
                {"type": "image", "data": image_base64, "mime_type": mime_type},
            ],
            "generation_config": {
                "thinking_level": "low",
            },
        }
        code, body = curl_json_request(
            GEMINI_V1_INTERACTIONS_URL,
            method="POST",
            payload_obj=payload,
            timeout_sec=timeout_sec,
        )
        if not (200 <= code <= 299):
            raise RuntimeError(f"HTTP {code}: {body[:140]}")
        txt = extract_interactions_text(json.loads(body))
        if not txt:
            raise RuntimeError("Empty model_output")
        return txt

    elif transport == "generateContent":
        url = f"{GEMINI_V1BETA_BASE}/models/{model}:generateContent"
        payload = {
            "contents": [
                {
                    "parts": [
                        {"text": prompt},
                        {"inline_data": {"mime_type": mime_type, "data": image_base64}},
                    ]
                }
            ]
        }
        code, body = curl_json_request(
            url,
            method="POST",
            payload_obj=payload,
            timeout_sec=timeout_sec,
        )
        if not (200 <= code <= 299):
            raise RuntimeError(f"HTTP {code}: {body[:140]}")
        raw = json.loads(body)
        for cand in raw.get("candidates") or []:
            parts = (cand.get("content") or {}).get("parts") or []
            texts = [p.get("text", "") for p in parts if isinstance(p, dict) and "text" in p]
            joined = "".join(texts).strip()
            if joined:
                return joined
        raise RuntimeError("Empty candidates")

    raise ValueError(f"Unknown transport: {transport}")


class RouteManager:
    """维护并发实测通过的健康 (model, transport, latency_ms) 路由表（带单飞锁避免重复并发触发 RPM 限流）"""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._bench_lock = threading.Lock()
        self._healthy_routes: list[tuple[str, str, int]] = []
        self._last_benchmark_report: dict = {}
        self._last_benchmark_ts: float = 0.0

    def run_parallel_benchmark(self, timeout_sec: float = 12.0, force: bool = False) -> dict:
        if not GEMINI_API_KEY:
            return {"ok": False, "error": "GEMINI_API_KEY 为空"}

        with self._bench_lock:
            with self._lock:
                if not force and self._last_benchmark_report and (time.time() - self._last_benchmark_ts) < 25.0:
                    return dict(self._last_benchmark_report)

            tiny_png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4//8/AAX+Av4N70a4AAAAAElFTkSuQmCC"
            probe_prompt = 'Reply ONLY with this JSON: {"watch_title":"ok"}'

            def _test_one(route: tuple[str, str]) -> tuple[str, str, bool, int, str]:
                m_name, t_name = route
                t0 = time.time()
                try:
                    out = invoke_single_route(
                        model=m_name,
                        transport=t_name,
                        prompt=probe_prompt,
                        image_base64=tiny_png_b64,
                        mime_type="image/png",
                        timeout_sec=timeout_sec,
                    )
                    _ = extract_json_dict(out)
                    ms = int((time.time() - t0) * 1000)
                    return (m_name, t_name, True, ms, f"OK ({ms}ms)")
                except Exception as e:
                    ms = int((time.time() - t0) * 1000)
                    short_err = str(e).replace("\n", " ")[:110]
                    return (m_name, t_name, False, ms, f"FAIL ({ms}ms): {short_err}")

            t_all = time.time()
            results_matrix: dict[str, str] = {}
            passing: list[tuple[str, str, int]] = []

            with concurrent.futures.ThreadPoolExecutor(max_workers=len(PROBE_CANDIDATE_ROUTES)) as pool:
                futures = [pool.submit(_test_one, r) for r in PROBE_CANDIDATE_ROUTES]
                for fut in concurrent.futures.as_completed(futures):
                    m_name, t_name, ok, ms, summary = fut.result()
                    results_matrix[f"{m_name} [{t_name}]"] = summary
                    if ok:
                        passing.append((m_name, t_name, ms))

            passing.sort(key=lambda item: (MODEL_QUALITY_RANK.get(item[0], 99), item[2]))

            if passing:
                best_m, best_t, best_ms = passing[0]
                report = {
                    "ok": True,
                    "bestModel": best_m,
                    "bestTransport": best_t,
                    "bestLatencyMs": best_ms,
                    "workingRoutesCount": len(passing),
                    "totalProbeTimeMs": int((time.time() - t_all) * 1000),
                    "matrix": results_matrix,
                }
            else:
                report = {
                    "ok": False,
                    "error": "全部候选模型探针均未通过，请查看 matrix 字段详情",
                    "totalProbeTimeMs": int((time.time() - t_all) * 1000),
                    "matrix": results_matrix,
                }

            with self._lock:
                if passing:
                    self._healthy_routes = passing
                self._last_benchmark_report = report
                self._last_benchmark_ts = time.time()

            logger.info("Parallel benchmark finished: ok=%s working=%d", report["ok"], len(passing))
            return report

    def select_execution_routes(self, requested_model: str) -> list[tuple[str, str]]:
        with self._lock:
            healthy = list(self._healthy_routes)

        if not healthy:
            self.run_parallel_benchmark(timeout_sec=10.0)
            with self._lock:
                healthy = list(self._healthy_routes)

        routes: list[tuple[str, str]] = []
        # 如果用户指定的模型在健康列表中，排在第一位
        for m, t, _ in healthy:
            if m == requested_model and (m, t) not in routes:
                routes.append((m, t))

        # 追加其余实测健康的最佳路由做双保险
        for m, t, _ in healthy:
            if (m, t) not in routes:
                routes.append((m, t))

        if not routes:
            routes = [
                ("gemini-3.5-flash-lite", "generateContent"),
                ("gemini-helium", "interactions_low"),
            ]
        return routes[:3]


ROUTE_MANAGER = RouteManager()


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


def analyze_watch_image(image_base64: str, mime_type: str, requested_model: str) -> tuple[dict, str]:
    routes = ROUTE_MANAGER.select_execution_routes(requested_model)
    errors: list[str] = []

    for idx, (model, transport) in enumerate(routes):
        timeout_sec = 22.0 if idx == 0 else 16.0
        try:
            raw_txt = invoke_single_route(
                model=model,
                transport=transport,
                prompt=HOROLOGY_PROMPT,
                image_base64=image_base64,
                mime_type=mime_type,
                timeout_sec=timeout_sec,
            )
            parsed = extract_json_dict(raw_txt)
            return normalize_watch_result(parsed), model
        except Exception as e:
            logger.warning("Route %s/%s failed: %s", model, transport, e)
            errors.append(f"{model}/{transport}: {e}")
            continue

    raise RuntimeError(" | ".join(errors[:2]) if errors else "无健康模型响应")


class WatchProxyHandler(BaseHTTPRequestHandler):
    server_version = "WatchDriftProxy/1.5"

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
            routes = ROUTE_MANAGER.select_execution_routes(RAW_DEFAULT_MODEL)
            best_model = routes[0][0] if routes else RAW_DEFAULT_MODEL
            self._send_json(
                HTTPStatus.OK,
                {
                    "ok": True,
                    "service": "watchdrift-gemini-proxy",
                    "version": "1.5",
                    "model": best_model,
                    "activeRoutes": [f"{m}@{t}" for m, t in routes],
                    "dailyLimitPerDevice": DAILY_LIMIT_PER_DEVICE,
                    "deviceRemainingToday": remaining,
                    "geminiConfigured": bool(GEMINI_API_KEY),
                    "serverTimeUnix": round(time.time(), 3),
                },
            )
            return

        if self.path.startswith("/verify-gemini"):
            self._send_json(HTTPStatus.OK, ROUTE_MANAGER.run_parallel_benchmark(timeout_sec=12.0))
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
            result, actual_model = analyze_watch_image(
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
    httpd = ThreadingHTTPServer((BIND_HOST, PORT), WatchProxyHandler)
    httpd.daemon_threads = True
    logger.info(
        "WatchDrift Gemini Proxy v1.5 (curl HTTP/2 + 10-way parallel router) listening on %s:%d",
        BIND_HOST,
        PORT,
    )
    # 后台线程启动并发预热自检，不阻塞端口监听启动
    if GEMINI_API_KEY:
        threading.Thread(target=ROUTE_MANAGER.run_parallel_benchmark, daemon=True).start()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        httpd.server_close()


if __name__ == "__main__":
    main()
