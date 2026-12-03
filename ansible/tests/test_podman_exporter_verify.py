"""Exercise the exporter role conditions in Ansible with recorded metrics."""

import json
import os
import subprocess
from pathlib import Path

import pytest
import yaml
from test_podman_container_states import HUB, R27

ANSIBLE = Path(__file__).resolve().parents[1]
ROLE_VERIFY = ANSIBLE / "roles/podman_exporter/tasks/verify.yml"
HUB_VERIFY = ANSIBLE / "roles/hub/tasks/podman-exporter-verify.yml"


def condition(path: Path, name: str, key: str) -> str:
    tasks = yaml.safe_load(path.read_text())[0]["block"]
    task = next(task for task in tasks if task["name"] == name)
    if key == "that":
        return task["ansible.builtin.assert"]["that"][0]
    return task[key]


def check(
    tmp_path: Path, expression: str, metrics: dict, expected: list[str], hub: bool
) -> bool:
    vars_path = tmp_path / "vars.json"
    vars_path.write_text(
        json.dumps(
            {
                "hub_podman_metrics" if hub else "podman_exporter_metrics": metrics,
                "hub_expected_containers"
                if hub
                else "podman_exporter_expected_containers": expected,
            }
        )
    )
    play_path = tmp_path / "check.yml"
    play_path.write_text(
        yaml.safe_dump(
            [
                {
                    "hosts": "localhost",
                    "connection": "local",
                    "gather_facts": False,
                    "become": False,
                    "vars_files": [str(vars_path)],
                    "tasks": [{"ansible.builtin.assert": {"that": [expression]}}],
                }
            ]
        )
    )
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(
        ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"),
        ANSIBLE_NOCOLOR="1",
        ANSIBLE_STDOUT_CALLBACK="ansible.posix.json",
        ANSIBLE_LOAD_CALLBACK_PLUGINS="1",
    )
    result = subprocess.run(
        ["ansible-playbook", "-i", "localhost,", str(play_path)],
        cwd=ANSIBLE,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    output = json.loads(result.stdout)
    answer = output["plays"][0]["tasks"][0]["hosts"]["localhost"]
    if result.returncode == 0:
        assert "failed" not in answer and answer["msg"] == "All assertions passed", (
            answer
        )
        return True
    assert result.returncode == 2 and answer["failed"] is True, (
        result.returncode,
        answer,
        result.stderr,
    )
    assert answer["msg"] == "Assertion failed", answer
    return False


ROLE_NAME = "verify | It reports every expected container as running"
HUB_NAME = (
    "podman-exporter-verify | The containers set up so far are reported as running"
)
HUB_ASSERT = "podman-exporter-verify | No container is in any state other than running"
ENGINE_EXPECTED = ["podman-exporter", "engineserv-postgres"]
HUB_EXPECTED = ["alertmanager", "gatus", "ntfy", "podman-exporter"]


def test_engineserv_running(tmp_path):
    assert check(
        tmp_path,
        condition(ROLE_VERIFY, ROLE_NAME, "until"),
        {"status": 200, "content": R27},
        ENGINE_EXPECTED,
        False,
    )


@pytest.mark.parametrize(
    "metrics",
    [
        {
            "status": 200,
            "content": R27.replace(
                'ports="127.0.0.1:5432->5432/tcp"} 2',
                'ports="127.0.0.1:5432->5432/tcp"} 5',
                1,
            ),
        },
        {"status": 401},
    ],
)
def test_engineserv_refuses_stopped_or_unauthorized(tmp_path, metrics):
    assert not check(
        tmp_path,
        condition(ROLE_VERIFY, ROLE_NAME, "until"),
        metrics,
        ENGINE_EXPECTED,
        False,
    )


def test_hub_running(tmp_path):
    assert check(
        tmp_path,
        condition(HUB_VERIFY, HUB_NAME, "until"),
        {"status": 200, "content": HUB},
        HUB_EXPECTED,
        True,
    )


def test_hub_refuses_stopped(tmp_path):
    assert not check(
        tmp_path,
        condition(HUB_VERIFY, HUB_NAME, "until"),
        {
            "status": 200,
            "content": HUB.replace(
                'name="gatus",pod_name="hubpod"} 2', 'name="gatus",pod_name="hubpod"} 3'
            ),
        },
        HUB_EXPECTED,
        True,
    )


def test_hub_all_running_assertion(tmp_path):
    expression = condition(HUB_VERIFY, HUB_ASSERT, "that")
    assert check(
        tmp_path, expression, {"status": 200, "content": HUB}, HUB_EXPECTED, True
    )
    assert not check(
        tmp_path,
        expression,
        {
            "status": 200,
            "content": HUB.replace(
                'name="ntfy",pod_name="hubpod"} 2', 'name="ntfy",pod_name="hubpod"} 5'
            ),
        },
        HUB_EXPECTED,
        True,
    )
