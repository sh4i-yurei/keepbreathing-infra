"""Check the EngineServ TCP serve entry through Ansible and a stateful fake."""

import json
import os
from pathlib import Path
import re
import subprocess

import pytest


ANSIBLE = Path(__file__).resolve().parents[1]
FAKE = Path(__file__).parent / "lib" / "fake-tailscale"


@pytest.mark.parametrize(
    ("status", "check", "static", "expected_calls", "expected_rc"),
    [
        ({}, False, False, 1, 0),
        (
            {
                "TCP": {
                    "5432": {"TCPForward": "127.0.0.1:5432"},
                    "55434": {"TCPForward": "127.0.0.1:55433"},
                }
            },
            False,
            False,
            0,
            0,
        ),
        ({}, True, False, 0, 0),
        ({}, False, True, 1, 2),
    ],
)
def test_tcp_forward(
    tmp_path: Path,
    status: dict,
    check: bool,
    static: bool,
    expected_calls: int,
    expected_rc: int,
) -> None:
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    (fake_bin / "tailscale").symlink_to(FAKE)
    status_file = tmp_path / "status.json"
    original = json.dumps(status, indent=2) + "\n"
    status_file.write_text(original)
    calls = tmp_path / "calls"
    playbook = tmp_path / "serve.yml"
    playbook.write_text(
        "---\n- hosts: localhost\n  connection: local\n  become: false\n  gather_facts: false\n"
        "  environment:\n    PATH: " + str(fake_bin) + ":" + os.environ["PATH"] + "\n"
        "    FAKE_TAILSCALE_STATUS: " + str(status_file) + "\n"
        "    FAKE_TAILSCALE_CALLS: " + str(calls) + "\n"
        "    FAKE_TAILSCALE_STATIC: '" + ("1" if static else "0") + "'\n"
        "  tasks:\n    - ansible.builtin.import_role:\n"
        "        name: engineserv\n        tasks_from: tailscale-tcp\n"
        "    - ansible.builtin.import_role:\n"
        "        name: engineserv\n        tasks_from: tailscale-tcp-verify\n"
    )
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env["PATH"] = str(fake_bin) + ":" + env["PATH"]
    env.update(ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"), ANSIBLE_NOCOLOR="1")
    args = ["ansible-playbook", "-i", "localhost,", str(playbook)]
    if check:
        args.append("--check")
    result = subprocess.run(args, cwd=ANSIBLE, env=env, capture_output=True, text=True)
    output = result.stdout + result.stderr
    assert result.returncode == expected_rc, output
    recap = re.search(
        r"localhost\s+:.*changed=(\d+).*failed=(\d+).*skipped=(\d+)", output
    )
    assert recap is not None, output
    changed, failed, skipped = map(int, recap.groups())
    if static:
        assert failed == 1, output
        assert status_file.read_text() == original
    else:
        assert failed == 0, output
        if check:
            assert skipped > 0, output
            assert re.search(
                r"TASK \[engineserv : Require the PostgreSQL TCP forward\][^\n]*\n"
                r"skipping: \[localhost\]",
                output,
            ), output
        elif status:
            assert changed == 0, output
        else:
            assert changed > 0, output
    if check:
        assert "Would forward tailnet TCP 5432 to 127.0.0.1:5432" in output
    if static:
        assert (
            "engineserv: tailscale serve does not forward TCP 5432 to 127.0.0.1:5432"
            in output
        )
    assert (calls.read_text().splitlines() if calls.exists() else []) == [
        "serve --bg --yes --tcp=5432 tcp://127.0.0.1:5432"
    ] * expected_calls
    if status and not static:
        assert status_file.read_text() == original
