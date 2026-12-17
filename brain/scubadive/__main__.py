"""Serves Dexter-1 to the Scubadive app: POST /point on 127.0.0.1:8765."""

import base64
import json
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

from scubadive.dexter import PORT, load_runner, point


def main() -> None:
    started = time.perf_counter()
    runner = load_runner()
    print(f"Dexter loaded in {time.perf_counter() - started:.1f} s", flush=True)

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            if self.path != "/point":
                return self.answer(404, {"error": "POST /point only"})
            try:
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                t = time.perf_counter()
                result = point(runner, body["instruction"], base64.b64decode(body["jpeg"]), tuple(body["cursor"]))
                result["ms"] = round((time.perf_counter() - t) * 1000)
            except Exception as error:
                return self.answer(400, {"error": str(error)})
            self.answer(200, result)

        def answer(self, code: int, payload: dict) -> None:
            data = json.dumps(payload).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    print(f"serving POST http://127.0.0.1:{PORT}/point", flush=True)
    HTTPServer(("127.0.0.1", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
