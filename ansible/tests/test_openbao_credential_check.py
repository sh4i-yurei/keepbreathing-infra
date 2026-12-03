"""The transient unit's AppRole sign-in and token disposal."""

from contextlib import redirect_stdout
import io
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import runpy
import socket
import sys
from threading import Thread
from unittest.mock import patch

import pytest

from load_source import load_source


SCRIPT = (
    Path(__file__).resolve().parents[1]
    / "roles/openbao_config/files/openbao-credential-check.py"
)
helper = load_source("ansible/roles/openbao_config/files/openbao-credential-check.py")


@pytest.fixture
def standin():
    calls = []
    answers = [
        (
            200,
            {
                "auth": {
                    "client_token": "token-secret",
                    "policies": ["engine-github", "default", "engine-runtime"],
                }
            },
        ),
        (204, {}),
    ]

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            calls.append(
                (
                    self.path,
                    json.loads(body) if body else None,
                    self.headers.get("X-Vault-Token"),
                )
            )
            status, data = answers.pop(0)
            payload = data if isinstance(data, bytes) else json.dumps(data).encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *_args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{server.server_port}", calls, answers
    server.shutdown()
    server.server_close()
    thread.join()


def invoke(
    tmp_path, address, *, role="role-secret\n", secret="id-secret\n", directory=True
):
    env = os.environ.copy()
    env.pop("CREDENTIALS_DIRECTORY", None)
    if directory:
        env["CREDENTIALS_DIRECTORY"] = str(tmp_path)
        if role is not None:
            (tmp_path / "svc-role-id").write_text(role)
        if secret is not None:
            (tmp_path / "svc-secret-id").write_text(secret)
    output = io.StringIO()
    with patch.dict(os.environ, env, clear=True), redirect_stdout(output):
        status = helper.main(address, "svc-role-id", "svc-secret-id")
    assert len(output.getvalue().splitlines()) == 1
    return status, json.loads(output.getvalue()), output.getvalue()


def test_sign_in_and_revoke(tmp_path, standin):
    address, calls, _ = standin
    rc, answer, output = invoke(tmp_path, address)
    assert (rc, answer) == (
        0,
        {"policies": ["default", "engine-github", "engine-runtime"]},
    )
    assert calls == [
        (
            "/v1/auth/approle/login",
            {"role_id": "role-secret", "secret_id": "id-secret"},
            None,
        ),
        ("/v1/auth/token/revoke-self", {}, "token-secret"),
    ]
    assert not any(
        value in output for value in ("role-secret", "id-secret", "token-secret")
    )


@pytest.mark.parametrize(
    "status,body,expected",
    [
        (
            400,
            {"errors": ["invalid role or secret ID"]},
            "400 invalid role or secret ID",
        ),
        (500, {}, "500 no OpenBao error"),
        (500, {"errors": "boom"}, "500 no OpenBao error"),
        (502, b"not json", "502 no OpenBao error"),
    ],
)
def test_login_refusal(tmp_path, standin, status, body, expected):
    address, calls, answers = standin
    answers[0] = (status, body)
    rc, answer, _ = invoke(tmp_path, address)
    assert (rc, answer) == (1, {"error": expected})
    assert len(calls) == 1


@pytest.mark.parametrize(
    "directory,secret,missing",
    [
        (False, "id-secret", "svc-role-id"),
        (True, None, "svc-secret-id"),
    ],
)
def test_missing_credential(tmp_path, standin, directory, secret, missing):
    address, calls, _ = standin
    rc, answer, _ = invoke(tmp_path, address, directory=directory, secret=secret)
    assert (rc, answer) == (2, {"error": f"credential {missing} is not loaded"})
    assert calls == []


def test_connection_failure(tmp_path):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        address = f"http://127.0.0.1:{sock.getsockname()[1]}"
    rc, answer, _ = invoke(tmp_path, address)
    assert rc == 1
    assert answer["error"].startswith(f"cannot reach {address}:")


@pytest.mark.parametrize(
    "auth,revoke_count",
    [
        ({"client_token": "token-secret"}, 1),
        ({}, 0),
    ],
)
def test_missing_policies(tmp_path, standin, auth, revoke_count):
    address, calls, answers = standin
    answers[0] = (200, {"auth": auth})
    rc, answer, _ = invoke(tmp_path, address)
    assert (rc, answer) == (1, {"error": "the sign-in answer has no policies"})
    assert len(calls) == 1 + revoke_count


def test_revoke_failure(tmp_path, standin):
    address, calls, answers = standin
    answers[1] = (403, {})
    rc, answer, _ = invoke(tmp_path, address)
    assert (rc, answer) == (1, {"error": "revoke-self answered 403"})
    assert len(calls) == 2


def test_command_line_exit(tmp_path):
    output = io.StringIO()
    with (
        patch.dict(os.environ, {"CREDENTIALS_DIRECTORY": str(tmp_path)}),
        patch.object(
            sys,
            "argv",
            [str(SCRIPT), "http://127.0.0.1", "svc-role-id", "svc-secret-id"],
        ),
        redirect_stdout(output),
        pytest.raises(SystemExit) as exit_status,
    ):
        runpy.run_path(str(SCRIPT), run_name="__main__")
    assert exit_status.value.code == 2
    assert json.loads(output.getvalue()) == {
        "error": "credential svc-role-id is not loaded"
    }
