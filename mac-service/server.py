#!/usr/bin/env python3
"""DeskDash local service.

Only owns the six todos.
Weather is fetched by the Kindle directly from Open-Meteo, so it is
intentionally not part of this service.
"""

import json
import os
import sys
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

PROJECT_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA_DIR = os.path.join(PROJECT_ROOT, "data")
TODOS_FILE = os.path.join(DATA_DIR, "todos.json")

# Local-only: in cloud deployments Nginx terminates TLS in front and proxies
# to this port. On a Mac with no reverse proxy, change back to "0.0.0.0".
HOST = "127.0.0.1"
PORT = 8787
CST = timezone(timedelta(hours=8))

DEFAULT_TODOS = [
    {"id": 1, "text": "点这里在电脑上改成你的待办", "done": False},
    {"id": 2, "text": "待办 2", "done": False},
    {"id": 3, "text": "待办 3", "done": False},
    {"id": 4, "text": "待办 4", "done": False},
    {"id": 5, "text": "待办 5", "done": False},
    {"id": 6, "text": "待办 6", "done": False},
]


def now_iso():
    return datetime.now(CST).isoformat(timespec="seconds")


def load_json(path, default):
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict) and isinstance(data.get("todos"), list):
            todos = data["todos"]
        elif isinstance(data, list):
            todos = data
        else:
            raise ValueError("unexpected shape")
        if len(todos) != 6:
            raise ValueError("expected exactly 6 todos")
        normalized = []
        for i, item in enumerate(todos, 1):
            if not isinstance(item, dict):
                raise ValueError("todo is not an object")
            normalized.append({
                "id": i,
                "text": str(item.get("text", ""))[:80],
                "done": bool(item.get("done", False)),
            })
        return {"todos": normalized, "updated_at": data.get("updated_at", "") if isinstance(data, dict) else ""}
    except (OSError, ValueError, TypeError, json.JSONDecodeError):
        return {"todos": [dict(t) for t in default], "updated_at": now_iso()}


def atomic_write(path, obj):
    os.makedirs(DATA_DIR, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def save_todos(todos):
    atomic_write(TODOS_FILE, {"todos": todos, "updated_at": now_iso()})


def ensure_files():
    os.makedirs(DATA_DIR, exist_ok=True)
    if not os.path.exists(TODOS_FILE):
        save_todos(DEFAULT_TODOS)


def state_payload():
    todos = load_json(TODOS_FILE, DEFAULT_TODOS)
    return {
        "todos": todos["todos"],
        "todos_updated_at": todos["updated_at"],
        "server_time": now_iso(),
    }


EDIT_PAGE = """<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Kindle 看板 · 待办编辑</title>
<style>
body{font-family:-apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;max-width:620px;margin:32px auto;padding:0 18px;color:#1a1a1a;line-height:1.6}
h1{font-size:20px;font-weight:500}
h2{font-size:15px;font-weight:500;margin-top:28px}
.row{display:flex;gap:10px;align-items:center;margin:8px 0}
input[type=text]{flex:1;padding:8px 10px;border:1px solid #ccc;border-radius:6px;font-size:14px}
button{padding:8px 16px;border:1px solid #1a1a1a;border-radius:6px;background:#1a1a1a;color:#fff;font-size:14px;cursor:pointer}
select{padding:8px;border:1px solid #ccc;border-radius:6px;font-size:14px}
#msg{color:#0F6E56;font-size:13px;min-height:20px}
small{color:#666}
</style></head><body>
<h1>Kindle 桌面看板</h1>
<small>改完点保存；Kindle 上的勾选会自动写回这里。天气由 Kindle 自己联网取，不经过这台电脑。</small>
<h2>六条待办</h2>
<div id="todos"></div>
<div class="row"><button onclick="saveTodos()">保存待办</button><span id="msg"></span></div>
<script>
let todos=[];
function render(){const box=document.getElementById('todos');box.innerHTML='';todos.forEach((t,i)=>{const row=document.createElement('div');row.className='row';const cb=document.createElement('input');cb.type='checkbox';cb.checked=!!t.done;cb.onchange=()=>{t.done=cb.checked};const inp=document.createElement('input');inp.type='text';inp.value=t.text||'';inp.oninput=()=>{t.text=inp.value};row.appendChild(cb);row.appendChild(inp);box.appendChild(row)})}
async function load(){const r=await fetch('api/state');const d=await r.json();todos=d.todos;render()}
function msg(s){document.getElementById('msg').textContent=s;setTimeout(()=>{document.getElementById('msg').textContent=''},2500)}
async function saveTodos(){const r=await fetch('api/todos',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({todos})});msg(r.ok?'已保存':'保存失败');await load()}
load();
</script></body></html>"""


class Handler(BaseHTTPRequestHandler):
    server_version = "DeskDash/1.0"

    def _send(self, obj, code=200, content_type="application/json; charset=utf-8"):
        if isinstance(obj, str):
            body = obj.encode("utf-8")
        else:
            body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0 or length > 65536:
                return {}
            return json.loads(self.rfile.read(length).decode("utf-8"))
        except (ValueError, UnicodeDecodeError, json.JSONDecodeError):
            return {}

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/api/state":
            self._send(state_payload())
        elif path == "/api/todos":
            self._send(load_json(TODOS_FILE, DEFAULT_TODOS))
        elif path in ("/", "/index.html"):
            self._send(EDIT_PAGE, content_type="text/html; charset=utf-8")
        elif path == "/favicon.ico":
            self.send_response(204)
            self.end_headers()
        else:
            self._send({"error": "not found"}, code=404)

    def do_POST(self):
        path = urlparse(self.path).path
        body = self._body()
        if path == "/api/todos":
            current = load_json(TODOS_FILE, DEFAULT_TODOS)["todos"]
            incoming = body.get("todos")
            if isinstance(incoming, list) and len(incoming) == 6:
                current = [
                    {
                        "id": i + 1,
                        "text": str(item.get("text", current[i]["text"]))[:80]
                        if isinstance(item, dict) else current[i]["text"],
                        "done": bool(item.get("done", current[i]["done"]))
                        if isinstance(item, dict) else current[i]["done"],
                    }
                    for i, item in enumerate(incoming)
                ]
            elif "id" in body and "done" in body:
                try:
                    idx = int(body["id"]) - 1
                    if 0 <= idx < 6:
                        current[idx]["done"] = bool(body["done"])
                except (ValueError, TypeError):
                    pass
            elif "id" in body and "text" in body:
                try:
                    idx = int(body["id"]) - 1
                    if 0 <= idx < 6:
                        current[idx]["text"] = str(body["text"])[:80]
                except (ValueError, TypeError):
                    pass
            else:
                self._send({"error": "bad payload"}, code=400)
                return
            save_todos(current)
            self._send({"ok": True, "todos": current})
        else:
            self._send({"error": "not found"}, code=404)

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (datetime.now(CST).strftime("%H:%M:%S"), fmt % args))


def main():
    ensure_files()
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print("DeskDash service on http://%s:%d  (data: %s)" % (HOST, PORT, DATA_DIR), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
