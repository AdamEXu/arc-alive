#!/usr/bin/env python3
import hashlib
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlsplit

root = sys.argv[1]
interrupt_bytes = int(os.environ.get("U4_INTERRUPT_BYTES", "0"))

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "U4TestServer/1.0"

    def log_message(self, fmt, *args):
        return

    def do_GET(self):
        path = unquote(urlsplit(self.path).path)
        interrupt = path.startswith("/interrupt/")
        if interrupt:
            rel = path[len("/interrupt/"):]
        else:
            rel = path.lstrip("/")
        file_path = os.path.realpath(os.path.join(root, rel))
        real_root = os.path.realpath(root)
        if not file_path.startswith(real_root + os.sep) or not os.path.isfile(file_path):
            body = b"not found"
            self.send_response(404)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        with open(os.path.join(root, ".access-log"), "a", encoding="utf-8") as log:
            log.write(path + "\n")

        with open(file_path, "rb") as f:
            body = f.read()
        etag = hashlib.sha256(body).hexdigest()

        range_header = self.headers.get("Range")
        if not range_header and self.headers.get("If-None-Match") == etag:
            self.send_response(304)
            self.send_header("ETag", etag)
            self.end_headers()
            return
        start = 0
        partial_status = False
        if range_header and range_header.startswith("bytes="):
            try:
                start = int(range_header[6:].split("-", 1)[0])
                if start < 0 or start >= len(body):
                    self.send_response(416)
                    self.send_header("Content-Range", "bytes */%d" % len(body))
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                partial_status = True
            except ValueError:
                start = 0

        if interrupt and not range_header and interrupt_bytes > 0:
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("ETag", etag)
            self.end_headers()
            self.wfile.write(body[:interrupt_bytes])
            self.wfile.flush()
            # Let URLSession deliver the partial bytes before the connection reset.
            time.sleep(0.1)
            self.close_connection = True
            return

        payload = body[start:]
        self.send_response(206 if partial_status else 200)
        if partial_status:
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, len(body) - 1, len(body)))
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("ETag", etag)
        self.end_headers()
        self.wfile.write(payload)

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
port = server.server_address[1]
print(port, flush=True)
if len(sys.argv) > 2:
    with open(sys.argv[2], "w", encoding="utf-8") as f:
        f.write(str(port))
server.serve_forever()
