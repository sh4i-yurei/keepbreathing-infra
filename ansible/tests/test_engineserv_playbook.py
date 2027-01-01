"""EngineServ inventory, play ordering, and UUID validation."""

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


ANSIBLE = Path(__file__).resolve().parents[1]


def run(*arguments: str) -> subprocess.CompletedProcess[str]:
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(
        ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"),
        ANSIBLE_NOCOLOR="1",
        ANSIBLE_LOCAL_TEMP=tempfile.gettempdir(),
    )
    return subprocess.run(
        arguments, cwd=ANSIBLE, env=env, capture_output=True, text=True
    )


def play_tasks(output: str, title: str) -> list[str]:
    blocks = re.split(r"(?=^  play #\d+ )", output, flags=re.MULTILINE)[1:]
    title_line = rf"^  play #\d+ \([^)]*\): {re.escape(title)}(?:\t|$)"
    block = next(block for block in blocks if re.search(title_line, block))
    return [
        line.strip().split("\t")[0]
        for line in block.splitlines()[1:]
        if line.startswith("      ")
    ]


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
        "EngineServ's OpenBao credentials",
        "EngineServ's secret files",
        "EngineServ",
        "EngineServ's container exporter",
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
    secret_files = play_tasks(listed.stdout, "EngineServ's secret files")
    assert secret_files and all(
        task.startswith("openbao_files : ") for task in secret_files
    )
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


def rendered_secret_vars(tmp_path: Path, enabled: bool) -> dict:
    inventory = tmp_path / "inventory"
    inventory.mkdir(parents=True)
    shutil.copy2(ANSIBLE / "inventory.ini", inventory / "inventory.ini")
    shutil.copytree(ANSIBLE / "host_vars", inventory / "host_vars")
    (inventory / "group_vars").mkdir()
    (inventory / "group_vars/all.yml").write_text(
        "---\ntailnet_domain: tail4cf2f3.ts.net\nopenbao_address: 'https://openbao.{{ tailnet_domain }}'\n"
    )
    host_file = inventory / "host_vars/engineserv.yml"
    if enabled:
        host_file.write_text(
            host_file.read_text().replace(
                "engineserv_jev_enabled: false", "engineserv_jev_enabled: true"
            )
        )
    play = tmp_path / "render.yml"
    play.write_text(
        "---\n- hosts: hub\n  connection: local\n  gather_facts: false\n  become: false\n  tasks:\n    - ansible.builtin.debug:\n        msg: >-\n          {{ {'hub': openbao_approles, 'engine': hostvars['engineserv'].engineserv_openbao_approles, 'sets': hostvars['engineserv'].openbao_files_sets, 'address': hostvars['engineserv'].openbao_files_address} | to_json }}\n"
    )
    result = run("ansible-playbook", "-i", str(inventory / "inventory.ini"), str(play))
    assert result.returncode == 0, result.stdout + result.stderr
    line = re.search(r'^    "msg": (".*")$', result.stdout, re.MULTILINE)
    assert line, result.stdout
    return json.loads(json.loads(line.group(1)))


def test_o2_switch_controls_only_jev_approles(tmp_path: Path) -> None:
    off = rendered_secret_vars(tmp_path / "off", False)
    assert off["engine"] == [] and off["sets"] == []
    assert [entry["name"] for entry in off["hub"]] == [
        "restore-check",
        "openbao-snapshot",
        "ticket-band",
        "grafana",
    ]
    on = rendered_secret_vars(tmp_path / "on", True)
    assert [entry["name"] for entry in on["hub"]] == [
        "restore-check",
        "openbao-snapshot",
        "ticket-band",
        "grafana",
        "jev",
        "jev-migrate",
        "jev-read",
    ]
    assert on["engine"] == ["jev", "jev-migrate", "jev-read"]
    for entry in on["hub"][4:]:
        assert entry == {
            "name": entry["name"],
            "files": False,
            "bound_cidrs": ["100.107.182.46/32", "fd7a:115c:a1e0::1331:b62f/128"],
        }
    assert not set(on["engine"]) & {"engine", "engine-migrate"}


def test_o3_exact_secret_file_settings(tmp_path: Path) -> None:
    rendered = rendered_secret_vars(tmp_path / "on", True)
    assert rendered["address"] == "https://openbao.tail4cf2f3.ts.net"
    assert rendered["sets"] == [
        {
            "approle": "jev",
            "account": "keepbreath9",
            "container_uid": 10001,
            "mapped_uid": 999,
            "files": [
                {
                    "name": "pgpass",
                    "secret": "jev/database-password",
                    "line": "127.0.0.1:5432:jev:jev_runtime:",
                },
                {"name": "typesafe-api-key", "secret": "jev/typesafe-api-key"},
            ],
        },
        {
            "approle": "jev-migrate",
            "account": "keepbreath9",
            "container_uid": 10001,
            "mapped_uid": 999,
            "files": [
                {
                    "name": "pgpass",
                    "secret": "jev-migrate/database-password",
                    "line": "127.0.0.1:5432:jev:jev_migrate:",
                }
            ],
        },
        {
            "approle": "jev-read",
            "account": "keepbreath9",
            "container_uid": 10001,
            "mapped_uid": 999,
            "files": [
                {
                    "name": "pgpass",
                    "secret": "jev-read/database-password",
                    "line": "127.0.0.1:5432:jev:jev_read:",
                }
            ],
        },
    ]


def test_jev_tasks_follow_their_postgresql_tasks() -> None:
    listed = run("ansible-playbook", "playbooks/engineserv.yml", "--list-tasks")
    assert listed.returncode == 0, listed.stdout + listed.stderr
    tasks = play_tasks(listed.stdout, "EngineServ")
    for before, first in (
        ("Require safe retired login names", "Require a true or false Jev switch"),
        ("Drop the retired logins", "Read Jev's logins and database"),
        (
            "Require the retired logins to be gone",
            "Read the account Jev's check runs as",
        ),
    ):
        following = tasks[tasks.index(f"engineserv : {before}") + 1]
        assert following == f"engineserv : {first}"


def test_jev_server_and_check_follow_database_check() -> None:
    listed = run("ansible-playbook", "playbooks/engineserv.yml", "--list-tasks")
    assert listed.returncode == 0, listed.stdout + listed.stderr
    tasks = play_tasks(listed.stdout, "EngineServ")
    before = tasks.index("engineserv : Require Jev's rights and access files")
    server = tasks.index("engineserv : Read Jev's workload account")
    verify_start = tasks.index(
        "engineserv : Read Jev's workload account for verification"
    )
    verify = tasks.index("engineserv : Wait for Jev's health")
    assert server == before + 1
    assert (
        verify_start == tasks.index("engineserv : Start or restart Jev's service") + 1
    )
    # The check must not look at the server that a queued restart is about to stop.
    assert tasks[verify_start + 1] == "engineserv : Wait for Jev's restart to finish"
    assert verify == verify_start + 2


def test_jev_purge_comes_after_the_server_check() -> None:
    listed = run("ansible-playbook", "playbooks/engineserv.yml", "--list-tasks")
    assert listed.returncode == 0, listed.stdout + listed.stderr
    tasks = play_tasks(listed.stdout, "EngineServ")
    check = tasks.index("engineserv : Reject Jev listeners outside loopback")
    assert tasks[check + 1] == "engineserv : Read Jev's workload account for the purge"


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
