"""The shared HTTP server answers only what the model behind it can answer.

Requirement 3 of slice 04: the server binds 127.0.0.1, answers every error as
one JSON line, serialises model calls, turns an out-of-memory error into 503
with Retry-After and any other model failure into 500, and stops on SIGTERM
or SIGINT with exit 0.
"""

import http.client
import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time
from pathlib import Path
from types import SimpleNamespace

import pytest

from workstation.wms_services import server


ROOT = Path(__file__).resolve().parents[2]
MAIN = ROOT / "workstation" / "wms_services" / "__main__.py"


class OutOfMemoryError(RuntimeError):
    """Stands in for torch.cuda.OutOfMemoryError, which is a RuntimeError."""


class FakeTorch:
    def __init__(self):
        self.cleared = 0
        self.cuda = SimpleNamespace(
            OutOfMemoryError=OutOfMemoryError, empty_cache=self.empty_cache
        )

    def empty_cache(self):
        self.cleared += 1


class Echo:
    """A route whose prepare and call are recorded, and whose call can fail."""

    def __init__(self):
        self.prepared = []
        self.calls = []
        self.events = []
        self.raises = []
        self.delay = 0

    def prepare(self, body):
        self.prepared.append(body)
        if body.get("refuse"):
            raise server.RequestError(422, "too\nmany  words", words=3, limit=2)
        return body

    def call(self, args):
        self.events.append(("in", args.get("n")))
        time.sleep(self.delay)
        self.events.append(("out", args.get("n")))
        self.calls.append(args)
        if self.raises:
            raise self.raises.pop(0)
        return {"echo": args}


class Running:
    def __init__(self, httpd, thread, result, handlers):
        self.httpd = httpd
        self.thread = thread
        self.result = result
        self.handlers = handlers
        self.port = httpd.server_address[1]

    def stop(self, signum=signal.SIGTERM):
        self.handlers[signum](signum, None)
        self.thread.join(10)
        assert not self.thread.is_alive()
        return self.result["rc"]


def run_server(route, torch, timeout=2):
    """Serve route on an ephemeral port through server.serve, in a thread."""
    httpd = server.make_server(0, {"/predict": server.Route(route.prepare, route.call)}, torch, timeout)
    handlers = {}
    result = {}

    def install(signum, handler):
        handlers[signum] = handler

    def target():
        result["rc"] = server.serve(httpd, install_signal=install)

    # A daemon thread, so a test that fails before stopping the server cannot hold pytest open.
    thread = threading.Thread(target=target, daemon=True)
    thread.start()
    return Running(httpd, thread, result, handlers)


@pytest.fixture
def torch():
    return FakeTorch()


@pytest.fixture
def route():
    return Echo()


@pytest.fixture
def running(route, torch):
    service = run_server(route, torch)
    yield service
    if service.thread.is_alive():
        assert service.stop() == 0


def request(port, method, path, body=None, headers=None, timeout=5):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        if isinstance(body, (dict, list)):
            body = json.dumps(body)
        connection.request(method, path, body=body, headers=headers or {})
        response = connection.getresponse()
        raw = response.read()
        return response.status, dict(response.getheaders()), raw
    finally:
        connection.close()


def send_headers(port, method, path, headers, timeout=5):
    """Send a request line and headers only, so no Content-Length is added."""
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        connection.putrequest(method, path, skip_accept_encoding=True)
        for name, value in headers.items():
            connection.putheader(name, value)
        connection.endheaders()
        response = connection.getresponse()
        raw = response.read()
        return response.status, dict(response.getheaders()), raw
    finally:
        connection.close()


def assert_error(status, headers, raw, expected_status):
    assert status == expected_status
    assert headers["Content-Type"] == "application/json"
    assert headers["Content-Length"] == str(len(raw))
    body = json.loads(raw)
    assert set(body) == {"error"}
    assert isinstance(body["error"], str) and body["error"]
    assert "\n" not in body["error"]
    assert "Traceback" not in raw.decode()
    return body


def test_make_server_binds_loopback_with_the_given_timeout(route, torch):
    httpd = server.make_server(0, {}, torch, 7)
    try:
        assert httpd.server_address[0] == "127.0.0.1"
        assert httpd.request_timeout == 7
    finally:
        httpd.server_close()


def test_start_serves_with_a_30_second_socket_timeout(monkeypatch, torch):
    seen = {}

    def fake_serve(httpd, install_signal):
        seen["httpd"] = httpd
        seen["install_signal"] = install_signal
        return 0

    monkeypatch.setattr(server, "serve", fake_serve)
    routes = {"/predict": server.Route(None, None)}
    assert server.start(0, routes, torch) == 0
    httpd = seen["httpd"]
    try:
        assert server.SOCKET_TIMEOUT == 30
        assert httpd.request_timeout == 30
        assert httpd.server_address[0] == "127.0.0.1"
        assert httpd.routes is routes
        assert httpd.torch is torch
        assert seen["install_signal"] is signal.signal
    finally:
        httpd.server_close()


# V5


def test_health_answers_ok(running, route):
    status, headers, raw = request(running.port, "GET", "/health")
    assert status == 200
    assert headers["Content-Type"] == "application/json"
    assert headers["Content-Length"] == str(len(raw))
    assert json.loads(raw) == {"status": "ok"}
    assert route.prepared == []


@pytest.mark.parametrize("path", ["/health?probe=1", "/health?first=1?second=2"])
def test_health_ignores_a_query_string(running, path):
    status, _, raw = request(running.port, "GET", path)
    assert status == 200
    assert json.loads(raw) == {"status": "ok"}


@pytest.mark.parametrize("method", ["GET", "POST"])
def test_unknown_path_is_404(running, route, method):
    body = assert_error(*request(running.port, method, "/nothing", {}), 404)
    assert "/nothing" in body["error"]
    assert route.prepared == []


@pytest.mark.parametrize(
    "method,path",
    [("GET", "/predict"), ("PUT", "/predict"), ("DELETE", "/predict"), ("PATCH", "/predict"), ("POST", "/health")],
)
def test_wrong_method_is_405(running, route, method, path):
    body = assert_error(*request(running.port, method, path, {}), 405)
    assert method in body["error"]
    assert route.prepared == []


def test_missing_content_length_is_411(running, route):
    body = assert_error(*send_headers(running.port, "POST", "/predict", {}), 411)
    assert body == {"error": "a Content-Length header is required"}
    assert route.prepared == []


@pytest.mark.parametrize("length", ["abc", "-1", "+5", "²", "1.0", ""])
def test_malformed_content_length_is_400(running, route, length):
    body = assert_error(
        *send_headers(running.port, "POST", "/predict", {"Content-Length": length}), 400
    )
    assert "Content-Length" in body["error"]
    assert route.prepared == []


def test_body_over_1_mib_is_413_without_reading_it(running, route):
    assert server.MAX_BODY == 1024 * 1024
    # No body follows the headers: a server that tried to read it would wait
    # out its socket timeout and close the connection without an answer.
    status, headers, raw = send_headers(
        running.port, "POST", "/predict", {"Content-Length": str(1024 * 1024 + 1)}
    )
    body = assert_error(status, headers, raw, 413)
    assert body == {"error": "the body is over 1048576 bytes"}
    assert route.prepared == []


def test_body_of_exactly_1_mib_is_read(running, route):
    padding = 1024 * 1024 - len(json.dumps({"pad": ""}))
    body = json.dumps({"pad": "x" * padding})
    assert len(body) == 1024 * 1024
    status, _, raw = request(running.port, "POST", "/predict", body)
    assert status == 200
    assert route.prepared == [{"pad": "x" * padding}]


@pytest.mark.parametrize("body", ["[]", "{not json", '"text"', "3", "null", ""])
def test_body_that_is_not_a_json_object_is_400(running, route, body):
    error = assert_error(*request(running.port, "POST", "/predict", body), 400)
    assert error == {"error": "the body must be a JSON object"}
    assert route.prepared == []
    assert route.calls == []


def test_body_that_is_not_utf8_is_400(running, route):
    assert_error(*request(running.port, "POST", "/predict", b'{"a": "\xff"}'), 400)
    assert route.prepared == []


def test_unsupported_method_answers_json(running):
    body = assert_error(*request(running.port, "BREW", "/predict"), 501)
    assert "BREW" in body["error"]


def test_oversized_request_target_answers_json(running):
    body = assert_error(*request(running.port, "GET", "/" + "x" * 65536), 414)
    assert body == {"error": "Request-URI Too Long"}


def test_request_error_from_prepare_carries_its_fields(running, route):
    status, headers, raw = request(running.port, "POST", "/predict", {"refuse": True})
    assert status == 422
    assert headers["Content-Type"] == "application/json"
    assert json.loads(raw) == {"error": "too many words", "words": 3, "limit": 2}
    assert route.calls == []


def test_valid_request_reaches_the_call_and_returns_its_answer(running, route):
    status, headers, raw = request(running.port, "POST", "/predict?x=1", {"n": 1})
    assert status == 200
    assert headers["Content-Type"] == "application/json"
    assert headers["Content-Length"] == str(len(raw))
    assert json.loads(raw) == {"echo": {"n": 1}}
    assert route.calls == [{"n": 1}]


def test_idle_connection_is_closed_after_the_socket_timeout(route, torch):
    service = run_server(route, torch, timeout=0.5)
    try:
        with socket.create_connection(("127.0.0.1", service.port), timeout=5) as client:
            started = time.monotonic()
            assert client.recv(1024) == b""
            assert time.monotonic() - started < 4
    finally:
        assert service.stop() == 0


# V6


def test_concurrent_requests_never_overlap_in_the_model(running, route):
    route.delay = 0.3
    results = {}
    barrier = threading.Barrier(2)

    def send(n):
        barrier.wait(5)
        results[n] = request(running.port, "POST", "/predict", {"n": n})[0]

    threads = [threading.Thread(target=send, args=(n,)) for n in (1, 2)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(10)
    assert results == {1: 200, 2: 200}
    assert [event for event, _ in route.events] == ["in", "out", "in", "out"]
    assert route.events[0][1] == route.events[1][1]
    assert route.events[2][1] == route.events[3][1]


# V7


def test_out_of_memory_is_503_with_retry_after_and_the_service_recovers(
    running, route, torch
):
    route.raises = [OutOfMemoryError("CUDA out of memory.\nTried to allocate 2 GiB")]
    status, headers, raw = request(running.port, "POST", "/predict", {"n": 1})
    body = assert_error(status, headers, raw, 503)
    assert headers["Retry-After"] == "5"
    assert body == {"error": "the card is out of memory; retry later"}
    assert torch.cleared == 1
    assert request(running.port, "POST", "/predict", {"n": 2})[0] == 200
    assert torch.cleared == 1


def test_other_model_failure_is_500_and_the_service_keeps_serving(
    running, route, torch, capsys
):
    route.raises = [RuntimeError("device-side assert\ntriggered")]
    status, headers, raw = request(running.port, "POST", "/predict", {"n": 1})
    body = assert_error(status, headers, raw, 500)
    assert body == {"error": "RuntimeError: device-side assert triggered"}
    assert "Retry-After" not in headers
    assert torch.cleared == 0
    assert request(running.port, "POST", "/predict", {"n": 2})[0] == 200
    assert "Traceback" in capsys.readouterr().err


def test_a_failed_call_releases_the_lock(running, route):
    route.raises = [OutOfMemoryError("full"), ValueError("bad")]
    assert request(running.port, "POST", "/predict", {"n": 1})[0] == 503
    assert request(running.port, "POST", "/predict", {"n": 2})[0] == 500
    assert request(running.port, "POST", "/predict", {"n": 3})[0] == 200


# V13, in process: the handlers serve installs stop the server and serve returns 0


@pytest.mark.parametrize("signum", [signal.SIGTERM, signal.SIGINT])
def test_serve_installs_stop_handlers_and_returns_0(route, torch, signum):
    service = run_server(route, torch)
    try:
        assert set(service.handlers) == {signal.SIGTERM, signal.SIGINT}
        assert request(service.port, "GET", "/health")[0] == 200
        assert service.stop(signum) == 0
        with pytest.raises(OSError):
            socket.create_connection(("127.0.0.1", service.port), timeout=1).close()
    finally:
        if service.thread.is_alive():
            service.httpd.shutdown()
            service.thread.join(10)


# V13, in a subprocess, with real signals


FAKE_TORCH = '''
import types
__version__ = "0.0-fake"
class OutOfMemoryError(RuntimeError):
    pass
cuda = types.SimpleNamespace(
    OutOfMemoryError=OutOfMemoryError,
    empty_cache=lambda: None,
    is_available=lambda: True,
)
'''

FAKE_GLINER = '''
import types
__version__ = "0.0-fake"
class GLiNER:
    def __init__(self):
        self.config = types.SimpleNamespace(max_len=384)
        self.data_processor = types.SimpleNamespace(words_splitter=self.split)
    @classmethod
    def from_pretrained(cls, name, **kwargs):
        return cls()
    def parameters(self):
        return [types.SimpleNamespace(device=types.SimpleNamespace(type="cuda"))]
    def split(self, text):
        return [(word, 0, 0) for word in text.split()]
    def predict_entities(self, text, labels, threshold=0.5):
        return []
'''


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


@pytest.mark.parametrize("signum", [signal.SIGTERM, signal.SIGINT])
def test_service_process_exits_0_on_signal(tmp_path, signum):
    packages = tmp_path / "packages"
    (packages / "torch").mkdir(parents=True)
    (packages / "gliner").mkdir()
    (packages / "torch" / "__init__.py").write_text(FAKE_TORCH)
    (packages / "gliner" / "__init__.py").write_text(FAKE_GLINER)
    port = free_port()
    command = [
        sys.executable, "-B", "-I", str(MAIN), "--service", "gliner",
        "--packages", str(packages), "--hf-home", str(tmp_path),
        "--nltk-data", str(tmp_path), "--port", str(port),
    ]
    process = subprocess.Popen(command, cwd=ROOT, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 20
        while True:
            assert process.poll() is None, process.stderr.read().decode()
            try:
                if request(port, "GET", "/health", timeout=1)[0] == 200:
                    break
            except OSError:
                pass
            assert time.monotonic() < deadline, "service never answered /health"
            time.sleep(0.05)
        process.send_signal(signum)
        assert process.wait(timeout=10) == 0
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(timeout=10)
        process.stderr.close()
