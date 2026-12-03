"""Check EngineServ database verifier validation through the role entry point."""

import json
import os
from pathlib import Path
import subprocess

import pytest


ANSIBLE = Path(__file__).resolve().parents[1]
VERIFIER = (
    "SCRAM-SHA-256$4096:9sQF7GUrv6Ab5t5/byJlZg==$"
    "W6LKiO5KrkehVEiBEy8nfFmcycQvsmn4AOrZYXbpUIE=:"
    "Nqd3cJNIKRalIW8KFbHD92piwCdOm7P2/o9bv0orVNs="
)
NAMES = ("engine_migrate", "engine_runtime", "engine_inbox", "engine_backup")


@pytest.mark.parametrize(
    ("replacement", "message", "forbidden"),
    [
        ({}, None, None),
        (
            {"engine_inbox": "correct-horse-battery"},
            "engineserv_database_verifiers.engine_inbox is not a SCRAM-SHA-256 verifier",
            "correct-horse-battery",
        ),
        (
            {"engine_runtime": VERIFIER + "'"},
            "engineserv_database_verifiers.engine_runtime is not a SCRAM-SHA-256 verifier",
            VERIFIER + "'",
        ),
        (
            {"engine_runtime": "bad-runtime", "engine_backup": "bad-backup"},
            "engineserv_database_verifiers.engine_runtime is not a SCRAM-SHA-256 verifier",
            "bad-runtime",
        ),
        (
            {"engine_backup": None},
            "engineserv_database_verifiers must name exactly",
            None,
        ),
        (
            {"engine_admin": VERIFIER},
            "engineserv_database_verifiers must name exactly",
            None,
        ),
    ],
)
def test_verifier_inputs(
    tmp_path: Path,
    replacement: dict[str, str | None],
    message: str | None,
    forbidden: str | None,
) -> None:
    values = {name: VERIFIER for name in NAMES}
    for key, value in replacement.items():
        if value is None:
            del values[key]
        else:
            values[key] = value
    result = run(tmp_path, values)
    output = result.stdout + result.stderr
    assert result.returncode == (2 if message else 0), output
    if message:
        assert "engineserv: " + message in output
    if forbidden:
        assert forbidden not in output


@pytest.mark.parametrize("value", ["not-a-mapping", None])
def test_reject_non_mapping(tmp_path: Path, value: str | None) -> None:
    result = run(tmp_path, value)
    output = result.stdout + result.stderr
    assert result.returncode == 2, output
    assert "engineserv: engineserv_database_verifiers is not a mapping" in output
    assert "not-a-mapping" not in output


def run(tmp_path: Path, value: object) -> subprocess.CompletedProcess[str]:
    playbook = tmp_path / "inputs.yml"
    playbook.write_text(
        "---\n- hosts: localhost\n  connection: local\n  gather_facts: false\n"
        "  become: false\n  tasks:\n    - ansible.builtin.import_role:\n"
        "        name: engineserv\n        tasks_from: inputs\n"
    )
    vars_file = tmp_path / "vars.json"
    vars_file.write_text(
        json.dumps({} if value is None else {"engineserv_database_verifiers": value})
    )
    vars_file.chmod(0o600)
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"), ANSIBLE_NOCOLOR="1")
    return subprocess.run(
        ["ansible-playbook", "-i", "localhost,", str(playbook), "-e", f"@{vars_file}"],
        cwd=ANSIBLE,
        env=env,
        capture_output=True,
        text=True,
    )
