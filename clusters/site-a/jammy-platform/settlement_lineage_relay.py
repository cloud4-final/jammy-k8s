"""Relay only the operating portal's settlement lookup over the private socket."""

import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import re
import socket
import ssl


MAX_REQUEST = 4096
MAX_RESPONSE = 512 * 1024
READER = "jammy-settlement-mcp-reader@jammy.invalid"
FQN = re.compile(r"jammy_settlement_lineage\.settlement_[a-f0-9]{64}")


def allowed(path, data, authorization):
    if not isinstance(data, dict):
        return False
    if path == "/api/v1/users/login":
        return not authorization and set(data) == {"email", "password"} and data["email"] == READER
    if path != "/mcp" or not authorization or not authorization.startswith("Bearer "):
        return False
    params = data.get("params")
    arguments = params.get("arguments") if isinstance(params, dict) else None
    return (set(data) == {"jsonrpc", "id", "method", "params"}
            and data["jsonrpc"] == "2.0" and type(data["id"]) is int and data["id"] == 1
            and data["method"] == "tools/call" and isinstance(arguments, dict)
            and set(params) == {"name", "arguments"} and params["name"] == "get_entity_lineage"
            and set(arguments) == {"entityType", "fqn", "upstreamDepth", "downstreamDepth"}
            and arguments["entityType"] == "container" and arguments["upstreamDepth"] == 1
            and arguments["downstreamDepth"] == 0 and isinstance(arguments["fqn"], str)
            and FQN.fullmatch(arguments["fqn"]) is not None)


class CatalogSocket(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect("/transport/catalog.sock")


class Relay(BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(6)
        super().setup()

    def log_message(self, *args):
        # Request headers and bodies can contain the read-only credential.
        pass

    def do_GET(self):
        if self.path == "/healthz":
            self.send_response(204)
            self.end_headers()
        else:
            self.send_error(404)

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= MAX_REQUEST or self.headers.get("Transfer-Encoding"):
                raise ValueError("invalid body length")
            body = self.rfile.read(length)
            data = json.loads(body)
        except (OSError, ValueError, UnicodeDecodeError):
            self.send_error(400)
            return
        token = self.headers.get("Authorization")
        if not allowed(self.path, data, token):
            self.send_error(403)
            return
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
        if token:
            headers["Authorization"] = token
        upstream = CatalogSocket("localhost", timeout=4)
        try:
            upstream.request("POST", self.path, body=json.dumps(data), headers=headers)
            response = upstream.getresponse()
            content = response.read(MAX_RESPONSE + 1)
            if response.status != 200 or len(content) > MAX_RESPONSE:
                raise ValueError("unexpected OpenMetadata response")
        except (OSError, http.client.HTTPException, ValueError):
            self.send_error(502)
            return
        finally:
            upstream.close()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        self.wfile.write(content)


if __name__ == "__main__":
    server = ThreadingHTTPServer(("0.0.0.0", 8443), Relay)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain("/tls/tls.crt", "/tls/tls.key")
    server.socket = context.wrap_socket(server.socket, server_side=True)
    server.serve_forever()
