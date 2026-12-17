"""The HTTP server both services share.

It listens on loopback only, answers /health once the model has loaded, and
sends every request to a route's prepare step, which checks the body, and then
its call step, which runs the model. One lock serialises the model calls, so
concurrent requests queue here and never run on the card at the same time.
"""

import json
import re
import signal
import threading
import traceback
from collections import namedtuple
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = "127.0.0.1"
MAX_BODY = 1024 * 1024
SOCKET_TIMEOUT = 30

Route = namedtuple("Route", "prepare call")
"""prepare(body) returns the call's arguments or raises RequestError; call(args) returns the answer."""

Service = namedtuple("Service", "torch routes parameters")
"""A loaded service: its torch module, its routes by path, and a function listing the model's parameters."""


def one_line(text):
    """Collapse any whitespace, newlines included, so an error is one line."""
    return " ".join(str(text).split())


class RequestError(Exception):
    """A request the service refuses, with the status and JSON body to send."""

    def __init__(self, status, message, headers=None, **extra):
        super().__init__(message)
        self.status = status
        self.headers = headers or {}
        self.body = {"error": one_line(message), **extra}


class _Handler(BaseHTTPRequestHandler):
    server_version = "wms_services"

    def setup(self):
        self.timeout = self.server.request_timeout
        super().setup()

    def do_GET(self):
        self._dispatch()

    do_POST = do_PUT = do_DELETE = do_PATCH = do_GET

    def _dispatch(self):
        path = self.path.split("?", 1)[0]
        try:
            if path == "/health":
                if self.command != "GET":
                    raise RequestError(405, f"{self.command} is not allowed on /health")
                self._send_json(200, {"status": "ok"})
                return
            route = self.server.routes.get(path)
            if route is None:
                raise RequestError(404, f"no such path: {path}")
            if self.command != "POST":
                raise RequestError(405, f"{self.command} is not allowed on {path}")
            args = route.prepare(self._read_json())
            self._send_json(200, self._call(route, args))
        except RequestError as error:
            self._send_json(error.status, error.body, error.headers)

    def _read_json(self):
        length = self.headers.get("Content-Length")
        if length is None:
            raise RequestError(411, "a Content-Length header is required")
        if not re.fullmatch(r"[0-9]+", length):
            raise RequestError(400, f"Content-Length is not a number: {length!r}")
        if int(length) > MAX_BODY:
            raise RequestError(413, f"the body is over {MAX_BODY} bytes")
        try:
            body = json.loads(self.rfile.read(int(length)))
        except ValueError:
            raise RequestError(400, "the body must be a JSON object") from None
        if not isinstance(body, dict):
            raise RequestError(400, "the body must be a JSON object")
        return body

    def _call(self, route, args):
        torch = self.server.torch
        with self.server.lock:
            try:
                return route.call(args)
            except torch.cuda.OutOfMemoryError:
                torch.cuda.empty_cache()
                raise RequestError(
                    503, "the card is out of memory; retry later", headers={"Retry-After": "5"}
                ) from None
            except Exception as error:
                traceback.print_exc()
                raise RequestError(500, f"{type(error).__name__}: {error}") from None

    def send_error(self, code, message=None, explain=None):
        """Answer the base class's own errors, such as an unknown method, in JSON."""
        self._send_json(code, {"error": one_line(message or HTTPStatus(code).phrase)})

    def _send_json(self, status, body, headers=None):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)


class _Server(ThreadingHTTPServer):
    def __init__(self, port, routes, torch, timeout):
        super().__init__((HOST, port), _Handler)
        self.routes = routes
        self.torch = torch
        self.request_timeout = timeout
        self.lock = threading.Lock()


def make_server(port, routes, torch, timeout):
    """Bind a server on loopback; port 0 picks a free one."""
    return _Server(port, routes, torch, timeout)


def serve(httpd, install_signal=signal.signal):
    """Serve until SIGTERM or SIGINT, then close and return 0."""

    def stop(signum, frame):
        # shutdown waits for serve_forever, which runs in this thread, so it runs in another.
        threading.Thread(target=httpd.shutdown).start()

    install_signal(signal.SIGTERM, stop)
    install_signal(signal.SIGINT, stop)
    try:
        httpd.serve_forever()
    finally:
        httpd.server_close()
    return 0


def start(port, routes, torch, install_signal=signal.signal):
    """Serve a loaded service's routes on 127.0.0.1:port with the 30-second socket timeout."""
    return serve(make_server(port, routes, torch, SOCKET_TIMEOUT), install_signal)
