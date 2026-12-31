"""Check that the role turns EngineServ's tailnet forward off, through Ansible and a stateful fake."""

import json
import os
from pathlib import Path
import re
import subprocess

import pytest


ANSIBLE = Path(__file__).resolve().parents[1]
FAKE = Path(__file__).parent / "lib" / "fake-tailscale"
OFF = "serve --tcp=5432 off"
STILL_FORWARDS = "engineserv: tailscale serve still forwards TCP 5432"
ENTRY = {"TCPForward": "127.0.0.1:5432"}
ELSEWHERE = {"TCPForward": "100.64.0.9:6000"}
OTHER = {"TCPForward": "127.0.0.1:55433"}


def run_role(
    tmp_path: Path, status: dict, *, check: bool = False, static: bool = False
) -> tuple[subprocess.CompletedProcess[str], int, str, list[str]]:
    """Run the two forward steps; return the run, its change count, the status and calls."""
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    (fake_bin / "tailscale").symlink_to(FAKE)
    status_file = tmp_path / "status.json"
    status_file.write_text(json.dumps(status, indent=2) + "\n")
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
    recap = re.search(r"localhost\s+:.*changed=(\d+)", output)
    assert recap is not None, output
    made = calls.read_text().splitlines() if calls.exists() else []
    return result, int(recap.group(1)), status_file.read_text(), made


@pytest.mark.parametrize(
    ("status", "remaining"),
    [
        ({"TCP": {"5432": ENTRY, "55434": OTHER}}, {"TCP": {"55434": OTHER}}),
        ({"TCP": {"5432": ELSEWHERE}}, {}),
    ],
    ids=["beside-another-entry", "points-elsewhere"],
)
def test_entry_is_turned_off(tmp_path: Path, status: dict, remaining: dict) -> None:
    result, changed, after, calls = run_role(tmp_path, status)
    assert calls == [OFF], result.stdout + result.stderr
    assert result.returncode == 0, result.stdout + result.stderr
    assert json.loads(after) == remaining
    assert changed == 1


@pytest.mark.parametrize(
    "status",
    [{}, {"TCP": {"55434": OTHER}}],
    ids=["empty-status", "other-entry-only"],
)
def test_without_the_entry_nothing_happens(tmp_path: Path, status: dict) -> None:
    result, changed, after, calls = run_role(tmp_path, status)
    assert calls == [], result.stdout + result.stderr
    assert result.returncode == 0, result.stdout + result.stderr
    assert json.loads(after) == status
    assert changed == 0


def test_entry_that_stays_fails_the_run(tmp_path: Path) -> None:
    status = {"TCP": {"5432": ENTRY}}
    result, _, after, calls = run_role(tmp_path, status, static=True)
    assert result.returncode == 2, result.stdout + result.stderr
    assert STILL_FORWARDS in result.stdout + result.stderr
    assert calls == [OFF]
    assert json.loads(after) == status


def test_dry_run_reports_and_changes_nothing(tmp_path: Path) -> None:
    status = {"TCP": {"5432": ENTRY}}
    result, changed, after, calls = run_role(tmp_path, status, check=True)
    assert "Would turn off tailnet TCP 5432" in result.stdout, result.stdout
    assert result.returncode == 0, result.stdout + result.stderr
    assert calls == []
    assert json.loads(after) == status
    assert changed == 1
