# a model on loopback for codex: logs the requests to OUT and answers with the steps, {"cmd": ...} or {"final": ...}
import http.server
import itertools
import json
import subprocess
import sys

port, out, steps = int(sys.argv[1]), sys.argv[2], json.loads(sys.argv[3])
count = itertools.count()
USAGE = {"input_tokens": 10, "output_tokens": 5, "total_tokens": 15,
         "input_tokens_details": {"cached_tokens": 4}, "output_tokens_details": {"reasoning_tokens": 0}}


def item_of(i, step):
    if "cmd" in step:
        return {"type": "function_call", "id": f"fc_{i}", "call_id": f"call_{i}", "name": "exec_command",
                "arguments": json.dumps({"cmd": step["cmd"]})}
    return {"type": "message", "id": f"msg_{i}", "role": "assistant",
            "content": [{"type": "output_text", "text": step["final"], "annotations": []}]}


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def answer(self, body, kind, status=200):
        self.send_response(status)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        # no websocket: codex goes on with plain requests
        status = 426 if self.headers.get("upgrade") else 200
        self.answer(b'{"models":[],"data":[]}', "application/json", status)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length") or 0))
        if not self.path.endswith("/responses"):
            return self.answer(b"{}", "application/json")
        if self.headers.get("content-encoding") == "zstd":
            body = subprocess.run(["zstd", "-dc"], input=body, stdout=subprocess.PIPE, check=True).stdout
        with open(out, "ab") as log:
            log.write(body + b"\n")
        i = next(count)
        item = item_of(i, steps[min(i, len(steps) - 1)])
        events = [
            {"type": "response.created", "response": {"id": f"resp_{i}"}},
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {"type": "response.completed", "response": {"id": f"resp_{i}", "output": [item], "usage": USAGE}},
        ]
        text = "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events)
        self.answer(text.encode(), "text/event-stream")


http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
