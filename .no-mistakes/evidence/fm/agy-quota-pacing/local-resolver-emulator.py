import json
from http.server import BaseHTTPRequestHandler, HTTPServer

CHOICE = {
    "model": "local-emulator-1",
    "answers": {
        "rule": {
            "type": "choice",
            "choice": "rule_1",
            "confidence": 0.96,
            "probabilities": {"rule_1": 0.97, "default": 0.03},
        }
    },
    "usage": {"input_tokens": 100, "output_tokens": 10},
}

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        open("/tmp/fm-lab-request.json", "wb").write(body)
        data = json.dumps(CHOICE).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass

HTTPServer(("127.0.0.1", 18099), Handler).serve_forever()
