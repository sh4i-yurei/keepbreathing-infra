"""The engine's removal: hub AppRoles, EngineServ's retired names and the credentials play."""

import json
import os
from pathlib import Path
import subprocess

import pytest
import yaml


ANSIBLE = Path(__file__).resolve().parents[1]
PLAY_TITLE = "EngineServ's OpenBao credentials"


def load(path: str) -> object:
    return yaml.safe_load((ANSIBLE / path).read_text())


def credentials_play() -> dict:
    plays = load("playbooks/engineserv.yml")
    (play,) = [play for play in plays if play["name"] == PLAY_TITLE]
    return play


def test_hub_keeps_only_the_other_approles_and_no_engine_policies() -> None:
    hub = load("host_vars/hub.yml")
    assert [role["name"] for role in hub["hub_openbao_approles"]] == [
        "restore-check",
        "openbao-snapshot",
        "ticket-band",
        "grafana",
    ]
    assert not hub.get("openbao_policies")


def test_engineserv_retires_the_engine_names() -> None:
    host = load("host_vars/engineserv.yml")
    assert host["engineserv_jev_enabled"] is False
    assert (
        host["engineserv_openbao_approles"]
        == "{{ ['jev', 'jev-migrate', 'jev-read'] if engineserv_jev_enabled else [] }}"
    )
    assert host["engineserv_retired_openbao_approles"] == ["engine", "engine-migrate"]
    assert host["engineserv_retired_databases"] == ["engine"]
    assert host["engineserv_retired_logins"] == [
        "engine_migrate",
        "engine_runtime",
        "engine_inbox",
        "engine_backup",
    ]
    assert "engineserv_database_verifiers" not in host


def test_credentials_play_removes_retired_approles_after_an_overlap_check() -> None:
    tasks = credentials_play()["tasks"]
    removal = [
        index
        for index, task in enumerate(tasks)
        if task.get("ansible.builtin.include_role", {}).get("tasks_from")
        == "systemd-credential-absent"
    ]
    assert len(removal) == 1
    task = tasks[removal[0]]
    assert task["ansible.builtin.include_role"]["name"] == "openbao_config"
    assert "engineserv_retired_openbao_approles" in task["loop"]
    keep = [
        index
        for index, task in enumerate(tasks)
        if task.get("ansible.builtin.include_role", {}).get("tasks_from")
        == "systemd-credential"
    ]
    assert len(keep) == 1
    guards = [
        index for index, task in enumerate(tasks) if "ansible.builtin.assert" in task
    ]
    assert guards and guards[0] < min(keep[0], removal[0])


def test_absent_entry_point_is_declared_beside_systemd_credential() -> None:
    specs = load("roles/openbao_config/meta/argument_specs.yml")["argument_specs"]
    spec = specs["systemd-credential-absent"]
    assert list(spec["options"]) == ["openbao_config_credential_approle"]
    assert spec["options"]["openbao_config_credential_approle"]["required"] is True


def run_credentials_play(
    tmp_path: Path, extra: dict
) -> subprocess.CompletedProcess[str]:
    play = credentials_play()
    play["hosts"] = "localhost"
    play["connection"] = "local"
    play["become"] = False
    playbook = tmp_path / "credentials.yml"
    playbook.write_text(yaml.safe_dump([play]))
    vars_file = tmp_path / "vars.json"
    vars_file.write_text(json.dumps(extra))
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(
        ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"),
        ANSIBLE_ROLES_PATH=str(ANSIBLE / "roles"),
        ANSIBLE_NOCOLOR="1",
        ANSIBLE_LOCAL_TEMP=str(tmp_path),
    )
    return subprocess.run(
        ["ansible-playbook", "-i", "localhost,", str(playbook), "-e", f"@{vars_file}"],
        cwd=ANSIBLE,
        env=env,
        capture_output=True,
        text=True,
    )


@pytest.mark.parametrize(
    ("kept", "retired", "named"),
    [
        (["engine"], ["engine", "engine-migrate"], "engine"),
        (["engine-migrate", "ticket"], ["engine-migrate"], "engine-migrate"),
    ],
)
def test_an_approle_kept_and_retired_fails_before_either_loop(
    tmp_path: Path, kept: list[str], retired: list[str], named: str
) -> None:
    result = run_credentials_play(
        tmp_path,
        {
            "engineserv_openbao_approles": kept,
            "engineserv_retired_openbao_approles": retired,
        },
    )
    output = result.stdout + result.stderr
    assert result.returncode == 2, output
    assert (
        f"engineserv: AppRole {named} is in both engineserv_openbao_approles "
        "and engineserv_retired_openbao_approles"
    ) in output
    assert "systemd-credential" not in output


def test_disjoint_lists_pass_the_overlap_check(tmp_path: Path) -> None:
    result = run_credentials_play(
        tmp_path,
        {"engineserv_openbao_approles": [], "engineserv_retired_openbao_approles": []},
    )
    assert result.returncode == 0, result.stdout + result.stderr
