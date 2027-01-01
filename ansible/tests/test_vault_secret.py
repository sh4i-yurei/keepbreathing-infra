"""Vault lookup behaviour with a private fake CLI and session file."""

import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time
import traceback
import types

import pytest
import yaml
from ansible.errors import AnsibleLookupError
from ansible.parsing.dataloader import DataLoader
import ansible
from ansible.plugins.loader import PluginLoader, lookup_loader
from ansible.plugins.lookup import LookupBase
from ansible.template import Templar
from jinja2 import ChainableUndefined, Environment
from jinja2.nativetypes import NativeEnvironment


ANSIBLE = Path(__file__).resolve().parents[1]
ITEM = "keepbreath0 sudo (hub)"
HASH = "$y$j9T$madeupsalt$madeuphash"


@pytest.fixture
def vault(tmp_path, monkeypatch):
    runtime = tmp_path / "runtime"
    runtime.mkdir()
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    log = tmp_path / "calls.jsonl"
    fake = bin_dir / "bw"
    fake.write_text(
        """#!/usr/bin/env python3
import json
import os
from pathlib import Path
import re
import sys
import time

with Path(os.environ['FAKE_BW_LOG']).open('a') as log:
    log.write(json.dumps({'argv': sys.argv[1:], 'session': os.environ.get('BW_SESSION'),
                          'nointeraction': os.environ.get('BW_NOINTERACTION')}) + '\\n')
if os.environ.get('FAKE_BW_HANG'):
    Path(os.environ['FAKE_BW_PID']).write_text(str(os.getpid()))
    print('HOSTILE-STDOUT', flush=True)
    time.sleep(20)
    sys.exit(0)
failure = os.environ.get('FAKE_BW_FAILURE')
if failure:
    if failure == 'hostile':
        print('HOSTILE-STDOUT')
        print('HOSTILE-STDERR', file=sys.stderr)
    else:
        print(failure, file=sys.stderr)
    sys.exit(1)
if os.environ.get('FAKE_BW_BAD_JSON'):
    print('HOSTILE-STDOUT')
    sys.exit(0)
if 'FAKE_BW_STDOUT' in os.environ:
    print(os.environ['FAKE_BW_STDOUT'], end='')
    sys.exit(0)
items = json.loads(os.environ['FAKE_BW_ITEMS'])
term = sys.argv[3]
def search(term):
    words = term.lower().split()
    return [item for item in items if all(
        word in item.get('name', '').lower()
        or word in (item.get('login') if isinstance(item.get('login'), dict) else {}).get('username', '').lower()
        for word in words
    )]
if sys.argv[1:3] == ['list', 'items'] and sys.argv[3] == '--search':
    print(json.dumps(search(sys.argv[4])))
elif sys.argv[1:3] == ['get', 'item']:
    if re.fullmatch(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}', term):
        matches = [item for item in items if item.get('id') == term]
    else:
        matches = search(term)
    if len(matches) == 1:
        print(json.dumps(matches[0]))
    else:
        print('More than one result was found. Try getting a specific object by `id` instead.'
              if matches else 'Not found.', file=sys.stderr)
        sys.exit(1)
else:
    sys.exit(1)
"""
    )
    fake.chmod(0o755)
    monkeypatch.setenv("PATH", str(bin_dir) + os.pathsep + os.environ["PATH"])
    monkeypatch.setenv("XDG_RUNTIME_DIR", str(runtime))
    monkeypatch.setenv("FAKE_BW_LOG", str(log))
    monkeypatch.delenv("BW_SESSION", raising=False)
    monkeypatch.delenv("BW_NOINTERACTION", raising=False)
    monkeypatch.delenv("FAKE_BW_FAILURE", raising=False)
    monkeypatch.delenv("FAKE_BW_STDOUT", raising=False)
    item = {
        "object": "item",
        "name": ITEM,
        "login": {"username": "prom-user-1", "password": "pw-hub-1"},
        "fields": [
            {"name": "hash", "value": HASH, "type": 1},
            {"name": "token", "value": "token-1", "type": 1},
        ],
    }
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([item]))
    lookup_loader.add_directory(str(ANSIBLE / "lookup_plugins"))
    return {"runtime": runtime, "log": log, "item": item}


def load_plugin():
    package = "ansible.lookup_plugins"
    if package not in sys.modules:
        namespace = types.ModuleType(package)
        namespace.__file__ = str(ANSIBLE / "lookup_plugins" / "__init__.py")
        namespace.__path__ = [str(ANSIBLE / "lookup_plugins")]
        namespace.LookupBase = LookupBase
        sys.modules[package] = namespace
        ansible.lookup_plugins = namespace
    plugin_loader = PluginLoader(
        "LookupModule",
        package,
        "DEFAULT_LOOKUP_PLUGIN_PATH",
        "lookup_plugins",
        required_base_class="LookupBase",
    )
    plugin_loader.add_directory(str(ANSIBLE / "lookup_plugins"))
    loader = DataLoader()
    plugin = plugin_loader.get(
        "vault_secret", loader=loader, templar=Templar(loader=loader)
    )
    assert plugin is not None
    return plugin


def call(item=ITEM, **options):
    plugin = load_plugin()
    return plugin.run([item], variables={}, **options)[0]


def assert_fake_gone(pid_file):
    pid = int(pid_file.read_text())
    with pytest.raises(ProcessLookupError):
        os.kill(pid, 0)


def test_hanging_cli_is_killed_and_traceback_is_redacted(vault, monkeypatch, tmp_path):
    session_file(vault)
    pid_file = tmp_path / "bw.pid"
    monkeypatch.setenv("FAKE_BW_HANG", "1")
    monkeypatch.setenv("FAKE_BW_PID", str(pid_file))
    plugin = load_plugin()
    monkeypatch.setattr(
        sys.modules[type(plugin).__module__], "BW_TIMEOUT_SECONDS", 2, raising=False
    )

    start = time.monotonic()
    with pytest.raises(AnsibleLookupError) as error:
        plugin.run([ITEM], variables={})
    elapsed = time.monotonic() - start

    assert elapsed < 10
    assert str(error.value) == (
        f"Vault lookup failed for item {ITEM!r} using runtime session file; run vu."
    )
    shown = "".join(traceback.format_exception(error.value))
    assert all(
        value not in shown
        for value in ("HOSTILE-STDOUT", "key-file-1", "TimeoutExpired")
    )
    assert error.value.__context__ is None
    assert_fake_gone(pid_file)
    assert len(calls(vault)) == 1


def test_hanging_cli_fails_in_verbose_play(vault, monkeypatch, tmp_path):
    session_file(vault)
    pid_file = tmp_path / "bw.pid"
    monkeypatch.setenv("FAKE_BW_HANG", "1")
    monkeypatch.setenv("FAKE_BW_PID", str(pid_file))
    plugin_dir = tmp_path / "lookup_plugins"
    plugin_dir.mkdir()
    real_plugin = ANSIBLE / "lookup_plugins" / "vault_secret.py"
    (plugin_dir / "vault_secret.py").write_text(
        "import importlib.util\n"
        "import sys\n"
        f"spec = importlib.util.spec_from_file_location('vault_secret_real', {str(real_plugin)!r})\n"
        "module = importlib.util.module_from_spec(spec)\n"
        "sys.modules[spec.name] = module\n"
        "spec.loader.exec_module(module)\n"
        "module.BW_TIMEOUT_SECONDS = 2\n"
        "LookupModule = module.LookupModule\n"
    )
    play = tmp_path / "play.yml"
    play.write_text(
        "- hosts: localhost\n"
        "  gather_facts: false\n"
        "  tasks:\n"
        "    - ansible.builtin.debug:\n"
        f"        msg: \"{{{{ lookup('vault_secret', {ITEM!r}) }}}}\"\n"
    )
    environment = {
        key: os.environ[key]
        for key in (
            "PATH",
            "HOME",
            "XDG_RUNTIME_DIR",
            "FAKE_BW_LOG",
            "FAKE_BW_ITEMS",
            "FAKE_BW_HANG",
            "FAKE_BW_PID",
        )
    }
    environment.update(
        ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"),
        ANSIBLE_LOOKUP_PLUGINS=str(plugin_dir),
        ANSIBLE_NOCOLOR="1",
    )
    start = time.monotonic()
    result = subprocess.run(
        [
            "ansible-playbook",
            "-i",
            "localhost ansible_connection=local,",
            str(play),
            "-vvv",
        ],
        cwd=ANSIBLE,
        env=environment,
        capture_output=True,
        text=True,
    )
    elapsed = time.monotonic() - start
    shown = result.stdout + result.stderr
    assert elapsed < 15
    assert result.returncode != 0
    assert "using runtime session file; run vu." in shown
    assert "HOSTILE-STDOUT" not in shown and "key-file-1" not in shown
    assert_fake_gone(pid_file)


def calls(vault):
    return (
        [json.loads(line) for line in vault["log"].read_text().splitlines()]
        if vault["log"].exists()
        else []
    )


def session_file(vault, value="key-file-1"):
    (vault["runtime"] / "bw-session").write_text(value)


def foreign_item(name, tag, username=None):
    return {
        "object": "item",
        "id": f"foreign-{tag}-{name}",
        "name": name,
        "login": {
            "username": username or f"FOREIGN-{tag}-username",
            "password": f"FOREIGN-{tag}-password",
        },
        "fields": [{"name": "hash", "value": f"FOREIGN-{tag}-field"}],
    }


def assert_no_foreign(error, capfd, *tags):
    shown = str(error.value) + "".join(traceback.format_exception(error.value))
    captured = capfd.readouterr()
    shown += captured.out + captured.err
    for tag in tags:
        for suffix in ("username", "password", "field"):
            assert f"FOREIGN-{tag}-{suffix}" not in shown


def test_rclone_hub_exact_among_five(vault, monkeypatch):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps(list(fixture_items().values())))
    assert call("rclone hub (hub)", field="bcrypt") == "fixture-bcrypt-18"
    assert call("rclone hub (hub)") == "fixture-password-18"


def test_foreign_username_match_is_ignored(vault, monkeypatch, capfd):
    session_file(vault)
    foreign = foreign_item("unrelated login", "USER", "keepbreath0-sudo-(hub)")
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([vault["item"], foreign]))
    assert call() == "pw-hub-1"
    assert call(field="hash") == HASH
    with pytest.raises(AnsibleLookupError) as error:
        call(field="absent")
    assert (
        str(error.value)
        == f"Vault lookup failed for item {ITEM!r} field 'absent' using runtime session file; run vu."
    )
    assert_no_foreign(error, capfd, "USER")


def test_foreign_name_matches_are_ignored(vault, monkeypatch, capfd):
    session_file(vault)
    items = [
        foreign_item(f"{ITEM} old", "BEFORE"),
        vault["item"],
        foreign_item(f"archive {ITEM}", "AFTER"),
    ]
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps(items))
    assert call() == "pw-hub-1"
    assert call(login="username") == "prom-user-1"
    with pytest.raises(AnsibleLookupError) as error:
        call(field="absent")
    assert (
        str(error.value)
        == f"Vault lookup failed for item {ITEM!r} field 'absent' using runtime session file; run vu."
    )
    assert_no_foreign(error, capfd, "BEFORE", "AFTER")


def test_duplicate_exact_name_is_refused(vault, monkeypatch, capfd):
    session_file(vault)
    monkeypatch.setenv(
        "FAKE_BW_ITEMS", json.dumps([vault["item"], foreign_item(ITEM, "DUP")])
    )
    with pytest.raises(AnsibleLookupError) as error:
        call()
    assert (
        str(error.value)
        == f"Vault lookup failed for item {ITEM!r} using runtime session file; run vu."
    )
    assert "pw-hub-1" not in str(error.value)
    assert_no_foreign(error, capfd, "DUP")


@pytest.mark.parametrize(
    "name",
    ["KEEPBREATH0 SUDO (HUB)", f" {ITEM}", f"{ITEM} ", "keepbreath0  sudo (hub)"],
)
def test_name_must_match_exactly(vault, name):
    session_file(vault)
    with pytest.raises(AnsibleLookupError) as error:
        call(name)
    assert (
        str(error.value)
        == f"Vault lookup failed for item {name!r} using runtime session file; run vu."
    )
    assert "pw-hub-1" not in str(error.value)


def test_no_matching_name(vault):
    session_file(vault)
    name = "keepbreath0 sudo (nowhere)"
    with pytest.raises(AnsibleLookupError) as error:
        call(name)
    assert (
        str(error.value)
        == f"Vault lookup failed for item {name!r} using runtime session file; run vu."
    )
    assert "pw-hub-1" not in str(error.value)


def test_name_shaped_like_id(vault, monkeypatch):
    session_file(vault)
    name = "72fad98f-5786-4792-9075-1d3143b513c0"
    monkeypatch.setenv(
        "FAKE_BW_ITEMS", json.dumps([vault["item"] | {"name": name, "id": "other-id"}])
    )
    assert call(name) == "pw-hub-1"


def test_non_list_output_is_refused(vault, monkeypatch, capfd):
    session_file(vault)
    foreign = foreign_item(ITEM, "OBJECT")
    monkeypatch.setenv("FAKE_BW_STDOUT", json.dumps(foreign))
    with pytest.raises(AnsibleLookupError) as error:
        call()
    assert (
        str(error.value)
        == f"Vault lookup failed for item {ITEM!r} using runtime session file; run vu."
    )
    assert_no_foreign(error, capfd, "OBJECT")


def test_non_object_entries_are_skipped(vault, monkeypatch):
    session_file(vault)
    entries = [
        "text",
        3,
        None,
        [ITEM],
        {"login": {"password": "FOREIGN-MISSING-password"}},
        vault["item"],
    ]
    monkeypatch.setenv("FAKE_BW_STDOUT", json.dumps(entries))
    assert call() == "pw-hub-1"


def test_password_from_session_file(vault):
    session_file(vault)
    assert call() == "pw-hub-1"
    assert calls(vault) == [
        {
            "argv": ["list", "items", "--search", ITEM],
            "session": "key-file-1",
            "nointeraction": "true",
        }
    ]
    assert "key-file-1" not in repr(calls(vault)[0]["argv"])


def test_hash_field(vault):
    session_file(vault)
    assert call(field="hash") == HASH


def test_token_field_is_selected_exactly(vault):
    session_file(vault)
    assert call(field="token") == "token-1"


def test_environment_session_precedes_file(vault, monkeypatch):
    session_file(vault)
    monkeypatch.setenv("BW_SESSION", "key-env-1")
    assert call() == "pw-hub-1"
    assert calls(vault) == [
        {
            "argv": ["list", "items", "--search", ITEM],
            "session": "key-env-1",
            "nointeraction": "true",
        }
    ]


def test_stale_environment_session_does_not_retry_file(vault, monkeypatch):
    session_file(vault)
    monkeypatch.setenv("BW_SESSION", "key-env-1")
    monkeypatch.setenv("FAKE_BW_FAILURE", "Vault is locked.")
    with pytest.raises(AnsibleLookupError) as error:
        call()
    shown = str(error.value) + "\n" + "".join(traceback.format_exception(error.value))
    assert str(error.value) == (
        f"Vault lookup failed for item {ITEM!r} using inherited BW_SESSION; run vu."
    )
    assert "key-env-1" not in shown and "key-file-1" not in shown
    assert calls(vault) == [
        {
            "argv": ["list", "items", "--search", ITEM],
            "session": "key-env-1",
            "nointeraction": "true",
        }
    ]


def test_no_session_fails_before_cli(vault):
    with pytest.raises(AnsibleLookupError) as error:
        call()
    assert str(error.value) == f"Vault lookup failed for item {ITEM!r}; run vu."
    assert calls(vault) == []


@pytest.mark.parametrize(
    "failure",
    [
        "Not found.",
        "More than one result was found. Try getting a specific object by `id` instead. ",
    ],
)
def test_cli_refusals_are_redacted(vault, monkeypatch, failure):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_FAILURE", failure)
    with pytest.raises(AnsibleLookupError) as error:
        call()
    assert ITEM in str(error.value) and "run vu" in str(error.value)
    assert failure not in str(error.value)
    assert len(calls(vault)) == 1


@pytest.mark.parametrize(
    "fields",
    [
        [],
        [
            {"name": "hash", "value": "first-secret", "type": 1},
            {"name": "hash", "value": "second-secret", "type": 1},
        ],
        [{"name": "token", "value": "token-1", "type": 1}],
    ],
)
def test_missing_or_duplicate_field(vault, monkeypatch, fields):
    session_file(vault)
    item = vault["item"] | {"fields": fields}
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([item]))
    with pytest.raises(AnsibleLookupError) as error:
        call(field="hash")
    assert ITEM in str(error.value) and "hash" in str(error.value)
    assert all(
        value not in str(error.value)
        for value in ["pw-hub-1", "first-secret", "second-secret", "token-1"]
    )


def test_field_lookup_when_item_omits_fields(vault, monkeypatch):
    session_file(vault)
    item = {key: value for key, value in vault["item"].items() if key != "fields"}
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([item]))
    with pytest.raises(AnsibleLookupError) as error:
        call(field="hash")
    assert str(error.value) == (
        f"Vault lookup failed for item {ITEM!r} field 'hash' "
        "using runtime session file; run vu."
    )
    assert "pw-hub-1" not in str(error.value)
    assert len(calls(vault)) == 1


def test_missing_password(vault, monkeypatch):
    session_file(vault)
    item = vault["item"] | {"login": {"username": "prom-user-1"}}
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([item]))
    with pytest.raises(AnsibleLookupError) as error:
        call()
    assert ITEM in str(error.value)


def test_malformed_login_is_a_safe_lookup_error(vault, monkeypatch):
    session_file(vault)
    item = vault["item"] | {"login": "malformed-login"}
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([item]))
    with pytest.raises(AnsibleLookupError) as error:
        call()
    assert str(error.value) == (
        f"Vault lookup failed for item {ITEM!r} using runtime session file; run vu."
    )


def test_login_username(vault):
    session_file(vault)
    assert call(login="username") == "prom-user-1"
    assert len(calls(vault)) == 1


def test_missing_login_username(vault, monkeypatch):
    session_file(vault)
    item = vault["item"] | {"login": {"password": "pw-hub-1"}}
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([item]))
    with pytest.raises(AnsibleLookupError) as error:
        call(login="username")
    assert (
        ITEM in str(error.value)
        and "pw-hub-1" not in str(error.value)
        and HASH not in str(error.value)
        and "token-1" not in str(error.value)
    )


def test_conflicting_selectors_do_not_call_cli(vault):
    session_file(vault)
    with pytest.raises(AnsibleLookupError) as error:
        call(login="username", field="hash")
    assert ITEM in str(error.value)
    assert calls(vault) == []


def test_hostile_cli_output_and_traceback_are_redacted(vault, monkeypatch, capfd):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_FAILURE", "hostile")
    with pytest.raises(AnsibleLookupError) as error:
        call()
    shown = str(error.value) + "\n" + "".join(traceback.format_exception(error.value))
    captured = capfd.readouterr()
    assert all(
        value not in shown
        for value in ["HOSTILE-STDOUT", "HOSTILE-STDERR", "key-file-1"]
    )
    assert "HOSTILE-STDERR" not in captured.out + captured.err


def test_runtime_session_source_is_named_on_failure(vault, monkeypatch):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_FAILURE", "hostile")
    with pytest.raises(AnsibleLookupError) as error:
        call()
    assert str(error.value) == (
        f"Vault lookup failed for item {ITEM!r} using runtime session file; run vu."
    )


def test_empty_field_is_rejected_before_cli(vault):
    session_file(vault)
    with pytest.raises(AnsibleLookupError) as error:
        call(field="")
    assert ITEM in str(error.value) and "run vu" in str(error.value)
    assert calls(vault) == []


def test_missing_cli_is_a_safe_lookup_error(vault, monkeypatch, tmp_path):
    session_file(vault)
    empty_path = tmp_path / "empty-path"
    empty_path.mkdir()
    monkeypatch.setenv("PATH", str(empty_path))
    with pytest.raises(AnsibleLookupError) as error:
        call()
    assert ITEM in str(error.value) and "run vu" in str(error.value)
    assert "key-file-1" not in "".join(traceback.format_exception(error.value))
    assert calls(vault) == []


def test_invalid_item_json_is_a_safe_lookup_error(vault, monkeypatch):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_BAD_JSON", "1")
    with pytest.raises(AnsibleLookupError) as error:
        call()
    shown = str(error.value) + "".join(traceback.format_exception(error.value))
    assert ITEM in shown and "run vu" in shown
    assert "HOSTILE-STDOUT" not in shown and "key-file-1" not in shown
    assert len(calls(vault)) == 1


SSH_ITEM = "diagnosis ed25519"
SSH_PRIVATE = (
    "-----BEGIN OPENSSH PRIVATE KEY-----\n"
    "madeupprivatebodyline1\n"
    "madeupprivatebodyline2\n"
    "-----END OPENSSH PRIVATE KEY-----"
)
SSH_PUBLIC = "ssh-ed25519 AAAAmadeuppublicbody diagnosis"
# A login on a malformed SSH key item: an ssh_key read must refuse rather than return it.
SSH_LOGIN = {"username": "diagnosis", "password": "madeuploginpassword"}


def ssh_item(**fields):
    """An SSH key item as bw lists it: type 5, with the key in sshKey."""
    key = {
        "privateKey": SSH_PRIVATE,
        "publicKey": SSH_PUBLIC,
        "keyFingerprint": "SHA256:madeupfingerprint",
    }
    return {"object": "item", "type": 5, "name": SSH_ITEM, "sshKey": key | fields}


def assert_no_key_text(error, capfd):
    shown = str(error.value) + "".join(traceback.format_exception(error.value))
    captured = capfd.readouterr()
    shown += captured.out + captured.err
    for secret in [
        "madeupprivatebody",
        "madeuppublicbody",
        "madeupfingerprint",
        "madeuploginpassword",
    ]:
        assert secret not in shown


@pytest.mark.parametrize(
    "stored", [SSH_PRIVATE, SSH_PRIVATE + "\n"], ids=["bare", "newline"]
)
def test_ssh_key_item_returns_its_private_key_ending_in_one_newline(
    vault, monkeypatch, stored
):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([ssh_item(privateKey=stored)]))
    assert call(SSH_ITEM, ssh_key="private") == SSH_PRIVATE + "\n"
    assert [entry["argv"] for entry in calls(vault)] == [
        ["list", "items", "--search", SSH_ITEM]
    ]


def test_ssh_key_item_returns_its_public_key_as_stored(vault, monkeypatch):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([ssh_item()]))
    assert call(SSH_ITEM, ssh_key="public") == SSH_PUBLIC


@pytest.mark.parametrize("ssh_key", ["private", "public"])
def test_ssh_key_refuses_a_login_item(vault, capfd, ssh_key):
    session_file(vault)
    with pytest.raises(AnsibleLookupError) as error:
        call(ssh_key=ssh_key)
    assert str(error.value) == (
        f"Vault lookup failed for item {ITEM!r} using runtime session file; run vu."
    )
    shown = str(error.value) + "".join(traceback.format_exception(error.value))
    captured = capfd.readouterr()
    shown += captured.out + captured.err
    assert all(
        value not in shown for value in ["pw-hub-1", "prom-user-1", HASH, "token-1"]
    )


@pytest.mark.parametrize(
    "item",
    [
        {"object": "item", "type": 5, "name": SSH_ITEM},
        {"object": "item", "type": 5, "name": SSH_ITEM, "sshKey": None},
        {"object": "item", "type": 5, "name": SSH_ITEM, "sshKey": SSH_PRIVATE},
        ssh_item(privateKey=""),
        ssh_item(privateKey=None),
        ssh_item(privateKey=["madeupprivatebodyline1"]),
        {
            "object": "item",
            "type": 5,
            "name": SSH_ITEM,
            "sshKey": {"publicKey": SSH_PUBLIC},
        },
        ssh_item() | {"type": 1},
        {
            "object": "item",
            "name": SSH_ITEM,
            "sshKey": ssh_item()["sshKey"],
        },
    ],
    ids=[
        "no-sshKey",
        "null-sshKey",
        "text-sshKey",
        "empty-private",
        "null-private",
        "list-private",
        "missing-private",
        "login-type",
        "no-type",
    ],
)
def test_ssh_key_refuses_an_item_without_a_private_key(vault, monkeypatch, capfd, item):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([item | {"login": SSH_LOGIN}]))
    with pytest.raises(AnsibleLookupError) as error:
        call(SSH_ITEM, ssh_key="private")
    assert str(error.value) == (
        f"Vault lookup failed for item {SSH_ITEM!r} using runtime session file; run vu."
    )
    assert_no_key_text(error, capfd)
    assert len(calls(vault)) == 1


@pytest.mark.parametrize(
    "fields",
    [{"publicKey": ""}, {"publicKey": None}, {"publicKey": 5}],
    ids=["empty", "null", "number"],
)
def test_ssh_key_refuses_an_item_without_a_public_key(
    vault, monkeypatch, capfd, fields
):
    session_file(vault)
    item = ssh_item(**fields) | {"login": SSH_LOGIN}
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([item]))
    with pytest.raises(AnsibleLookupError) as error:
        call(SSH_ITEM, ssh_key="public")
    assert str(error.value) == (
        f"Vault lookup failed for item {SSH_ITEM!r} using runtime session file; run vu."
    )
    assert_no_key_text(error, capfd)


@pytest.mark.parametrize(
    "options",
    [
        {"ssh_key": True},
        {"ssh_key": ["private"]},
        {"ssh_key": ""},
        {"ssh_key": "both"},
        {"ssh_key": "Private"},
        {"ssh_key": "private", "field": "hash"},
        {"ssh_key": "private", "login": "username"},
        {"ssh_key": "public", "login": "password"},
    ],
    ids=[
        "true",
        "list",
        "empty",
        "both",
        "capital",
        "with-field",
        "with-login-username",
        "with-login-password",
    ],
)
def test_ssh_key_selector_is_checked_before_cli(vault, monkeypatch, options):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([ssh_item()]))
    with pytest.raises(AnsibleLookupError) as error:
        call(SSH_ITEM, **options)
    assert SSH_ITEM in str(error.value) and "run vu" in str(error.value)
    assert calls(vault) == []


def test_login_lookup_of_an_ssh_key_item_still_fails(vault, monkeypatch, capfd):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([ssh_item()]))
    with pytest.raises(AnsibleLookupError) as error:
        call(SSH_ITEM)
    assert_no_key_text(error, capfd)


def run_become_play(vault, tmp_path, monkeypatch, *, verbose=False):
    inventory_dir = tmp_path / "inventory"
    inventory_dir.mkdir()
    (inventory_dir / "hosts.ini").write_text(
        "alpha ansible_connection=local\nbeta ansible_connection=local\n"
    )
    (inventory_dir / "group_vars").mkdir()
    (inventory_dir / "group_vars" / "all.yml").write_text(
        (ANSIBLE / "group_vars" / "all.yml").read_text()
    )
    items = {}
    for host in ("alpha", "beta"):
        name = f"keepbreath0 sudo ({host})"
        items[name] = {
            "object": "item",
            "name": name,
            "login": {"username": "admin", "password": f"pw-{host}-1"},
            "fields": [{"name": "hash", "value": "hash-1", "type": 1}],
        }
    foreign = [
        foreign_item(f"keepbreath0 sudo ({host}) old", "PLAY")
        for host in ("alpha", "beta")
    ]
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps([*items.values(), *foreign]))
    play = tmp_path / "play.yml"
    play.write_text(
        "- name: Fetch the become password\n"
        "  hosts: all\n"
        "  gather_facts: false\n"
        "  become: false\n"
        "  roles: [become_password]\n"
        "- hosts: all\n"
        "  gather_facts: false\n"
        "  become: false\n"
        "  tasks:\n"
        "    - name: Read the stored password three times\n"
        "      ansible.builtin.assert:\n"
        "        that:\n"
        "          - ansible_become_password == ('pw-' ~ inventory_hostname ~ '-1')\n"
        "          - ansible_become_password == ('pw-' ~ inventory_hostname ~ '-1')\n"
        "          - ansible_become_password == ('pw-' ~ inventory_hostname ~ '-1')\n"
        "      no_log: true\n"
    )
    environment = {
        key: os.environ[key]
        for key in ("PATH", "HOME", "XDG_RUNTIME_DIR", "FAKE_BW_LOG", "FAKE_BW_ITEMS")
    }
    environment["ANSIBLE_CONFIG"] = str(ANSIBLE / "ansible.cfg")
    environment["ANSIBLE_NOCOLOR"] = "1"
    command = [
        "ansible-playbook",
        "-i",
        str(inventory_dir / "hosts.ini"),
        str(play),
        "--limit",
        "all",
    ]
    if verbose:
        command += ["-vvv", "--check", "--diff"]
    return subprocess.run(
        command, cwd=ANSIBLE, env=environment, capture_output=True, text=True
    )


@pytest.mark.parametrize("verbose", [False, True])
def test_become_play_reads_once_per_host_and_redacts(
    vault, tmp_path, monkeypatch, verbose
):
    session_file(vault)
    result = run_become_play(vault, tmp_path, monkeypatch, verbose=verbose)
    shown = result.stdout + result.stderr
    assert result.returncode == 0, shown
    assert "failed=0" in shown
    assert all(
        value not in shown
        for value in [
            "pw-alpha-1",
            "pw-beta-1",
            "key-file-1",
            "FOREIGN-PLAY-password",
            "FOREIGN-PLAY-username",
            "FOREIGN-PLAY-field",
        ]
    )
    assert sorted(entry["argv"] for entry in calls(vault)) == [
        ["list", "items", "--search", "keepbreath0 sudo (alpha)"],
        ["list", "items", "--search", "keepbreath0 sudo (beta)"],
    ]


def test_become_play_stops_on_missing_session(vault, tmp_path, monkeypatch):
    result = run_become_play(vault, tmp_path, monkeypatch)
    shown = result.stdout + result.stderr
    assert result.returncode != 0
    assert "keepbreath0 sudo (alpha)" in shown and "run vu" in shown
    assert "Read the stored password three times" not in shown
    assert calls(vault) == []


def run_scope_play(vault, tmp_path, monkeypatch, *, hosts="alpha:beta", flags=()):
    inventory_dir = tmp_path / "inventory"
    inventory_dir.mkdir()
    (inventory_dir / "hosts.ini").write_text(
        "alpha ansible_connection=local\nbeta ansible_connection=local\ngamma ansible_connection=local\n"
    )
    (inventory_dir / "group_vars").mkdir()
    (inventory_dir / "group_vars" / "all.yml").write_text(
        (ANSIBLE / "group_vars" / "all.yml").read_text()
    )
    items = {}
    for host in ("alpha", "beta", "gamma"):
        name = f"keepbreath0 sudo ({host})"
        items[name] = {
            "object": "item",
            "name": name,
            "login": {"username": "admin", "password": f"pw-{host}-1"},
            "fields": [],
        }
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps(list(items.values())))
    session_file(vault)
    play = tmp_path / "play.yml"
    play.write_text(
        "- name: Fetch the become password\n"
        f"  hosts: {hosts}\n"
        "  gather_facts: false\n"
        "  become: false\n"
        "  roles: [become_password]\n"
        f"- hosts: {hosts}\n"
        "  gather_facts: false\n"
        "  become: false\n"
        "  tasks:\n"
        "    - ansible.builtin.debug:\n"
        "        msg: reached {{ inventory_hostname }}\n"
    )
    environment = {
        key: os.environ[key]
        for key in ("PATH", "HOME", "XDG_RUNTIME_DIR", "FAKE_BW_LOG", "FAKE_BW_ITEMS")
    }
    environment.update(ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"), ANSIBLE_NOCOLOR="1")
    return subprocess.run(
        ["ansible-playbook", "-i", str(inventory_dir / "hosts.ini"), str(play), *flags],
        cwd=ANSIBLE,
        env=environment,
        capture_output=True,
        text=True,
    )


@pytest.mark.parametrize(
    ("hosts", "flags", "expected", "refused"),
    [
        ("alpha", (), ("alpha",), False),
        ("alpha:beta", ("--limit", "alpha:beta"), ("alpha", "beta"), False),
        ("alpha:beta", (), (), True),
        ("alpha:beta", ("--limit", "all"), ("alpha", "beta"), False),
        ("alpha:beta", ("--check",), (), True),
        (
            "alpha:beta",
            ("--check", "--diff", "--limit", "alpha:beta"),
            ("alpha", "beta"),
            False,
        ),
    ],
)
def test_become_play_scope(
    vault, tmp_path, monkeypatch, hosts, flags, expected, refused
):
    result = run_scope_play(vault, tmp_path, monkeypatch, hosts=hosts, flags=flags)
    shown = result.stdout + result.stderr
    if refused:
        assert result.returncode != 0, shown
        assert (
            "This run would reach 2 machines (alpha, beta) without --limit. Pass --limit with the machines you mean, or --limit all for every machine."
            in shown
        )
        assert calls(vault) == []
        assert "reached alpha" not in shown and "reached beta" not in shown
    else:
        assert result.returncode == 0, shown
        for host in expected:
            assert f"reached {host}" in shown
        assert sorted(entry["argv"] for entry in calls(vault)) == sorted(
            ["list", "items", "--search", f"keepbreath0 sudo ({host})"]
            for host in expected
        )
        assert all(f"pw-{host}-1" not in shown for host in ("alpha", "beta", "gamma"))
        for host in ("alpha", "beta", "gamma"):
            if host not in expected:
                assert f"reached {host}" not in shown


def listed_plays(path):
    environment = {key: os.environ[key] for key in ("PATH", "HOME")}
    environment.update(ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"), ANSIBLE_NOCOLOR="1")
    result = subprocess.run(
        ["ansible-playbook", str(path), "--list-hosts"],
        cwd=ANSIBLE,
        env=environment,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    plays = []
    for block in re.split(r"(?=^  play #\d+ )", result.stdout, flags=re.MULTILINE)[1:]:
        name = re.search(r"^  play #\d+ \([^)]*\): ([^\t\n]+)", block).group(1)
        count = int(re.search(r"^    hosts \((\d+)\):", block, re.MULTILINE).group(1))
        hosts = set(re.findall(r"^      (\S+)$", block, re.MULTILINE))
        assert len(hosts) == count, block
        plays.append((name, hosts))
    assert plays, result.stdout
    return plays


def test_real_playbooks_fetch_only_their_play_hosts():
    paths = sorted((ANSIBLE / "playbooks").glob("*.yml"))
    assert paths
    for path in paths:
        plays = listed_plays(path)
        fetches = [
            hosts for name, hosts in plays if name == "Fetch the become password"
        ]
        others = [
            (name, hosts)
            for name, hosts in plays
            if name != "Fetch the become password"
        ]
        assert fetches, path
        combined = set().union(*(hosts for _, hosts in others))
        assert all(hosts == combined for hosts in fetches), path
        if len(combined) > 1:
            assert plays[0][0] == "Fetch the become password", path
        if path.name == "hub.yml":
            assert all(hosts == {"hub"} for _, hosts in plays)


def test_every_vault_read_uses_the_repository_lookup():
    legacy = [
        str(path.relative_to(ANSIBLE))
        for path in ANSIBLE.rglob("*")
        if path.is_file()
        and path.suffix in {".yml", ".j2"}
        and (
            ("ansible.builtin.pipe'" + ", 'bw ") in path.read_text()
            or ("bw" + " unlock") in path.read_text()
        )
    ]
    assert legacy == []


VAULT_VALUES = {
    "group_vars/all.yml": ["ansible_become_password", "access_admin_password_hash"],
    "group_vars/droplets.yml": [
        "node_exporter_basic_auth_password",
        "node_exporter_basic_auth_hash",
        "podman_exporter_basic_auth_password",
        "podman_exporter_basic_auth_hash",
    ],
    "host_vars/vaultserv.yml": [
        "node_exporter_basic_auth_password",
        "node_exporter_basic_auth_hash",
        "podman_exporter_basic_auth_password",
        "podman_exporter_basic_auth_hash",
        "vaultwarden_backup_password",
        "vaultwarden_backup_restic_password",
    ],
    "host_vars/hub.yml": [
        "backup_server_logins",
        "backup_server_verify_password",
        "backup_server_verify_restic_password",
        "openbao_backup_password",
        "openbao_backup_restic_password",
        "b2_master_key_id",
        "b2_master_key",
    ],
    "roles/hub/tasks/alertmanager-verify.yml": ["hub_alertmanager_login"],
    "roles/hub/tasks/grafana-verify.yml": [
        "hub_grafana_admin_password",
        "hub_grafana_metrics_password",
    ],
    "roles/hub/tasks/ntfy-verify.yml": ["hub_ntfy_fields"],
    "roles/hub/tasks/prometheus-setup.yml": ["content"],
}
VAULT_TEMPLATES = [
    "roles/hub/templates/alertmanager-web.yml.j2",
    "roles/hub/templates/alertmanager-ntfy-token.j2",
    "roles/hub/templates/gatus-config.yaml.j2",
    "roles/hub/templates/grafana-admin-password.j2",
    "roles/hub/templates/grafana-datasources.yml.j2",
    "roles/hub/templates/grafana-prometheus-password.j2",
    "roles/hub/templates/ntfy-server.yml.j2",
    "roles/hub/templates/prometheus-alertmanager-password.j2",
]


def fixture_items():
    names = [
        "keepbreath0 sudo (alpha)",
        "node_exporter prometheus (alpha)",
        "podman_exporter prometheus (alpha)",
        "alertmanager prometheus (hub)",
        "grafana admin (hub)",
        "grafana prometheus (hub)",
        "github app grafana (hub)",
        "ntfy gatus (hub)",
        "github gatus (hub)",
        "ntfy alertmanager (hub)",
        "ntfy mark (hub)",
        "ntfy laptop (hub)",
        "ntfy alpha (hub)",
        "rclone verify (hub)",
        "rclone vaultserv (hub)",
        "Backblaze master key",
        "rclone web (hub)",
        "rclone mail (hub)",
        "rclone hub (hub)",
        "ntfy ticket-digest (hub)",
        "ntfy workstation (hub)",
    ]
    return {
        name: {
            "object": "item",
            "name": name,
            "login": {
                "username": "fixture-user-" + str(index),
                "password": "fixture-password-" + str(index),
            },
            "fields": [
                {"name": field, "value": f"fixture-{field}-{index}", "type": 1}
                for field in [
                    "hash",
                    "bcrypt",
                    "token",
                    "app_id",
                    "installation_id",
                    "private_key",
                    "restic",
                ]
            ],
        }
        for index, name in enumerate(names)
    }


def _render_context(vault, monkeypatch):
    session_file(vault)
    monkeypatch.setenv("FAKE_BW_ITEMS", json.dumps(list(fixture_items().values())))

    def lookup(plugin, term, **options):
        if plugin == "ansible.builtin.pipe":
            result = subprocess.run(
                shlex.split(term), capture_output=True, text=True, check=True
            )
            return result.stdout.rstrip("\n")
        assert plugin == "vault_secret"
        return call(term, **options)

    users = [
        {"name": "mark", "access": ["pages:ro", "tickets:ro"]},
        {"name": "laptop", "access": ["pages:wo"], "token": True},
        {"name": "gatus", "access": ["pages:wo"], "token": True},
        {"name": "alertmanager", "access": ["pages:wo"], "token": True},
    ]
    variables = {
        "lookup": lookup,
        "inventory_hostname": "alpha",
        "ansible_become": True,
        "item": {"name": "alpha"},
        "hub_ntfy_users": users,
        "hub_host_loopback": "127.0.0.1",
        "hub_prometheus_port": 9090,
        "hub_loki_port": 3100,
        "hub_alertmanager_port": 9093,
        "hub_site_domain": "keepbreath.ing",
    }
    return variables


def _environment(native=False):
    kind = NativeEnvironment if native else Environment
    env = kind(
        undefined=ChainableUndefined, trim_blocks=True, keep_trailing_newline=True
    )
    env.filters["quote"] = shlex.quote
    env.filters["from_json"] = json.loads
    env.filters["items2dict"] = lambda entries, key_name, value_name: {
        entry[key_name]: entry[value_name] for entry in entries
    }
    env.filters["to_json"] = json.dumps
    env.filters["bool"] = bool
    return env


def _find_values(node, key):
    if isinstance(node, dict):
        for name, value in node.items():
            if name == key:
                yield value
            yield from _find_values(value, key)
    elif isinstance(node, list):
        for value in node:
            yield from _find_values(value, key)


def render_vault_file(path, source, variables):
    if path.endswith(".j2"):
        return _environment().from_string(source).render(variables)
    data = yaml.safe_load(source)
    env = _environment(native=True)

    def render_value(value):
        if isinstance(value, str):
            return env.from_string(value).render(variables)
        if isinstance(value, dict):
            return {key: render_value(item) for key, item in value.items()}
        if isinstance(value, list):
            return [render_value(item) for item in value]
        return value

    def has_lookup(value):
        if isinstance(value, str):
            return "bw get" in value or "vault_secret" in value
        if isinstance(value, dict):
            return any(has_lookup(item) for item in value.values())
        if isinstance(value, list):
            return any(has_lookup(item) for item in value)
        return False

    if path == "roles/hub/tasks/ntfy-verify.yml":
        fields = render_value(next(_find_values(data, "hub_ntfy_fields")))
        context = variables | {"hub_ntfy_fields": fields}
        return {
            "Authorization": env.from_string(
                next(_find_values(data, "Authorization"))
            ).render(context)
        }
    if path == "roles/hub/tasks/alertmanager-verify.yml":
        login = render_value(next(_find_values(data, "hub_alertmanager_login")))
        context = variables | {"hub_alertmanager_login": login}
        return {
            key: [
                env.from_string(value).render(context)
                for value in _find_values(data, key)
            ]
            for key in ("url_username", "url_password")
        }
    if path == "roles/hub/tasks/grafana-verify.yml":
        context = variables | {
            key: render_value(next(_find_values(data, key)))
            for key in VAULT_VALUES[path]
        }
        return {
            key: [
                env.from_string(value).render(context)
                for value in _find_values(data, key)
            ]
            for key in ("url_password", "stdin")
        }

    return {
        key: [
            render_value(value)
            for value in _find_values(data, key)
            if has_lookup(value)
        ]
        for key in VAULT_VALUES[path]
    }


@pytest.mark.parametrize("path", list(VAULT_VALUES) + VAULT_TEMPLATES)
def test_converted_file_preserves_baseline_render(path, vault, monkeypatch):
    variables = _render_context(vault, monkeypatch)
    expected = json.loads(
        (Path(__file__).parent / "expected_vault_render.json").read_text()
    )
    actual = render_vault_file(path, (ANSIBLE / path).read_text(), variables)
    assert actual == expected[path]


def test_ntfy_server_renders_the_ticket_digest_user_from_the_role_defaults(
    vault, monkeypatch
):
    path = "roles/hub/templates/ntfy-server.yml.j2"
    defaults = yaml.safe_load((ANSIBLE / "roles/hub/defaults/main.yml").read_text())
    variables = _render_context(vault, monkeypatch) | {
        "hub_ntfy_users": defaults["hub_ntfy_users"]
    }

    rendered = yaml.safe_load(
        render_vault_file(path, (ANSIBLE / path).read_text(), variables)
    )

    assert {
        key: [entry for entry in rendered[key] if entry.startswith("ticket-digest:")]
        for key in ("auth-users", "auth-access", "auth-tokens")
    } == {
        "auth-users": ["ticket-digest:fixture-bcrypt-19:user"],
        "auth-access": ["ticket-digest:tickets:wo"],
        "auth-tokens": ["ticket-digest:fixture-token-19"],
    }


def test_ntfy_server_renders_the_workstation_user_from_the_role_defaults(
    vault, monkeypatch
):
    path = "roles/hub/templates/ntfy-server.yml.j2"
    defaults = yaml.safe_load((ANSIBLE / "roles/hub/defaults/main.yml").read_text())
    variables = _render_context(vault, monkeypatch) | {
        "hub_ntfy_users": defaults["hub_ntfy_users"]
    }

    rendered = yaml.safe_load(
        render_vault_file(path, (ANSIBLE / path).read_text(), variables)
    )

    assert {
        key: [entry for entry in rendered[key] if entry.startswith("workstation:")]
        for key in ("auth-users", "auth-access", "auth-tokens")
    } == {
        "auth-users": ["workstation:fixture-bcrypt-20:user"],
        "auth-access": ["workstation:pages:wo", "workstation:tickets:wo"],
        "auth-tokens": ["workstation:fixture-token-20"],
    }
