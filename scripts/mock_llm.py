#!/usr/bin/env python3
"""Offline OpenAI-compatible mock for lib/llm. Never logs headers or keys."""
import argparse, json, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True
    def log_message(self, *args):
        pass
    def do_POST(self):
        path = self.path.rstrip("/")
        n = int(self.headers.get("Content-Length", "0") or 0)
        body = b""
        if n:
            try: body = self.rfile.read(n)
            except Exception: pass
        prompt = ""
        try:
            prompt = json.dumps(json.loads(body.decode() or "{}"), ensure_ascii=False)
        except Exception:
            pass
        if path.endswith("/slow/chat/completions"):
            time.sleep(5)
        if path.endswith("/401/chat/completions"):
            return self.send(401, {"error": {"message": "unauthorized"}})
        if path.endswith("/429/chat/completions"):
            return self.send(429, {"error": {"message": "rate limited"}})
        if path.endswith("/500/chat/completions"):
            return self.send(500, {"error": {"message": "server error"}})
        if path.endswith("/json/chat/completions") or ("category" in prompt or "工单摘要" in prompt):
            content = json.dumps({"category":"退款","issue":"退款未到账","actions_done":"已核实订单","follow_up":"提交财务复核","urgency":"high"}, ensure_ascii=False)
        else:
            content = "请先确认订单状态,再向客户说明退款时效,并给出下一步时间点。"
        self.send(200, {"id":"mock","choices":[{"message":{"role":"assistant","content":content}}]})
    def send(self, status, obj):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=0)
    a = ap.parse_args()
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), Handler)
    print(srv.server_address[1], flush=True)
    srv.serve_forever()
