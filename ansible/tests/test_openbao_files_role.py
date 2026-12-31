"""The secret-file role validates every set before changing the machine."""

import json
import os
from pathlib import Path
import re
import subprocess

import pytest


ANSIBLE = Path(__file__).resolve().parents[1]
GOOD = {
    "approle": "first",
    "account": "bltest",
    "container_uid": 10001,
    "mapped_uid": 999,
    "files": [{"name": "pgpass", "secret": "first/database-password"}],
}


def run_role(tmp_path, sets):
    play = tmp_path / "role.yml"
    play.write_text(
        "---\n- name: Try secret files\n  hosts: localhost\n  connection: local\n  gather_facts: false\n  become: false\n  roles: [openbao_files]\n"
    )
    args = tmp_path / "args.json"
    args.write_text(
        json.dumps(
            {"openbao_files_address": "https://bao.invalid", "openbao_files_sets": sets}
        )
    )
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(
        ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"),
        ANSIBLE_ROLES_PATH=str(ANSIBLE / "roles"),
        ANSIBLE_NOCOLOR="1",
        ANSIBLE_LOCAL_TEMP=str(tmp_path),
    )
    return subprocess.run(
        ["ansible-playbook", "-i", "localhost,", str(play), "-e", f"@{args}"],
        cwd=ANSIBLE,
        env=env,
        text=True,
        capture_output=True,
    )


def test_r1_empty_list_changes_nothing(tmp_path):
    result = run_role(tmp_path, [])
    assert result.returncode == 0, result.stdout + result.stderr
    assert "changed: [localhost]" not in result.stdout
    assert not any(path.name == "openbao-files" for path in tmp_path.rglob("*"))


@pytest.mark.parametrize(
    "change,reason",
    [
        ({"approle": "Bad_Name"}, "the name is not allowed"),
        ({"approle": "jev\n"}, "the name is not allowed"),
        ({"approle": "first"}, "is there twice"),
        ({"files": []}, "has no files"),
        (
            {"files": [{"name": "../x", "secret": "second/password"}]},
            "file ../x is not allowed",
        ),
        (
            {
                "files": [
                    {"name": "pgpass", "secret": "second/password"},
                    {"name": "pgpass", "secret": "second/password"},
                ]
            },
            "file pgpass is there twice",
        ),
        (
            {"files": [{"name": "pgpass", "secret": "second"}]},
            "secret second is not allowed",
        ),
        (
            {"files": [{"name": "pgpass", "secret": "second/a/b"}]},
            "secret second/a/b is not allowed",
        ),
        (
            {"files": [{"name": "pgpass", "secret": "/second/a"}]},
            "secret /second/a is not allowed",
        ),
        ({"files": [{"name": "pgpass\n", "secret": "second/password"}]}, "file pgpass"),
        (
            {"files": [{"name": "pgpass", "secret": "second/password\n"}]},
            "secret second/password",
        ),
        *[
            ({"container_uid": value}, "container_uid is not a uid")
            for value in (-1, 65536, 1.5, "x")
        ],
        *[
            ({"mapped_uid": value}, "mapped_uid is not a uid")
            for value in (-1, 65536, 1.5, "x")
        ],
        ({"container_uid": 998}, "container_uid is below mapped_uid"),
    ],
)
def test_r2_second_bad_set_fails_before_any_change(tmp_path, change, reason):
    second = {
        **GOOD,
        "approle": "second",
        "files": [{"name": "pgpass", "secret": "second/password"}],
        **change,
    }
    result = run_role(tmp_path, [GOOD, second])
    output = result.stdout + result.stderr
    assert result.returncode == 2, output
    assert f"openbao_files: {second['approle']}: {reason}" in output
    assert re.search(r"localhost\s+: .*changed=0", output)
