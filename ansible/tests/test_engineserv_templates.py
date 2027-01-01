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
    tmp_path: Path, tasks: list[dict], variables: dict, programs: Path | None = None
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
    return subprocess.run(
        ["ansible-playbook", "-i", "localhost,", str(playbook)],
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
