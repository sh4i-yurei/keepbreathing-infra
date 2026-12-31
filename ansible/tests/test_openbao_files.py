"""OpenBao file fetches are private, complete before replacement, and checked by effect."""

import io
import json
import os
from contextlib import redirect_stdout
from http.client import IncompleteRead
from pathlib import Path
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


def http(
    monkeypatch, *, value_overrides=None, login=None, revoke=None, timeout_record=None
):
    calls = []
    values = VALUES | (value_overrides or {})

    def request(req, timeout):
        if timeout_record is not None:
            timeout_record.append(timeout)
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
    real_open = Path.open

    def guarded_open(path, *args, **kwargs):
        if path.parent == case.folder:
            raise AssertionError("opened a secret")
        return real_open(path, *args, **kwargs)

    with patch.object(Path, "open", guarded_open):
        rc, output = invoke(case, "check")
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
