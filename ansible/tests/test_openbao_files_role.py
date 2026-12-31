"""The secret-file role validates every set before changing the machine."""

import json
import os
from pathlib import Path
import re
import subprocess

import pytest
import yaml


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


NEEDS_ROOT = {
    "Enable each fetch unit",
    "See whether the fetcher is installed",
    "Check the current files without reading their values",
}
STARTED = 1000


def decide(
    tmp_path, *, check_mode, state=("inactive", "success", 5), reload="no", written={}
):
    """Run the role's own tasks from reading the last run to starting the fetch.

    The installed files live under tmp_path, systemctl is a stand-in that records its calls,
    and nothing changed in this run and the files pass their check.
    """
    tasks = yaml.safe_load((ANSIBLE / "roles/openbao_files/tasks/main.yml").read_text())
    names = [task["name"] for task in tasks]
    first = names.index("Install each AppRole's fetch unit") + 1
    last = names.index(
        "Start each required fetch without waiting for a failed start command"
    )
    chosen = json.dumps(
        [task for task in tasks[first : last + 1] if task["name"] not in NEEDS_ROOT]
    )
    files = {
        "program": tmp_path / "openbao-files",
        "map": tmp_path / "maps" / "first.json",
        "unit": tmp_path / "units" / "openbao-files-first.service",
    }
    for installed, moved in [
        ("/usr/local/libexec/openbao-files", files["program"]),
        ("/etc/openbao-files/", f"{files['map'].parent}/"),
        ("/etc/systemd/system/", f"{files['unit'].parent}/"),
    ]:
        chosen = chosen.replace(installed, str(moved))
    for name, file in files.items():
        file.parent.mkdir(exist_ok=True)
        file.write_text(name)
        os.utime(file, (written.get(name, STARTED - 10),) * 2)
    calls = tmp_path / "calls"
    calls.write_text("")
    show = (
        f"ActiveState={state[0]}\\nResult={state[1]}\\n"
        f"ExecMainStartTimestampMonotonic={state[2]}\\n"
        f"ExecMainStartTimestamp=@{STARTED}\\nNeedDaemonReload={reload}\\n"
    )
    systemctl = tmp_path / "systemctl"
    systemctl.write_text(
        f'#!/bin/sh\necho "$*" >>{calls}\ncase "$*" in *show*) printf \'{show}\';; esac\n'
    )
    systemctl.chmod(0o755)
    unchanged = {"changed": False, "results": [{"changed": False, "rc": 0}]}
    play = tmp_path / "decide.yml"
    play.write_text(
        json.dumps(
            [
                {
                    "hosts": "localhost",
                    "connection": "local",
                    "gather_facts": False,
                    "become": False,
                    "vars": {
                        "openbao_files_sets": [GOOD],
                        "openbao_files_program": unchanged,
                        "openbao_files_configs": unchanged,
                        "openbao_files_units": unchanged,
                        "openbao_files_checks": unchanged,
                    },
                    "tasks": json.loads(chosen),
                }
            ]
        )
    )
    result = subprocess.run(
        ["ansible-playbook", "-i", "localhost,", str(play)] + ["--check"] * check_mode,
        cwd=ANSIBLE,
        env={
            "PATH": f"{tmp_path}:{os.environ['PATH']}",
            "HOME": os.environ["HOME"],
            "ANSIBLE_CONFIG": str(ANSIBLE / "ansible.cfg"),
            "ANSIBLE_NOCOLOR": "1",
            "ANSIBLE_LOCAL_TEMP": str(tmp_path),
        },
        text=True,
        capture_output=True,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    ran = calls.read_text().splitlines()
    named = "Would start openbao-files-first.service" in result.stdout
    started = "restart --no-block openbao-files-first.service" in ran
    assert not (check_mode and (started or "daemon-reload" in ran)), ran
    return (named if check_mode else started), "daemon-reload" in ran


@pytest.mark.parametrize(
    "state,needed",
    [
        (("activating", "exit-code", 5), True),
        (("failed", "exit-code", 5), True),
        (("inactive", "success", 0), True),
        (("inactive", "success", 5), False),
    ],
)
@pytest.mark.parametrize("check_mode", [True, False])
def test_a_set_whose_last_run_did_not_end_well_is_started_or_named(
    tmp_path, check_mode, state, needed
):
    assert decide(tmp_path, check_mode=check_mode, state=state)[0] is needed


@pytest.mark.parametrize(
    "written,needed",
    [
        ({"program": STARTED + 1}, True),
        ({"map": STARTED + 1}, True),
        ({"unit": STARTED + 1}, True),
        (
            {"program": STARTED + 0.9, "map": STARTED + 0.9, "unit": STARTED + 0.9},
            False,
        ),
        ({}, False),
    ],
)
@pytest.mark.parametrize("check_mode", [True, False])
def test_a_file_written_after_the_last_start_needs_a_new_one(
    tmp_path, check_mode, written, needed
):
    """A run that wrote a file and broke off before the restart is caught by the next one."""
    assert decide(tmp_path, check_mode=check_mode, written=written)[0] is needed


@pytest.mark.parametrize(
    "check_mode,reload,reloaded",
    [(False, "yes", True), (False, "no", False), (True, "yes", False)],
)
def test_a_unit_systemd_has_not_reread_is_reloaded(
    tmp_path, check_mode, reload, reloaded
):
    assert decide(tmp_path, check_mode=check_mode, reload=reload)[1] is reloaded
