"""OpenBao file fetches are private, complete before replacement, and checked by effect."""

import io
import json
import os
from contextlib import redirect_stdout
from http.client import IncompleteRead
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import pwd
import socket
import stat
import subprocess
import sys
import threading
from types import SimpleNamespace
from unittest.mock import patch

import pytest

from load_source import load_source


program = load_source("ansible/roles/openbao_files/files/openbao-files.py")
VALUES = {
    "jev/database-password": "password-private",
    "jev/typesafe-api-key": "key-private",
}


class Reply:
    def __init__(self, status, body):
        self.status = status
        self.body = json.dumps(body).encode() if not isinstance(body, bytes) else body

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return False

    def read(self):
        return self.body


@pytest.fixture
def case(tmp_path, monkeypatch):
    folder = tmp_path / "files"
    folder.mkdir()
    credentials = tmp_path / "credentials"
    credentials.mkdir()
    (credentials / "jev-role-id").write_text("role-private\n")
    (credentials / "jev-secret-id").write_text("id-private\n")
    monkeypatch.setenv("CREDENTIALS_DIRECTORY", str(credentials))
    config = {
        "approle": "jev",
        "account": "keepbreath9",
        "container_uid": 10001,
        "mapped_uid": 999,
        "address": "https://bao.invalid",
        "folder": str(folder),
        "files": [
            {
                "name": "pgpass",
                "secret": "jev/database-password",
                "line": "127.0.0.1:5432:jev:jev_runtime:",
            },
            {"name": "typesafe-api-key", "secret": "jev/typesafe-api-key"},
        ],
    }
    cfg = tmp_path / "set.json"
    cfg.write_text(json.dumps(config))
    subuid = tmp_path / "subuid"
    subuid.write_text("keepbreath9:589824:65536\n")
    monkeypatch.setattr(program, "SUBUID_PATH", str(subuid), raising=False)
    monkeypatch.setattr(
        program, "SELINUX_ENFORCE", str(tmp_path / "no-selinux"), raising=False
    )
    monkeypatch.setattr(program, "HTTP_TIMEOUT", 10, raising=False)
    monkeypatch.setattr(program, "account_uid", lambda name: 1009, raising=False)
    monkeypatch.setattr(program.os, "fchown", lambda *_: None)
    monkeypatch.setattr(program.os, "chown", lambda *_: None)
    return SimpleNamespace(
        folder=folder, credentials=credentials, config=config, cfg=cfg, subuid=subuid
    )


def invoke(case, action="fetch"):
    output = io.StringIO()
    with redirect_stdout(output):
        status = program.main(action, str(case.cfg))
    if action == "fetch" or status != 0:
        assert len(output.getvalue().splitlines()) == 1
    else:
        assert output.getvalue() == ""
    for private in ("role-private", "id-private", "token-private", *VALUES.values()):
        assert private not in output.getvalue()
    return status, output.getvalue().strip()


def http(monkeypatch, *, value_overrides=None, login=None, revoke=None):
    calls = []
    values = VALUES | (value_overrides or {})

    def request(req, timeout):
        path = req.full_url.removeprefix("https://bao.invalid/v1/")
        body = json.loads(req.data) if req.data else None
        token = req.headers.get("X-vault-token")
        calls.append((path, body, token))
        if path == "auth/approle/login":
            return Reply(
                *(
                    login
                    if login is not None
                    else (200, {"auth": {"client_token": "token-private"}})
                )
            )
        if path == "auth/token/revoke-self":
            return Reply(*(revoke if revoke is not None else (204, {})))
        secret = path.removeprefix("secret/data/")
        value = values[secret]
        return Reply(
            *(
                value
                if isinstance(value, tuple)
                else (200, {"data": {"data": {"value": value}}})
            )
        )

    monkeypatch.setattr(program, "urlopen", request, raising=False)
    return calls


def test_f1_fetches_both_before_revoke(case, monkeypatch):
    calls = http(monkeypatch)
    assert invoke(case) == (0, "openbao-files: jev: 2 files written")
    assert (
        case.folder / "pgpass"
    ).read_text() == "127.0.0.1:5432:jev:jev_runtime:password-private\n"
    assert (case.folder / "typesafe-api-key").read_text() == "key-private\n"
    assert calls == [
        (
            "auth/approle/login",
            {"role_id": "role-private", "secret_id": "id-private"},
            None,
        ),
        ("secret/data/jev/database-password", None, "token-private"),
        ("secret/data/jev/typesafe-api-key", None, "token-private"),
        ("auth/token/revoke-self", {}, "token-private"),
    ]


@pytest.mark.parametrize(
    "reply,reason",
    [
        ((404, {}), "answered 404"),
        ((403, {}), "answered 403"),
        ((200, {"data": {"data": {}}}), "has no value"),
    ],
)
def test_f2_bad_second_read_keeps_first_and_revokes(case, monkeypatch, reply, reason):
    (case.folder / "pgpass").write_text("old\n")
    calls = http(monkeypatch, value_overrides={"jev/typesafe-api-key": reply})
    rc, output = invoke(case)
    assert rc == 1 and f"jev/typesafe-api-key {reason}" in output
    assert (case.folder / "pgpass").read_text() == "old\n"
    assert calls[-1][0] == "auth/token/revoke-self"


@pytest.mark.parametrize(
    "login,reason", [((403, {}), "403"), ((200, b"not json"), "JSON")]
)
def test_f3_login_failure_keeps_files(case, monkeypatch, login, reason):
    (case.folder / "pgpass").write_text("old\n")
    http(monkeypatch, login=login)
    rc, output = invoke(case)
    assert rc == 1 and reason.lower() in output.lower()
    assert (case.folder / "pgpass").read_text() == "old\n"


def test_f3_unreachable_and_timeout(case, monkeypatch):
    (case.folder / "pgpass").write_text("old\n")
    seen = []

    def unavailable(_req, timeout):
        seen.append(timeout)
        raise TimeoutError("private detail")

    monkeypatch.setattr(program, "urlopen", unavailable, raising=False)
    assert invoke(case)[0] == 1
    assert seen == [10]
    monkeypatch.setattr(program, "HTTP_TIMEOUT", 1, raising=False)
    assert invoke(case)[0] == 1
    assert seen == [10, 1]
    assert (case.folder / "pgpass").read_text() == "old\n"


def test_f4_revoke_failure_reports_after_writes(case, monkeypatch):
    http(monkeypatch, revoke=(500, {}))
    rc, output = invoke(case)
    assert rc == 1 and "revoke" in output.lower()
    assert (case.folder / "pgpass").read_text().endswith("password-private\n")


@pytest.mark.parametrize(
    "mapped,container,owner",
    [
        (999, 999, 1009),
        (999, 1000, 590823),
        (999, 10001, 599824),
        (999, 65536, 655359),
        (10001, 10001, 1009),
        (10001, 10002, 599825),
    ],
)
def test_f5_owner_mapping(case, monkeypatch, mapped, container, owner):
    case.config.update(mapped_uid=mapped, container_uid=container)
    case.cfg.write_text(json.dumps(case.config))
    seen = []
    monkeypatch.setattr(program.os, "fchown", lambda _fd, uid, _gid: seen.append(uid))
    http(monkeypatch)
    assert invoke(case)[0] == 0
    assert seen == [owner, owner]


@pytest.mark.parametrize("damage", ["mapped", "missing-account", "missing-range"])
def test_f5_invalid_mapping_changes_nothing(case, monkeypatch, damage):
    (case.folder / "pgpass").write_text("old\n")
    if damage == "mapped":
        case.config["mapped_uid"] = 65537
        case.cfg.write_text(json.dumps(case.config))
    elif damage == "missing-account":
        monkeypatch.setattr(program, "account_uid", lambda _: None, raising=False)
    else:
        case.subuid.write_text("")
    http(monkeypatch)
    assert invoke(case)[0] == 1
    assert (case.folder / "pgpass").read_text() == "old\n"


@pytest.mark.parametrize("bad", ["", 7, "two\nlines", "a:b", "a\\b"])
def test_f6_bad_second_value_keeps_first(case, monkeypatch, bad):
    (case.folder / "pgpass").write_text("old\n")
    case.config["files"][1]["line"] = "prefix:"
    case.cfg.write_text(json.dumps(case.config))
    http(monkeypatch, value_overrides={"jev/typesafe-api-key": bad})
    rc, output = invoke(case)
    assert rc == 1 and "jev/typesafe-api-key" in output
    assert (case.folder / "pgpass").read_text() == "old\n"


def test_f6_colon_without_line_is_allowed(case, monkeypatch):
    http(monkeypatch, value_overrides={"jev/typesafe-api-key": "a:b"})
    assert invoke(case)[0] == 0
    assert (case.folder / "typesafe-api-key").read_text() == "a:b\n"


def test_f7_prunes_only_after_success(case, monkeypatch):
    for name in (".new.dead", "obsolete"):
        (case.folder / name).write_text("stale")
    http(monkeypatch, value_overrides={"jev/typesafe-api-key": (404, {})})
    assert invoke(case)[0] == 1
    assert sorted(p.name for p in case.folder.iterdir()) == [".new.dead", "obsolete"]
    http(monkeypatch)
    assert invoke(case)[0] == 0
    assert sorted(p.name for p in case.folder.iterdir()) == [
        "pgpass",
        "typesafe-api-key",
    ]


def test_f9_private_creation_and_order(case, monkeypatch):
    calls = []
    real_open, real_replace = program.os.open, program.os.replace
    monkeypatch.setattr(
        program.os,
        "open",
        lambda path, flags, mode=0o777: (
            calls.append(("open", flags, mode)),
            real_open(path, flags, mode),
        )[1],
    )
    monkeypatch.setattr(program.os, "fchown", lambda *_: calls.append(("owner",)))
    monkeypatch.setattr(
        program, "chcon", lambda path: calls.append(("label", str(path))), raising=False
    )
    monkeypatch.setattr(
        program.os,
        "replace",
        lambda src, dst: (calls.append(("rename",)), real_replace(src, dst)),
    )
    enforce = case.folder.parent / "enforce"
    enforce.write_text("1")
    monkeypatch.setattr(program, "SELINUX_ENFORCE", str(enforce), raising=False)
    http(monkeypatch)
    old = os.umask(0)
    try:
        assert invoke(case)[0] == 0
    finally:
        os.umask(old)
    creates = [c for c in calls if c[0] == "open"]
    assert len(creates) == 2
    assert all(flags & os.O_EXCL and mode == 0o400 for _, flags, mode in creates)
    assert [c[0] for c in calls if c[0] != "open"] == [
        "label",
        "owner",
        "label",
        "owner",
        "label",
        "rename",
        "rename",
    ]
    calls.clear()
    enforce.unlink()
    assert invoke(case)[0] == 0
    assert not any(c[0] == "label" for c in calls)


@pytest.mark.parametrize(
    "damage,reason",
    [
        ("missing", "is missing"),
        ("link", "is missing"),
        ("owner", "has the wrong owner"),
        ("mode", "has the wrong mode"),
    ],
)
def test_f10_check_without_opening_secret(case, monkeypatch, damage, reason):
    http(monkeypatch)
    assert invoke(case)[0] == 0
    assert (case.folder / "typesafe-api-key").is_file()
    monkeypatch.setattr(
        program,
        "file_status",
        lambda path: SimpleNamespace(st_mode=os.lstat(path).st_mode, st_uid=599824),
    )
    assert invoke(case, "check")[0] == 0
    target = case.folder / "typesafe-api-key"
    if damage == "missing":
        target.unlink()
    elif damage == "link":
        target.unlink()
        target.symlink_to(case.folder / "pgpass")
    elif damage == "owner":
        monkeypatch.setattr(
            program,
            "file_status",
            lambda path: SimpleNamespace(
                st_mode=os.lstat(path).st_mode,
                st_uid=123 if path.name == "typesafe-api-key" else 599824,
            ),
        )
    else:
        target.chmod(0o440)
    real_open, opened = Path.open, []

    def recording_open(path, *args, **kwargs):
        opened.append(path)
        return real_open(path, *args, **kwargs)

    with patch.object(Path, "open", recording_open):
        rc, output = invoke(case, "check")
    assert [path for path in opened if path.parent == case.folder] == []
    assert rc == 1 and f"typesafe-api-key {reason}" in output


def test_f7_removes_a_stray_folder_and_keeps_the_new_files(case, monkeypatch):
    (case.folder / "pgpass").write_text("old\n")
    (case.folder / "typesafe-api-key").write_text("old\n")
    (case.folder / "stray").mkdir()
    (case.folder / "stray" / "inside").write_text("stale")
    http(monkeypatch)
    assert invoke(case) == (0, "openbao-files: jev: 2 files written")
    assert sorted(p.name for p in case.folder.iterdir()) == [
        "pgpass",
        "typesafe-api-key",
    ]
    assert (case.folder / "typesafe-api-key").read_text() == "key-private\n"


def test_a_failed_cleanup_keeps_the_new_files(case, monkeypatch):
    (case.folder / "pgpass").write_text("old\n")
    (case.folder / "typesafe-api-key").write_text("old\n")
    (case.folder / "obsolete").write_text("stale")
    real_unlink = Path.unlink

    def refused(path, *args, **kwargs):
        if path.name == "obsolete":
            raise PermissionError("private detail")
        return real_unlink(path, *args, **kwargs)

    monkeypatch.setattr(Path, "unlink", refused)
    http(monkeypatch)
    assert invoke(case)[0] == 1
    assert (case.folder / "typesafe-api-key").read_text() == "key-private\n"
    assert (case.folder / "pgpass").read_text().endswith("password-private\n")


def test_f3_cut_off_answer_revokes_and_keeps_files(case, monkeypatch):
    (case.folder / "pgpass").write_text("old\n")
    calls = http(monkeypatch)
    answer = program.urlopen

    def cut_off(req, timeout):
        reply = answer(req, timeout)
        if req.full_url.endswith("jev/typesafe-api-key"):

            def read():
                raise IncompleteRead(b"partial")

            reply.read = read
        return reply

    monkeypatch.setattr(program, "urlopen", cut_off)
    rc, output = invoke(case)
    assert rc == 1 and "jev/typesafe-api-key" in output
    assert calls[-1][0] == "auth/token/revoke-self"
    assert (case.folder / "pgpass").read_text() == "old\n"


def test_f6_value_that_cannot_be_written_still_revokes(case, monkeypatch):
    (case.folder / "pgpass").write_text("old\n")
    calls = http(monkeypatch, value_overrides={"jev/typesafe-api-key": "bad\ud800"})
    assert invoke(case)[0] == 1
    assert calls[-1][0] == "auth/token/revoke-self"
    assert (case.folder / "pgpass").read_text() == "old\n"


MAPPING = "openbao-files: jev: account or uid mapping is missing"
OUTSIDE = "openbao-files: jev: container uid is outside the mapping"
CREDENTIALS = "openbao-files: jev: systemd credentials are missing"
PROGRAM = (
    Path(__file__).resolve().parents[1] / "roles/openbao_files/files/openbao-files.py"
)


def configure(case, **changes):
    case.config.update(changes)
    case.cfg.write_text(json.dumps(case.config))


@pytest.mark.parametrize(
    "mapped,container,line",
    [
        (-1, 10001, MAPPING),
        (70000, 10001, MAPPING),
        (65536, 65536, MAPPING),
        ("999", 10001, MAPPING),
        (999, 998, OUTSIDE),
        (999, 1000.0, OUTSIDE),
        (999, 65537, OUTSIDE),
    ],
)
def test_a_number_outside_the_mapping_is_named(
    case, monkeypatch, mapped, container, line
):
    configure(case, mapped_uid=mapped, container_uid=container)
    http(monkeypatch)
    assert invoke(case) == (1, line)


@pytest.mark.parametrize("number", [0, 65535])
def test_the_ends_of_the_mapping_are_the_account(case, monkeypatch, number):
    configure(case, mapped_uid=number, container_uid=number)
    seen = []
    monkeypatch.setattr(program.os, "fchown", lambda _fd, uid, _gid: seen.append(uid))
    http(monkeypatch)
    assert invoke(case)[0] == 0
    assert seen == [1009, 1009]


def test_the_range_is_the_one_on_the_accounts_own_whole_line(case, monkeypatch):
    case.subuid.write_text(
        "other:100000:65536\nkeepbreath9:1:2:3\nkeepbreath9:5\nkeepbreath9:589824:65536\n"
    )
    seen = []
    monkeypatch.setattr(program.os, "fchown", lambda _fd, uid, _gid: seen.append(uid))
    http(monkeypatch)
    assert invoke(case)[0] == 0
    assert seen == [599824, 599824]


@pytest.mark.parametrize(
    "subuid", [None, "", "keepbreath9:x:65536\n", "keepbreath9:589824:10\n"]
)
def test_a_range_that_can_not_be_used_is_named(case, monkeypatch, subuid):
    if subuid is None:
        case.subuid.unlink()
    else:
        case.subuid.write_text(subuid)
    http(monkeypatch)
    assert invoke(case) == (1, MAPPING)
    assert list(case.folder.iterdir()) == []


@pytest.mark.parametrize("damage", ["unset", "missing", "empty"])
def test_missing_credentials_are_named(case, monkeypatch, damage):
    if damage == "unset":
        monkeypatch.delenv("CREDENTIALS_DIRECTORY")
    elif damage == "missing":
        (case.credentials / "jev-secret-id").unlink()
    else:
        (case.credentials / "jev-role-id").write_text("\n")
    calls = http(monkeypatch)
    assert invoke(case) == (1, CREDENTIALS)
    assert calls == []


def test_only_the_line_end_is_taken_from_a_credential(case, monkeypatch):
    (case.credentials / "jev-role-id").write_text("role-private \n")
    (case.credentials / "jev-secret-id").write_text("id-privateX\n")
    calls = http(monkeypatch)
    assert invoke(case)[0] == 0
    assert calls[0][1] == {"role_id": "role-private ", "secret_id": "id-privateX"}


@pytest.mark.parametrize("token", ["", 5])
def test_a_sign_in_without_a_token_is_named(case, monkeypatch, token):
    calls = http(monkeypatch, login=(200, {"auth": {"client_token": token}}))
    assert invoke(case) == (1, "openbao-files: jev: sign-in answered without a token")
    assert len(calls) == 1


def test_an_error_status_is_refused(case, monkeypatch):
    http(monkeypatch, login=(400, {}))
    assert invoke(case) == (1, "openbao-files: jev: answered 400")


def test_a_value_with_a_carriage_return_is_refused(case, monkeypatch):
    http(monkeypatch, value_overrides={"jev/typesafe-api-key": "a\rb"})
    assert invoke(case) == (
        1,
        "openbao-files: jev: jev/typesafe-api-key has an invalid value",
    )


@pytest.mark.parametrize(
    "action,config,line",
    [
        ("fetch", None, "openbao-files: unknown: could not prepare the secret files"),
        ("other", "good", "openbao-files: jev: unknown action"),
    ],
)
def test_a_call_that_can_not_be_carried_out_says_so(case, action, config, line):
    if config is None:
        case.cfg.unlink()
    assert invoke(case, action) == (1, line)


@pytest.fixture
def selinux(case, monkeypatch, tmp_path):
    """A machine with SELinux, whose chcon is a stand-in that writes down what it was asked."""
    enforce = tmp_path / "enforce"
    enforce.write_text("1")
    monkeypatch.setattr(program, "SELINUX_ENFORCE", str(enforce))
    log = tmp_path / "chcon.log"
    chcon = tmp_path / "bin" / "chcon"
    chcon.parent.mkdir()

    def install(status):
        chcon.write_text(
            f'#!/bin/sh\necho "$*" >>{log}\necho noise\necho noise >&2\nexit {status}\n'
        )
        chcon.chmod(0o755)

    monkeypatch.setenv("PATH", f"{chcon.parent}:{os.environ['PATH']}")
    return SimpleNamespace(install=install, log=log)


def test_the_folder_and_each_new_file_are_labelled(case, monkeypatch, selinux, capfd):
    selinux.install(0)
    http(monkeypatch)
    assert program.main("fetch", str(case.cfg)) == 0
    assert capfd.readouterr() == ("openbao-files: jev: 2 files written\n", "")
    asked = [line.split() for line in selinux.log.read_text().splitlines()]
    assert all(line[:4] == ["-t", "container_file_t", "-l", "s0"] for line in asked)
    folder, *files = [Path(line[4]) for line in asked]
    assert folder == case.folder
    assert len(set(files)) == 2
    assert all(
        file.parent == case.folder and file.name.startswith(".new.") for file in files
    )


def test_a_label_that_fails_writes_no_file(case, monkeypatch, selinux):
    selinux.install(1)
    http(monkeypatch)
    assert invoke(case) == (
        1,
        "openbao-files: jev: could not prepare the secret files",
    )
    assert list(case.folder.iterdir()) == []


@pytest.fixture
def bao(monkeypatch):
    """A real HTTP server that answers as OpenBao does and keeps every request."""
    requests, answers = [], {}
    answers["auth/approle/login"] = (
        200,
        b'{"auth": {"client_token": "token-private"}}',
    )
    answers["auth/token/revoke-self"] = (204, b"")
    for secret, value in VALUES.items():
        body = json.dumps({"data": {"data": {"value": value}}}).encode()
        answers[f"secret/data/{secret}"] = (200, body)

    class Handler(BaseHTTPRequestHandler):
        def answer(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            requests.append(
                (
                    self.command,
                    self.path,
                    self.headers.get("Content-Type"),
                    self.headers.get("X-Vault-Token"),
                    body,
                )
            )
            status, payload = answers[self.path.split("/v1/", 1)[1]]
            self.send_response(status)
            self.end_headers()
            self.wfile.write(payload)

        do_GET = do_POST = answer

        def log_message(self, *_):
            pass

    for name in ("http_proxy", "HTTP_PROXY"):
        monkeypatch.delenv(name, raising=False)
    server = HTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, args=(0.01,))
    thread.start()
    yield SimpleNamespace(
        url=f"http://127.0.0.1:{server.server_port}",
        requests=requests,
        answers=answers,
    )
    server.shutdown()
    server.server_close()
    thread.join()


@pytest.fixture
def own_set(tmp_path, monkeypatch, bao):
    """A set whose files belong to whoever runs the test, so nothing is stood in for."""
    folder = tmp_path / "own"
    folder.mkdir()
    credentials = tmp_path / "ids"
    credentials.mkdir()
    (credentials / "jev-role-id").write_text("role-private\n")
    (credentials / "jev-secret-id").write_text("id-private\n")
    monkeypatch.setenv("CREDENTIALS_DIRECTORY", str(credentials))
    monkeypatch.setattr(program, "SELINUX_ENFORCE", str(tmp_path / "no-selinux"))
    config = {
        "approle": "jev",
        "account": pwd.getpwuid(os.getuid()).pw_name,
        "container_uid": 999,
        "mapped_uid": 999,
        # A path of its own, which has to stay as it is.
        "address": f"{bao.url}/baoX/",
        "folder": str(folder),
        "files": [
            {"name": "pgpass", "secret": "jev/database-password"},
            {"name": "typesafe-api-key", "secret": "jev/typesafe-api-key"},
        ],
    }
    cfg = tmp_path / "own.json"
    cfg.write_text(json.dumps(config))
    return SimpleNamespace(folder=folder, cfg=cfg, config=config)


def test_a_real_fetch_and_check(own_set, bao):
    assert invoke(own_set) == (0, "openbao-files: jev: 2 files written")
    for name, value in [
        ("pgpass", "password-private"),
        ("typesafe-api-key", "key-private"),
    ]:
        details = os.lstat(own_set.folder / name)
        assert (details.st_uid, stat.S_IMODE(details.st_mode)) == (os.getuid(), 0o400)
        assert (own_set.folder / name).read_text() == value + "\n"
    assert invoke(own_set, "check") == (0, "")
    json_type, token = "application/json", "token-private"
    login = b'{"role_id": "role-private", "secret_id": "id-private"}'
    assert bao.requests == [
        ("POST", "/baoX/v1/auth/approle/login", json_type, None, login),
        ("GET", "/baoX/v1/secret/data/jev/database-password", json_type, token, b""),
        ("GET", "/baoX/v1/secret/data/jev/typesafe-api-key", json_type, token, b""),
        ("POST", "/baoX/v1/auth/token/revoke-self", json_type, token, b"{}"),
    ]


@pytest.mark.parametrize(
    "answer,reason",
    [
        ((404, b"{}"), "jev/typesafe-api-key answered 404"),
        ((200, b"not json"), "jev/typesafe-api-key answered invalid JSON"),
    ],
)
def test_a_real_bad_answer_is_named(own_set, bao, answer, reason):
    bao.answers["secret/data/jev/typesafe-api-key"] = answer
    assert invoke(own_set) == (1, f"openbao-files: jev: {reason}")
    assert list(own_set.folder.iterdir()) == []


def test_a_server_that_is_not_there_is_named(own_set):
    with socket.socket() as free:
        free.bind(("127.0.0.1", 0))
        port = free.getsockname()[1]
    own_set.config["address"] = f"http://127.0.0.1:{port}"
    own_set.cfg.write_text(json.dumps(own_set.config))
    assert invoke(own_set) == (1, "openbao-files: jev: OpenBao could not be reached")


def test_an_account_that_does_not_exist_is_named(own_set):
    own_set.config["account"] = "no-such-account-here"
    own_set.cfg.write_text(json.dumps(own_set.config))
    assert invoke(own_set) == (1, MAPPING)


def run_program(*arguments):
    return subprocess.run(
        [sys.executable, str(PROGRAM), *arguments],
        capture_output=True,
        text=True,
        check=False,
    )


def test_the_command_line(own_set):
    wrong = run_program("check")
    assert (wrong.returncode, wrong.stdout) == (
        1,
        "openbao-files: unknown: expected fetch or check and a JSON file\n",
    )
    missing = run_program("check", str(own_set.cfg))
    assert (missing.returncode, missing.stdout) == (
        1,
        "openbao-files: jev: pgpass is missing\n",
    )
