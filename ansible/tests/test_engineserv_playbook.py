"""EngineServ inventory, play ordering, and UUID validation."""

import json
import os
from pathlib import Path
import re
import subprocess


ANSIBLE = Path(__file__).resolve().parents[1]


def run(*arguments: str) -> subprocess.CompletedProcess[str]:
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"), ANSIBLE_NOCOLOR="1")
    return subprocess.run(
        arguments, cwd=ANSIBLE, env=env, capture_output=True, text=True
    )


def play_tasks(output: str, title: str) -> list[str]:
    blocks = re.split(r"(?=^  play #\d+ )", output, flags=re.MULTILINE)[1:]
    for block in blocks:
        if re.search(rf"^  play #\d+ \([^)]*\): {re.escape(title)}(?:\t|$)", block):
            return [
                line.strip().split("\t")[0]
                for line in block.splitlines()[1:]
                if line.startswith("      ")
            ]
    raise AssertionError(f"no play named {title}")


def listed_plays(output: str) -> list[tuple[str, set[str]]]:
    plays = []
    for block in re.split(r"(?=^  play #\d+ )", output, flags=re.MULTILINE)[1:]:
        title = re.search(r"^  play #\d+ \([^)]*\): ([^\t\n]+)", block).group(1)
        count = int(re.search(r"^    hosts \((\d+)\):", block, re.MULTILINE).group(1))
        hosts = set(re.findall(r"^      (\S+)$", block, re.MULTILINE))
        assert len(hosts) == count
        plays.append((title, hosts))
    return plays


def test_inventory() -> None:
    result = run("ansible", "workflowengine", "--list-hosts")
    assert result.returncode == 0, result.stdout + result.stderr
    assert re.search(r"hosts \(1\):\s+engineserv", result.stdout)
    host = run("ansible-inventory", "--host", "engineserv")
    assert host.returncode == 0, host.stdout + host.stderr
    vars = json.loads(host.stdout)
    assert vars["ansible_host"] == "100.107.182.46"
    assert vars["ansible_user"] == "keepbreath0"


def test_play_order_and_hosts() -> None:
    titles = [
        "Fetch the become password",
        "EngineServ's container account",
        "Baseline",
        "Access",
        "EngineServ's exporters and journal gateway",
        "EngineServ",
        "EngineServ's container exporter",
        "EngineServ's OpenBao credentials",
    ]
    listed = run("ansible-playbook", "playbooks/engineserv.yml", "--list-tasks")
    assert listed.returncode == 0, listed.stdout + listed.stderr
    assert (
        re.findall(r"^  play #\d+ \([^)]*\): ([^\t\n]+)", listed.stdout, re.MULTILINE)
        == titles
    )
    assert play_tasks(listed.stdout, titles[1]) == [
        "engineserv : Validating arguments against arg spec 'account' - Create the account EngineServ's containers run under",
        "engineserv : account | Create the container account",
    ]
    services = play_tasks(listed.stdout, titles[4])
    for role in ("node_exporter", "journal_gateway"):
        assert any(task.startswith(role + " : ") for task in services)
    assert [
        next(i for i, task in enumerate(services) if task.startswith(role + " : "))
        for role in ("node_exporter", "journal_gateway")
    ] == sorted(
        next(i for i, task in enumerate(services) if task.startswith(role + " : "))
        for role in ("node_exporter", "journal_gateway")
    )
    assert not any(task.startswith("podman_exporter : ") for task in services)
    engineserv = play_tasks(listed.stdout, "EngineServ")
    closing = [
        "engineserv : Turn off tailnet TCP 5432",
        "engineserv : Require no tailnet forward on TCP 5432",
        "engineserv : Reject PostgreSQL listeners on the machine",
    ]
    assert [task for task in engineserv if task in closing] == closing
    assert [task for task in engineserv if "forward" in task.lower()] == [closing[1]]
    exporter = play_tasks(listed.stdout, "EngineServ's container exporter")
    assert exporter and all(task.startswith("podman_exporter : ") for task in exporter)
    for forbidden in (
        "openbao_client",
        "vaultwarden_backup",
        "b2_copy",
        "backup_prune",
        "backup_server",
        "hub_pull",
    ):
        assert not re.search(rf"\b{forbidden} : ", listed.stdout)
    hosts = run("ansible-playbook", "playbooks/engineserv.yml", "--list-hosts")
    assert hosts.returncode == 0, hosts.stdout + hosts.stderr
    assert listed_plays(hosts.stdout) == [(title, {"engineserv"}) for title in titles]


def test_jev_tasks_follow_their_postgresql_tasks() -> None:
    listed = run("ansible-playbook", "playbooks/engineserv.yml", "--list-tasks")
    assert listed.returncode == 0, listed.stdout + listed.stderr
    tasks = play_tasks(listed.stdout, "EngineServ")
    for before, first in (
        ("Require safe retired login names", "Require a true or false Jev switch"),
        ("Drop the retired logins", "Read Jev's logins and database"),
        ("Require the retired logins to be gone", "Read the account Jev's check runs as"),
    ):
        following = tasks[tasks.index(f"engineserv : {before}") + 1]
        assert following == f"engineserv : {first}"


def test_uuid_must_end_at_last_hex_digit(tmp_path: Path) -> None:
    play = tmp_path / "uuid.yml"
    play.write_text(
        "---\n- name: Validate EngineServ UUID\n  hosts: localhost\n  connection: local\n  gather_facts: false\n  become: false\n  roles:\n    - engineserv\n"
    )
    invalid = "4f849633-70d7-40d0-ace5-30cd44fff1b5x"
    result = run(
        "ansible-playbook",
        "-i",
        "localhost,",
        str(play),
        "-e",
        "ansible_become=false",
        "-e",
        "baseline_container_user=esdtest",
        "-e",
        f"engineserv_data_uuid={invalid}",
    )
    output = result.stdout + result.stderr
    assert result.returncode == 2, output
    headers = re.findall(r"^TASK \[(.*)\]", output, flags=re.MULTILINE)
    assert headers == [
        "engineserv : Validating arguments against arg spec 'main' - Mount EngineServ's data disk, check its clock and run PostgreSQL",
        "engineserv : Require a filesystem UUID",
    ]
    fatal = next(
        line
        for line in output.splitlines()
        if line.startswith("fatal: [localhost]: FAILED! => ")
    )
    assert (
        json.loads(fatal.split(" => ", 1)[1])["msg"]
        == f"engineserv: engineserv_data_uuid {invalid} is not a filesystem UUID"
    )
    assert re.search(
        r"localhost\s+: ok=1\s+changed=0\s+unreachable=0\s+failed=1", output
    )
