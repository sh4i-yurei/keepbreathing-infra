"""Render the PostgreSQL and pod Quadlet templates through Ansible."""

import base64
import json
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile

import pytest
import yaml


ANSIBLE = Path(__file__).resolve().parents[1]
TEMPLATES = ANSIBLE / "roles" / "engineserv" / "templates"
IMAGE = "docker.io/pgvector/pgvector@sha256:4bdc16048580b56345bca441bffe8d9b45dd2f5d76963808c853df1661df6e00"


def render(
    tmp_path: Path, filename: str, jev: bool = False, image: str | None = None
) -> str:
    output = tmp_path / filename.removesuffix(".j2")
    playbook = tmp_path / "render.yml"
    playbook.write_text(
        "---\n- hosts: localhost\n  connection: local\n  gather_facts: false\n  become: false\n"
        "  vars_files:\n    - "
        + str(ANSIBLE / "roles/engineserv/defaults/main.yml")
        + "\n"
        "  tasks:\n"
        "    - ansible.builtin.template:\n        src: "
        + str(TEMPLATES / filename)
        + "\n"
        "        dest: " + str(output) + "\n"
    )
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(
        ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"),
        ANSIBLE_NOCOLOR="1",
        ANSIBLE_LOCAL_TEMP=tempfile.gettempdir(),
        ANSIBLE_REMOTE_TEMP=tempfile.gettempdir(),
    )
    arguments = [
        "ansible-playbook",
        "-i",
        "localhost,",
        str(playbook),
        "-e",
        "engineserv_container_user=pgtest",
        "-e",
        json.dumps(
            {"engineserv_jev_enabled": jev, "tailnet_domain": "tail4cf2f3.ts.net"}
        ),
    ]
    if image is not None:
        arguments.extend(["-e", json.dumps({"engineserv_jev_image": image})])
    result = subprocess.run(
        arguments,
        cwd=ANSIBLE,
        env=env,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return output.read_text()


def test_hba_allows_only_the_local_superuser(tmp_path: Path) -> None:
    rendered = render(tmp_path, "pg_hba.conf.j2")
    assert (
        rendered.splitlines()[0]
        == "# Managed by Ansible (roles/engineserv). Edits here are overwritten."
    )
    assert [
        line for line in rendered.splitlines() if line and not line.startswith("#")
    ] == [
        "local all postgres peer",
    ]
    assert "::1" not in rendered
    assert "engine" not in rendered.split("\n", 1)[1]


def test_pod_and_container_boundary(tmp_path: Path) -> None:
    pod = render(tmp_path, "engineserv.pod.j2")
    container = render(tmp_path, "engineserv-postgres.container.j2")
    assert [line for line in pod.splitlines() if line.startswith("PublishPort=")] == []
    assert [line for line in pod.splitlines() if line.startswith("UserNS=")] == [
        "UserNS=keep-id:uid=999,gid=999"
    ]
    assert [line for line in pod.splitlines() if line.startswith("Network=")] == [
        "Network=pasta:--host-lo-to-ns-lo"
    ]
    assert "Description=EngineServ's PostgreSQL pod" in pod.splitlines()
    assert "podman-boot-cleanup" not in pod
    assert "PublishPort=" not in container and "UserNS=" not in container
    assert "-c hba_file=/etc/postgresql/pg_hba.conf" in container
    assert "-c listen_addresses=127.0.0.1" in container
    assert f"Image={IMAGE}" in container
    assert "Volume=/srv/engine-data/postgres:/var/lib/postgresql:Z" in container
    assert (
        "Volume=/home/pgtest/.config/engineserv/pg_hba.conf:/etc/postgresql/pg_hba.conf:ro,Z"
        in container
    )
    assert "StopTimeout=60" in container


HEADER = "# Managed by Ansible (roles/engineserv). Edits here are overwritten.\n"
HBA_OFF = HEADER + "local all postgres peer\n"
POD_OFF = (
    HEADER
    + """[Unit]
Description=EngineServ's PostgreSQL pod

[Pod]
PodName=engineserv
UserNS=keep-id:uid=999,gid=999
Network=pasta:--host-lo-to-ns-lo

[Install]
WantedBy=default.target
"""
)
HBA_MOUNT = "Volume=/home/pgtest/.config/engineserv/pg_hba.conf:/etc/postgresql/pg_hba.conf:ro,Z\n"
EXEC_OFF = "Exec=postgres -c hba_file=/etc/postgresql/pg_hba.conf -c listen_addresses=127.0.0.1"
CONTAINER_OFF = (
    HEADER
    + f"""[Unit]
Description=EngineServ PostgreSQL

[Container]
ContainerName=engineserv-postgres
Image={IMAGE}
Pod=engineserv.pod
LogDriver=journald
Volume=/srv/engine-data/postgres:/var/lib/postgresql:Z
{HBA_MOUNT}Secret=engineserv-postgres-superuser,type=env,target=POSTGRES_PASSWORD
{EXEC_OFF}
StopTimeout=60

[Service]
Restart=always

[Install]
WantedBy=default.target
"""
)


def test_the_switch_off_leaves_every_file_as_it_was(tmp_path: Path) -> None:
    assert render(tmp_path, "pg_hba.conf.j2") == HBA_OFF
    assert render(tmp_path, "engineserv.pod.j2") == POD_OFF
    assert render(tmp_path, "engineserv-postgres.container.j2") == CONTAINER_OFF


def test_the_switch_on_adds_the_jev_rules_map_and_mount(tmp_path: Path) -> None:
    assert render(tmp_path, "pg_hba.conf.j2", jev=True) == HBA_OFF + (
        "local jev jev_backup peer map=backup\n"
        "host jev jev_migrate 127.0.0.1/32 scram-sha-256\n"
        "host jev jev_runtime 127.0.0.1/32 scram-sha-256\n"
        "host jev jev_read 127.0.0.1/32 scram-sha-256\n"
    )
    assert render(tmp_path, "pg_ident.conf.j2", jev=True) == (
        HEADER + "backup postgres jev_backup\n"
    )
    mount = "Volume=/home/pgtest/.config/engineserv/pg_ident.conf:/etc/postgresql/pg_ident.conf:ro,Z\n"
    assert render(tmp_path, "engineserv-postgres.container.j2", jev=True) == (
        CONTAINER_OFF.replace(HBA_MOUNT, HBA_MOUNT + mount).replace(
            EXEC_OFF, EXEC_OFF + " -c ident_file=/etc/postgresql/pg_ident.conf"
        )
    )
    assert render(tmp_path, "engineserv.pod.j2", jev=True) == POD_OFF.replace(
        "PodName=engineserv\n", "PodName=engineserv\nPublishPort=127.0.0.1:8470:8470\n"
    )


def test_jev_port_is_the_only_pod_change(tmp_path: Path) -> None:
    assert render(tmp_path, "engineserv.pod.j2") == POD_OFF
    assert render(tmp_path, "engineserv.pod.j2", jev=True) == POD_OFF.replace(
        "PodName=engineserv\n", "PodName=engineserv\nPublishPort=127.0.0.1:8470:8470\n"
    )


def test_jev_quadlet_whole_file_and_config_label(tmp_path: Path) -> None:
    image = "ghcr.io/sh4i-yurei/jev-decision-layer@sha256:02e253b2c28607251e1406a3069622d0aa7ebafd36867ce5c1aff206c648a6d9"
    body = (
        HEADER
        + f"""[Unit]
Description=Jev server
After=engineserv-postgres.service
Wants=engineserv-postgres.service
StartLimitIntervalSec=0

[Container]
ContainerName=jev
Image={image}
Pod=engineserv.pod
LogDriver=journald
RunInit=true
ReadOnly=true
Tmpfs=/tmp
DropCapability=all
NoNewPrivileges=true
Volume=/run/openbao-files/jev:/secrets:ro
Environment=PGHOST=127.0.0.1 PGDATABASE=jev PGUSER=jev_runtime PGPASSFILE=/secrets/pgpass
Environment=TYPESAFE_API_KEY_FILE=/secrets/typesafe-api-key JEV_HOST=jev.tail4cf2f3.ts.net JEV_PORT=8470
StopTimeout=30

[Service]
ExecStartPre=/usr/bin/podman run --rm --replace --name jev-migrate --pod engineserv --init --read-only --tmpfs /tmp --cap-drop all --security-opt no-new-privileges --env PGHOST=127.0.0.1 --env PGDATABASE=jev --env PGPASSFILE=/secrets/pgpass --env PGUSER=jev_migrate --env "PGOPTIONS=-c lock_timeout=10s -c statement_timeout=5min" --volume /run/openbao-files/jev-migrate:/secrets:ro {image} migrate
ExecStopPost=-/usr/bin/podman rm -f --ignore jev-migrate
Restart=always
RestartSec=10
TimeoutStartSec=360

[Install]
WantedBy=default.target
"""
    )
    label = (
        "Label=engineserv.jev.config="
        + hashlib.sha256(body.encode()).hexdigest()
        + "\n"
    )
    expected = body.replace("StopTimeout=30\n", "StopTimeout=30\n" + label)
    assert render(tmp_path, "jev.container.j2", jev=True) == expected
    other_image = image.replace("02e253b2", "12e253b2")
    other_body = body.replace(image, other_image)
    other_label = (
        "Label=engineserv.jev.config="
        + hashlib.sha256(other_body.encode()).hexdigest()
        + "\n"
    )
    assert render(
        tmp_path, "jev.container.j2", jev=True, image=other_image
    ) == other_body.replace("StopTimeout=30\n", "StopTimeout=30\n" + other_label)
    assert other_label != label


def named_tasks(tasks: list[dict]) -> dict[str, dict]:
    found = {}
    for task in tasks:
        found[task.get("name", "")] = task
        found.update(named_tasks(task.get("block", [])))
    return found


def role_tasks(filename: str) -> dict[str, dict]:
    source = (ANSIBLE / "roles/engineserv/tasks" / filename).read_text()
    return named_tasks(yaml.safe_load(source))


def run_role_tasks(
    tmp_path: Path,
    tasks: list[dict],
    variables: dict,
    programs: Path | None = None,
    check: bool = False,
) -> subprocess.CompletedProcess[str]:
    """Run tasks taken from the role, as written, with the given variables."""
    play = {
        "hosts": "localhost",
        "connection": "local",
        "gather_facts": False,
        # ansible.cfg turns privilege escalation on, and the tests must not use it.
        "become": False,
        "vars": variables,
        "tasks": tasks,
    }
    playbook = tmp_path / "tasks.yml"
    playbook.write_text(yaml.safe_dump([play]))
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    if programs is not None:
        env["PATH"] = f"{programs}{os.pathsep}{env['PATH']}"
    env.update(
        ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"),
        ANSIBLE_NOCOLOR="1",
        ANSIBLE_LOCAL_TEMP=tempfile.gettempdir(),
        ANSIBLE_REMOTE_TEMP=tempfile.gettempdir(),
    )
    mode = ["--check"] if check else []
    return subprocess.run(
        ["ansible-playbook", "-i", "localhost,", str(playbook), *mode],
        cwd=ANSIBLE,
        env=env,
        capture_output=True,
        text=True,
    )


def test_jev_label_is_read_from_the_rendered_file(tmp_path: Path) -> None:
    rendered = render(tmp_path, "jev.container.j2", jev=True)
    unlabelled = "".join(
        line
        for line in rendered.splitlines(keepends=True)
        if not line.startswith("Label=")
    )
    shown = {
        "name": "Show the label",
        "ansible.builtin.debug": {"msg": "label={{ engineserv_jev_expected_label }}"},
    }
    result = run_role_tasks(
        tmp_path,
        [role_tasks("jev-server.yml")["Record Jev's file label"], shown],
        {
            "engineserv_jev_file_stat": {"stat": {"exists": True}},
            "engineserv_jev_file_contents": {
                "content": base64.b64encode(rendered.encode()).decode()
            },
        },
    )
    assert result.returncode == 0, result.stdout + result.stderr
    label = hashlib.sha256(unlabelled.encode()).hexdigest()
    assert f'"msg": "label={label}"' in result.stdout


@pytest.mark.parametrize(
    ("pinned", "code"),
    [
        ({"rc": 0, "stdout": '[{"Id": "running"}]'}, 0),
        ({"rc": 0, "stdout": '[{"Id": "downloaded-since"}]'}, 2),
        ({"rc": 125, "stdout": "[]"}, 2),
    ],
)
def test_jev_check_compares_the_running_image_with_the_pinned_one(
    tmp_path: Path, pinned: dict, code: int
) -> None:
    task = role_tasks("jev-server-verify.yml")[
        "Require Jev's pinned image to be running"
    ]
    result = run_role_tasks(
        tmp_path,
        [task],
        {
            "engineserv_jev_verify_container": {"stdout": '[{"Image": "running"}]'},
            "engineserv_jev_verify_image": pinned,
        },
    )
    assert result.returncode == code, result.stdout + result.stderr
    message = "engineserv: the Jev server runs another image than the pinned one"
    assert (message in result.stdout) == (code == 2)


def test_jev_check_waits_until_no_restart_is_queued(tmp_path: Path) -> None:
    # A stand-in systemctl reports a queued job twice and then none.
    calls = tmp_path / "calls"
    stand_in = tmp_path / "bin" / "systemctl"
    stand_in.parent.mkdir()
    stand_in.write_text(
        f'#!/bin/sh\necho "$*" >>{calls}\n'
        f"if [ $(wc -l <{calls}) -le 2 ]; then echo 41; fi\n"
    )
    stand_in.chmod(0o755)
    task = role_tasks("jev-server-verify.yml")["Wait for Jev's restart to finish"]
    # The test can't change user, so the task runs as the account running it.
    for key in ("become", "become_user", "environment"):
        del task[key]
    result = run_role_tasks(
        tmp_path, [task], {"engineserv_jev_health_seconds": 10}, stand_in.parent
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert calls.read_text().splitlines() == [
        "--user show jev.service -p Job --value"
    ] * 3


PURGE_RUN = (
    HEADER
    + """[Unit]
Description=Clear the text of old Jev records

[Service]
Type=oneshot
TimeoutStartSec=600
ExecStart=/usr/bin/podman run --rm --replace --name jev-purge --pod engineserv --init --read-only --tmpfs /tmp --cap-drop all --security-opt no-new-privileges --env PGHOST=127.0.0.1 --env PGDATABASE=jev --env PGUSER=jev_migrate --env PGPASSFILE=/secrets/pgpass --env "PGOPTIONS=-c lock_timeout=10s -c statement_timeout=5min" --volume /run/openbao-files/jev-migrate:/secrets:ro ghcr.io/sh4i-yurei/jev-decision-layer@sha256:02e253b2c28607251e1406a3069622d0aa7ebafd36867ce5c1aff206c648a6d9 purge
ExecStopPost=/usr/bin/podman rm --force --ignore --time 0 jev-purge
"""
)
PURGE_SERVICE = (
    HEADER
    + """[Unit]
Description=Start and wait for the Jev purge
StartLimitIntervalSec=0

[Service]
Type=oneshot
TimeoutStartSec=900
ExecStart=/usr/bin/systemctl --user --machine=pgtest@ start --wait jev-purge-run.service
ExecStartPost=/usr/local/libexec/backup-success purge jev 259200
Restart=on-failure
RestartSec=300
"""
)
PURGE_TIMER = (
    HEADER
    + """[Unit]
Description=Clear the text of old Jev records daily

[Timer]
OnCalendar=*-*-* 04:20:00
Persistent=true

[Install]
WantedBy=timers.target
"""
)


def test_purge_files_whole(tmp_path: Path) -> None:
    assert render(tmp_path, "jev-purge-run.service.j2", jev=True) == PURGE_RUN
    assert render(tmp_path, "jev-purge.service.j2", jev=True) == PURGE_SERVICE
    assert render(tmp_path, "jev-purge.timer.j2", jev=True) == PURGE_TIMER


def purge_task(name: str) -> dict:
    source = (ANSIBLE / "roles/engineserv/tasks/jev-purge.yml").read_text()
    tasks = named_tasks(yaml.safe_load(source) or [])
    assert name in tasks, f"jev-purge.yml has no task named {name}"
    task = dict(tasks[name])
    # The tests can't change user, so tasks run as the account running them.
    for key in ("become", "become_user", "environment"):
        task.pop(key, None)
    return task


UNWRITTEN = {"changed": False}
SHOW_OWED = {"ansible.builtin.debug": {"msg": "owed={{ engineserv_jev_purge_owed }}"}}


def owed_variables(record: dict, written: list[str]) -> dict:
    return {
        "engineserv_jev_purge_record": record,
        "engineserv_jev_purge_written": {"stdout_lines": written},
        "engineserv_jev_purge_run_write": UNWRITTEN,
        "engineserv_jev_purge_service_write": UNWRITTEN,
        "engineserv_jev_purge_timer_write": UNWRITTEN,
    }


@pytest.mark.parametrize(
    ("record", "written", "changes", "check", "owed"),
    [
        ({"rc": 1, "stdout": ""}, ["100", "100", "100"], {}, False, True),
        ({"rc": 0, "stdout": "200"}, ["100", "201", "100"], {}, False, True),
        ({"rc": 0, "stdout": "200"}, ["200", "100", "100"], {}, False, False),
        # Compared as numbers: as texts, 999 would be newer than 1000.
        ({"rc": 0, "stdout": "1000"}, ["999", "100", "100"], {}, False, False),
        ({"rc": 0, "stdout": "999"}, ["1000", "100", "100"], {}, False, True),
        ({"rc": 0, "stdout": "200"}, ["100", "100", "100"], {}, True, False),
        # A dry run counts a file it would write as newer.
        (
            {"rc": 0, "stdout": "200"},
            ["100"],
            {"run_write": {"changed": True}},
            True,
            True,
        ),
        (
            {"rc": 0, "stdout": "200"},
            ["100"],
            {"run_write": {"skipped": True, "changed": False}},
            True,
            True,
        ),
        (
            {"rc": 0, "stdout": "200"},
            ["100"],
            {"service_write": {"changed": True}},
            True,
            True,
        ),
        (
            {"rc": 0, "stdout": "200"},
            ["100"],
            {"timer_write": {"changed": True}},
            True,
            True,
        ),
    ],
)
def test_purge_is_owed(
    tmp_path: Path,
    record: dict,
    written: list[str],
    changes: dict,
    check: bool,
    owed: bool,
) -> None:
    task = purge_task("Record whether the purge is owed")
    variables = owed_variables(record, written)
    for name, value in changes.items():
        variables[f"engineserv_jev_purge_{name}"] = value
    result = run_role_tasks(tmp_path, [task, SHOW_OWED], variables, check=check)
    assert result.returncode == 0, result.stdout + result.stderr
    assert f'"msg": "owed={owed}"' in result.stdout


@pytest.mark.parametrize(
    ("name", "write", "state", "reloads"),
    [
        ("account", True, ["no"], True),
        ("account", False, ["yes"], True),
        ("account", False, ["no"], False),
        ("system", True, ["no", "", "no"], True),
        ("system", False, ["no", "", "yes"], True),
        ("system", False, ["yes", "", "no"], True),
        ("system", False, ["no", "", "no"], False),
    ],
)
def test_purge_reloads_what_changed(
    tmp_path: Path, name: str, write: bool, state: list[str], reloads: bool
) -> None:
    account = name == "account"
    task = purge_task(
        "Reload the account's systemd for the purge"
        if account
        else "Reload systemd for the purge"
    )
    del task["ansible.builtin.systemd_service"]
    task["ansible.builtin.debug"] = {"msg": "reloaded"}
    result = run_role_tasks(
        tmp_path,
        [task],
        {
            "engineserv_jev_purge_account": ["x", "1000"],
            "engineserv_jev_purge_run_write": {"changed": write and account},
            "engineserv_jev_purge_service_write": {"changed": write and not account},
            "engineserv_jev_purge_timer_write": UNWRITTEN,
            "engineserv_jev_purge_run_reload": {"stdout_lines": state},
            "engineserv_jev_purge_system_reload": {"stdout_lines": state},
        },
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert ('"msg": "reloaded"' in result.stdout) == reloads


def stand_in_show(tmp_path: Path, active: str, outcome: str, started: str) -> Path:
    stand_in = tmp_path / "bin" / "systemctl"
    stand_in.parent.mkdir()
    stand_in.write_text(
        f"#!/bin/sh\necho ActiveState={active}\necho Result={outcome}\n"
        f"echo ExecMainStartTimestampMonotonic={started}\n"
    )
    stand_in.chmod(0o755)
    return stand_in.parent


@pytest.mark.parametrize(
    ("active", "outcome", "started", "succeeded"),
    [
        ("inactive", "success", "200", True),
        ("inactive", "success", "100", False),
        ("inactive", "success", "0", False),
        ("activating", "success", "200", False),
        ("inactive", "exit-code", "200", False),
    ],
)
def test_purge_waits_for_this_start_to_succeed(
    tmp_path: Path, active: str, outcome: str, started: str, succeeded: bool
) -> None:
    result = run_role_tasks(
        tmp_path,
        [purge_task("Require this purge to succeed")],
        {
            "engineserv_jev_purge_owed": True,
            "engineserv_jev_purge_seconds": 2,
            "engineserv_jev_purge_before": {"stdout": "100"},
        },
        stand_in_show(tmp_path, active, outcome, started),
    )
    message = (
        "engineserv: the purge did not succeed; see journalctl -u jev-purge.service"
    )
    assert result.returncode == (0 if succeeded else 2), result.stdout + result.stderr
    assert (message in result.stdout) == (not succeeded)


def stand_in_program(tmp_path: Path, name: str, script: str) -> Path:
    stand_in = tmp_path / "bin" / name
    stand_in.parent.mkdir()
    stand_in.write_text("#!/bin/sh\n" + script)
    stand_in.chmod(0o755)
    return stand_in.parent


@pytest.mark.parametrize(
    ("stale", "reloads"),
    [("jev-purge.service", True), ("jev-purge.timer", True), ("none", False)],
)
def test_purge_reloads_a_system_unit_systemd_calls_stale(
    tmp_path: Path, stale: str, reloads: bool
) -> None:
    # A stand-in systemctl answers for the units it is asked about, as systemctl does.
    programs = stand_in_program(
        tmp_path,
        "systemctl",
        "gap=\n"
        'for word; do case $word in *.service|*.timer) printf "$gap"; gap="\\n"\n'
        f'if [ "$word" = {stale} ]; then echo yes; else echo no; fi;; esac; done\n',
    )
    reload = purge_task("Reload systemd for the purge")
    del reload["ansible.builtin.systemd_service"]
    reload["ansible.builtin.debug"] = {"msg": "reloaded"}
    result = run_role_tasks(
        tmp_path,
        [purge_task("Read whether the purge's system units need a reload"), reload],
        {
            "engineserv_jev_purge_service_write": UNWRITTEN,
            "engineserv_jev_purge_timer_write": UNWRITTEN,
        },
        programs,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert ('"msg": "reloaded"' in result.stdout) == reloads


PURGE_FILES = [
    "/home/pgtest/.config/systemd/user/jev-purge-run.service",
    "/etc/systemd/system/jev-purge.service",
    "/etc/systemd/system/jev-purge.timer",
]


@pytest.mark.parametrize("newer", [*PURGE_FILES, None])
def test_purge_is_owed_when_any_of_its_files_is_newer(
    tmp_path: Path, newer: str | None
) -> None:
    # A stand-in stat gives each of the three files its own time, around a success at 200.
    answers = "".join(
        f"{path}) echo {300 if path == newer else 100};;\n" for path in PURGE_FILES
    )
    programs = stand_in_program(
        tmp_path,
        "stat",
        "shift 2\nfor path; do case $path in\n" + answers + "esac; done\n",
    )
    result = run_role_tasks(
        tmp_path,
        [
            purge_task("Read when the purge's files were written"),
            purge_task("Record whether the purge is owed"),
            SHOW_OWED,
        ],
        {
            "engineserv_container_user": "pgtest",
            "engineserv_jev_purge_record": {"rc": 0, "stdout": "200"},
        },
        programs,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert f'"msg": "owed={newer is not None}"' in result.stdout
