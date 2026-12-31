"""Exercise the stateful Tailscale fake through its command interface."""

import json
import os
from pathlib import Path
import subprocess


FAKE = Path(__file__).parent / "lib" / "fake-tailscale"


def test_status_ip_forward_and_reset(tmp_path: Path) -> None:
    status = tmp_path / "status.json"
    calls = tmp_path / "calls"
    status.write_text("{}\n")
    env = os.environ.copy()
    env.update(FAKE_TAILSCALE_STATUS=str(status), FAKE_TAILSCALE_CALLS=str(calls))

    def call(*args: str, static: bool = False) -> subprocess.CompletedProcess[str]:
        scoped = env | ({"FAKE_TAILSCALE_STATIC": "1"} if static else {})
        return subprocess.run(
            [str(FAKE), *args], env=scoped, capture_output=True, text=True
        )

    assert call("serve", "status", "--json").stdout == "{}\n"
    assert call("ip").stdout == "100.107.182.46\nfd7a:115c:a1e0::1331:b62f\n"
    assert not calls.exists()
    args = ("serve", "--bg", "--yes", "--tcp=5432", "tcp://127.0.0.1:5432")
    assert call(*args).returncode == 0
    expected = {"TCP": {"5432": {"TCPForward": "127.0.0.1:5432"}}}
    assert status.read_text() == json.dumps(expected, indent=2) + "\n"
    assert calls.read_text().splitlines() == [" ".join(args)]
    status.write_text("{}\n")
    assert call(*args, static=True).returncode == 0
    assert status.read_text() == "{}\n"
    reset = call("serve", "reset")
    assert reset.returncode == 2
    assert reset.stderr == "fake-tailscale: unsupported arguments: serve reset\n"
    assert calls.read_text().splitlines() == [
        " ".join(args),
        " ".join(args),
        "serve reset",
    ]


def test_off_removes_one_entry(tmp_path: Path) -> None:
    status = tmp_path / "status.json"
    calls = tmp_path / "calls"
    entry = {"TCPForward": "127.0.0.1:5432"}
    other = {"TCPForward": "127.0.0.1:55433"}
    status.write_text(json.dumps({"TCP": {"5432": entry, "55434": other}}) + "\n")
    env = os.environ.copy()
    env.update(FAKE_TAILSCALE_STATUS=str(status), FAKE_TAILSCALE_CALLS=str(calls))

    def off(port: str, static: bool = False) -> subprocess.CompletedProcess[str]:
        scoped = env | ({"FAKE_TAILSCALE_STATIC": "1"} if static else {})
        return subprocess.run(
            [str(FAKE), "serve", f"--tcp={port}", "off"],
            env=scoped,
            capture_output=True,
            text=True,
        )

    before = status.read_text()
    assert off("5432", static=True).returncode == 0
    assert status.read_text() == before
    assert off("5432").returncode == 0
    assert json.loads(status.read_text()) == {"TCP": {"55434": other}}
    assert off("55434").returncode == 0
    assert json.loads(status.read_text()) == {}
    missing = off("5432")
    assert missing.returncode == 1
    assert missing.stderr == "fake-tailscale: no serve entry for TCP 5432\n"
    assert calls.read_text().splitlines() == [
        "serve --tcp=5432 off",
        "serve --tcp=5432 off",
        "serve --tcp=55434 off",
        "serve --tcp=5432 off",
    ]


def test_forward_merges_other_port(tmp_path: Path) -> None:
    status = tmp_path / "status.json"
    calls = tmp_path / "calls"
    status.write_text(
        json.dumps({"TCP": {"55434": {"TCPForward": "127.0.0.1:55433"}}}) + "\n"
    )
    env = os.environ.copy()
    env.update(FAKE_TAILSCALE_STATUS=str(status), FAKE_TAILSCALE_CALLS=str(calls))
    result = subprocess.run(
        [str(FAKE), "serve", "--bg", "--yes", "--tcp=55435", "tcp://127.0.0.1:55432"],
        env=env,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stderr
    assert json.loads(status.read_text()) == {
        "TCP": {
            "55434": {"TCPForward": "127.0.0.1:55433"},
            "55435": {"TCPForward": "127.0.0.1:55432"},
        }
    }
