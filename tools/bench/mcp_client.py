import socket, json, os, time
class MCP:
    def __init__(self):
        s = socket.socket(socket.AF_UNIX); s.connect(os.path.expanduser("~/Library/Application Support/Updraft/cua.sock"))
        self.f = s.makefile("rw"); self.i = 0
        self.rpc("initialize", {"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"bench","version":"0"}})
        self.f.write(json.dumps({"jsonrpc":"2.0","method":"notifications/initialized"})+"\n"); self.f.flush()
    def rpc(self, m, p):
        self.i += 1; i = self.i
        self.f.write(json.dumps({"jsonrpc":"2.0","id":i,"method":m,"params":p})+"\n"); self.f.flush()
        while True:
            r = json.loads(self.f.readline())
            if r.get("id") == i: return r
    def call(self, name, args):
        t = time.perf_counter()
        r = self.rpc("tools/call", {"name": name, "arguments": args})["result"]
        text = "\n".join(c["text"] for c in r["content"] if c["type"] == "text")
        return text, (time.perf_counter() - t) * 1000, r.get("isError", False)
