"""Check EngineServ's retired database and login names through the role entry point."""

import json
import os
from pathlib import Path
import subprocess

import pytest


ANSIBLE = Path(__file__).resolve().parents[1]


@pytest.mark.parametrize(
    ("variables", "message"),
    [
        ({}, None),
        (
            {
                "engineserv_retired_databases": ["engine", "_old_1"],
                "engineserv_retired_logins": ["engine_migrate", "engine_backup"],
            },
            None,
        ),
        (
            {"engineserv_retired_databases": ["postgres"]},
            "engineserv: retired database postgres is not allowed",
        ),
        (
            {"engineserv_retired_databases": ["template0"]},
            "engineserv: retired database template0 is not allowed",
        ),
        (
            {"engineserv_retired_databases": ["engine", "template1"]},
            "engineserv: retired database template1 is not allowed",
        ),
        (
            {"engineserv_retired_databases": ["Bad-Name"]},
            "engineserv: retired database Bad-Name is not allowed",
        ),
        (
            {"engineserv_retired_databases": ["1engine"]},
            "engineserv: retired database 1engine is not allowed",
        ),
        (
            {"engineserv_retired_logins": ["postgres"]},
            "engineserv: retired login postgres is not allowed",
        ),
        (
            {"engineserv_retired_logins": ["engine_migrate", "bad name"]},
            "engineserv: retired login bad name is not allowed",
        ),
        (
            {"engineserv_retired_logins": ["engine;DROP"]},
            "engineserv: retired login engine;DROP is not allowed",
        ),
        (
            {"engineserv_retired_databases": "engine"},
            "engineserv: engineserv_retired_databases is not a list",
        ),
        (
            {"engineserv_retired_logins": {"engine_migrate": 1}},
            "engineserv: engineserv_retired_logins is not a list",
        ),
    ],
)
def test_retired_name_inputs(
    tmp_path: Path, variables: dict[str, object], message: str | None
) -> None:
    result = run(tmp_path, variables)
    output = result.stdout + result.stderr
    assert result.returncode == (2 if message else 0), output
    if message:
        assert message in output


def test_a_trailing_newline_is_not_part_of_a_name(tmp_path: Path) -> None:
    result = run(tmp_path, {"engineserv_retired_logins": ["engine_migrate\n"]})
    assert result.returncode == 2, result.stdout + result.stderr
    assert "engineserv: retired login engine_migrate" in result.stdout + result.stderr


def run(tmp_path: Path, variables: dict[str, object]) -> subprocess.CompletedProcess[str]:
    playbook = tmp_path / "inputs.yml"
    playbook.write_text(
        "---\n- hosts: localhost\n  connection: local\n  gather_facts: false\n"
        "  become: false\n  tasks:\n    - ansible.builtin.import_role:\n"
        "        name: engineserv\n        tasks_from: inputs\n"
    )
    vars_file = tmp_path / "vars.json"
    vars_file.write_text(json.dumps(variables))
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"), ANSIBLE_NOCOLOR="1")
    return subprocess.run(
        ["ansible-playbook", "-i", "localhost,", str(playbook), "-e", f"@{vars_file}"],
        cwd=ANSIBLE,
        env=env,
        capture_output=True,
        text=True,
    )
