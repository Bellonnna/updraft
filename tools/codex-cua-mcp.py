#!/usr/bin/env python3 -I
"""Expose Codex's built-in computer-use tools as a stdio MCP server (test harness).

Spawns the signed `codex app-server` that ships inside ChatGPT.app, starts an
ephemeral thread, and forwards MCP `tools/call` to `mcpServer/tool/call`. No
model turn runs, so no Codex tokens are spent.

Per-app approval requests (elicitations) are shown to the user as a native
dialog (拒绝 / 仅这次 / 始终允许 when Codex offers persistence). This script
never approves anything by itself; no answer within 120 s counts as decline.

Timings go to ~/Library/Logs/Updraft/codex-cua-mcp.log (one line per call).
Usage: codex-cua-mcp.py            # MCP server on stdio
       codex-cua-mcp.py --probe    # print the tool list and exit
"""
import atexit, json, os, signal, subprocess, sys, threading, time, queue

CODEX = os.environ.get("CODEX_BIN",
    "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
SERVER = "computer-use"
LOG = os.path.expanduser("~/Library/Logs/Updraft/codex-cua-mcp.log")


def log(msg):
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    fd = os.open(LOG, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    with os.fdopen(fd, "a") as f:
        f.write(time.strftime("%H:%M:%S ") + msg + "\n")


def ask_user(text, allow_always=False):
    """Native dialog. Returns "always", "once" or None (declined / no answer within 120 s)."""
    buttons = '{"拒绝", "仅这次", "始终允许"}' if allow_always else '{"拒绝", "仅这次"}'
    script = ('activate\n'
              'display dialog item 1 of argv with title "Codex 电脑操作请求授权" '
              f'buttons {buttons} default button "拒绝" giving up after 120\n'
              'return button returned of result')
    try:
        out = subprocess.run(["osascript", "-e", "on run argv", "-e", script, "-e", "end run", text],
                             capture_output=True, text=True, timeout=130).stdout.strip()
    except Exception:
        return None
    return {"始终允许": "always", "仅这次": "once"}.get(out)


class AppServer:
    def __init__(self):
        # Own process group: on exit we take down app-server *and* the SkyComputerUseClient it spawns,
        # so no Codex virtual cursor or computer-use session outlives this bridge.
        self.p = subprocess.Popen([CODEX, "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True, bufsize=1, start_new_session=True)
        atexit.register(self.shutdown)
        for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            signal.signal(sig, lambda *_: sys.exit(0))
        self.next_id = 1
        self.pending = {}
        self.lock = threading.Lock()
        threading.Thread(target=self._reader, daemon=True).start()

    def shutdown(self):
        if self.p.poll() is not None:
            return
        try:
            self.p.stdin.close()
            self.p.wait(timeout=1.5)
        except Exception:
            pass
        if self.p.poll() is None:
            try:
                os.killpg(self.p.pid, signal.SIGTERM)
                self.p.wait(timeout=1.5)
            except Exception:
                try:
                    os.killpg(self.p.pid, signal.SIGKILL)
                except Exception:
                    pass
        log("shutdown: app-server and its computer-use client stopped")

    def _send(self, obj):
        with self.lock:
            self.p.stdin.write(json.dumps(obj, ensure_ascii=False) + "\n")
            self.p.stdin.flush()

    def request(self, method, params, timeout=120):
        with self.lock:
            rid = self.next_id; self.next_id += 1
            q = queue.Queue(1); self.pending[rid] = q
        self._send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        msg = q.get(timeout=timeout)
        if "error" in msg:
            raise RuntimeError(json.dumps(msg["error"], ensure_ascii=False))
        return msg.get("result")

    def notify(self, method, params=None):
        self._send({"jsonrpc": "2.0", "method": method, **({"params": params} if params is not None else {})})

    def _reader(self):
        for line in self.p.stdout:
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if "id" in msg and "method" in msg:          # server -> client request
                threading.Thread(target=self._answer, args=(msg,), daemon=True).start()
            elif "id" in msg:
                q = self.pending.pop(msg["id"], None)
                if q: q.put(msg)

    def _answer(self, msg):
        m, p = msg["method"], msg.get("params") or {}
        if m == "mcpServer/elicitation/request":
            text = f'{p.get("serverName", "computer-use")}：{p.get("message") or json.dumps(p, ensure_ascii=False)[:400]}'
            log("elicitation params " + json.dumps(p, ensure_ascii=False)[:1500])
            persist = ((p.get("_meta") or {}).get("persist")) or []
            choice = ask_user(text, allow_always="always" in persist)
            log(f"elicitation user={choice or 'decline'} {text[:120]}")
            result = {"action": "accept" if choice else "decline", "content": {} if choice else None,
                      "_meta": {"persist": "always"} if choice == "always" else None}
        else:
            log(f"declined server request {m}")
            result = {"decision": "decline"}
        self._send({"jsonrpc": "2.0", "id": msg["id"], "result": result})


def boot():
    s = AppServer()
    s.request("initialize", {"clientInfo": {"name": "updraft-codex-cua-bridge", "version": "0.1"}})
    s.notify("initialized")
    t = s.request("thread/start", {"ephemeral": True, "cwd": os.environ.get("TMPDIR", "/tmp"),
                                   "approvalPolicy": os.environ.get("CODEX_CUA_APPROVAL", "on-request"), "sandbox": "read-only"})
    thread_id = (t.get("thread") or {}).get("id") or t.get("threadId")
    tools = []
    for _ in range(40):                                   # computer-use starts asynchronously
        st = s.request("mcpServerStatus/list", {"threadId": thread_id, "serverName": SERVER})
        for srv in st.get("data", []):
            if srv.get("name") == SERVER and srv.get("tools"):
                raw = srv["tools"]
                tools = list(raw.values()) if isinstance(raw, dict) else raw
        if tools:
            break
        time.sleep(0.25)
    return s, thread_id, tools


def main():
    t0 = time.perf_counter()
    srv, thread_id, tools = boot()
    log(f"boot {int((time.perf_counter() - t0) * 1000)}ms tools={len(tools)}")
    if "--probe" in sys.argv:
        print(json.dumps([{k: x.get(k) for k in ("name", "description")} for x in tools], ensure_ascii=False, indent=1)[:4000])
        return
    out = sys.stdout
    def reply(rid, result=None, error=None):
        msg = {"jsonrpc": "2.0", "id": rid}
        msg.update({"error": error} if error else {"result": result})
        out.write(json.dumps(msg, ensure_ascii=False) + "\n"); out.flush()
    for line in sys.stdin:
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        rid, m, p = msg.get("id"), msg.get("method"), msg.get("params") or {}
        if rid is None:
            continue
        if m == "initialize":
            reply(rid, {"protocolVersion": p.get("protocolVersion", "2025-06-18"),
                        "capabilities": {"tools": {"listChanged": False}},
                        "serverInfo": {"name": "codex-cua", "version": "0.1"}})
        elif m == "tools/list":
            reply(rid, {"tools": [{"name": x["name"], "description": x.get("description", ""),
                                   "inputSchema": x.get("inputSchema") or x.get("input_schema") or {"type": "object"}}
                                  for x in tools]})
        elif m == "tools/call":
            t = time.perf_counter()
            try:
                r = srv.request("mcpServer/tool/call", {"server": SERVER, "threadId": thread_id,
                                                        "tool": p.get("name"), "arguments": p.get("arguments") or {}},
                                timeout=180)
                ms = int((time.perf_counter() - t) * 1000)
                log(f"call {p.get('name')} {ms}ms isError={r.get('isError')}")
                reply(rid, {"content": r.get("content", []), "isError": bool(r.get("isError"))})
            except Exception as e:
                log(f"call {p.get('name')} failed {e}")
                reply(rid, {"content": [{"type": "text", "text": str(e)}], "isError": True})
        elif m == "ping":
            reply(rid, {})
        else:
            reply(rid, error={"code": -32601, "message": f"method not found: {m}"})


if __name__ == "__main__":
    main()
