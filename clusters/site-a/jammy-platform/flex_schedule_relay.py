"""TLS relay for one dashboard endpoint over its private stream-local SSH path."""

import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import socket
import ssl


class BridgeSocket(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect("/transport/approval.sock")


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def setup(self):
        self.request.settimeout(11)
        super().setup()

    def do_GET(self):
        if self.path != "/healthz":
            self.send_error(404)
            return
        self.send_response(204)
        self.end_headers()

    def do_POST(self):
        if self.path != "/v1/schedules":
            self.send_error(404)
            return
        tokens = self.headers.get_all("Authorization", [])
        lengths = self.headers.get_all("Content-Length", [])
        if len(tokens) != 1 or len(tokens[0]) != 71 or not tokens[0].startswith("Bearer "):
            self.send_error(401)
            return
        if (len(lengths) != 1 or not lengths[0].isascii() or not lengths[0].isdecimal()
                or len(lengths[0]) > 4 or not 0 < int(lengths[0]) <= 8192
                or self.headers.get("Transfer-Encoding") or self.headers.get_content_type() != "application/json"):
            self.send_error(400)
            return
        client = BridgeSocket("localhost", timeout=10)
        try:
            body = self.rfile.read(int(lengths[0]))
            if len(body) != int(lengths[0]):
                self.send_error(400)
                return
            client.request("POST", "/v1/schedules", body,
                           {"Content-Type": "application/json", "Authorization": tokens[0]})
            upstream = client.getresponse()
            output = upstream.read(65_537)
            if len(output) > 65_536:
                self.send_error(502)
                return
            self.send_response(upstream.status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(output)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(output)
        except (OSError, http.client.HTTPException):
            self.send_error(502)
        finally:
            client.close()


if __name__ == "__main__":
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain("/tls/tls.crt", "/tls/tls.key")
    with ThreadingHTTPServer(("0.0.0.0", 8443), Handler) as relay:
        relay.socket = context.wrap_socket(relay.socket, server_side=True)
        relay.serve_forever()
