#!/usr/bin/env python3
"""dbx-ohos · AI 通路的冒烟夹具（OpenAI 兼容 mock）

为什么需要它：AI 功能在鸿蒙版上没有任何 feature 门、随包无条件编译，但**「编进去了」
不等于「发得出请求」** —— 真正要验的是 reqwest + rustls 在这台设备上能不能出网、
能不能解析 SSE、dbx 自己的事件中继对不对。这些都不需要真的 API key。

用法（两步，第二个终端里跑）：

    python3 tools/mock-ai.py                    # 默认 127.0.0.1:18999
    # 然后把 dbx 的 AI provider 指过来：
    #   provider  = openai-compatible
    #   endpoint  = http://127.0.0.1:18999/v1
    #   model     = mock-1   （或 mock-2）
    #   apiKey    = 随便填，mock 不校验
    # 判据见 docs/OHOS-CHANGES.md §15.15

它记录每一笔请求到 `.tmp/mock-ai.log`（含完整请求体），所以「dbx 到底发了什么」
可以直接对账 —— 这比看 UI 猜要可靠。

支持：
    GET  /v1/models            -> 两个模型
    POST /v1/chat/completions  -> 非流式；`"stream": true` 时走 SSE，
                                  分片 "pong"/"-from"/"-mock"/"-ohos" 后发 finish_reason=stop

局限（别当真实 provider 用）：不校验鉴权、不实现 tools/多模态、不模拟限流与错误码。
要测错误路径请自己改 `do_POST` 里的返回。

端口可用环境变量覆盖：MOCK_AI_PORT=19000 python3 tools/mock-ai.py
"""
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOG = os.path.join(ROOT, ".tmp", "mock-ai.log")
PORT = int(os.environ.get("MOCK_AI_PORT", "18999"))
REPLY = "pong-from-mock-ohos"


def log(kind, payload):
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    with open(LOG, "a", encoding="utf-8") as f:
        f.write(f"[{time.strftime('%H:%M:%S')}] {kind} {payload}\n")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        # 默认会往 stderr 打访问日志，这里静音，改由 log() 落盘
        pass

    def _json(self, obj, code=200):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        log("GET", self.path)
        if self.path.rstrip("/").endswith("/models"):
            self._json({"object": "list", "data": [
                {"id": "mock-1", "object": "model", "owned_by": "mock"},
                {"id": "mock-2", "object": "model", "owned_by": "mock"},
            ]})
        else:
            self._json({"error": "not found", "path": self.path}, 404)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b"{}"
        try:
            req = json.loads(raw)
        except Exception:
            req = {"_raw": raw.decode("utf-8", "replace")[:2000]}
        log("POST " + self.path, json.dumps(req, ensure_ascii=False)[:4000])

        if not self.path.rstrip("/").endswith("/chat/completions"):
            self._json({"error": "not found", "path": self.path}, 404)
            return

        model = req.get("model") or "mock-1"
        if not req.get("stream"):
            self._json({
                "id": "chatcmpl-mock",
                "object": "chat.completion",
                "created": int(time.time()),
                "model": model,
                "choices": [{
                    "index": 0,
                    "message": {"role": "assistant", "content": REPLY},
                    "finish_reason": "stop",
                }],
                "usage": {"prompt_tokens": 9, "completion_tokens": 4, "total_tokens": 13},
            })
            return

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()

        def emit(obj):
            self.wfile.write(b"data: " + json.dumps(obj, ensure_ascii=False).encode() + b"\n\n")
            self.wfile.flush()

        base = {"id": "chatcmpl-mock", "object": "chat.completion.chunk",
                "created": int(time.time()), "model": model}
        for piece in ["pong", "-from", "-mock", "-ohos"]:
            emit({**base, "choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
            time.sleep(0.02)
        emit({**base, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()
        self.close_connection = True


if __name__ == "__main__":
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    open(LOG, "w").close()
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"mock-ai listening on 127.0.0.1:{PORT}  (log -> {LOG})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        sys.exit(0)
