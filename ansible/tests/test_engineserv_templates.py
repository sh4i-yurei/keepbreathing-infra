"""Render the PostgreSQL and pod Quadlet templates through Ansible."""

import json
import os
from pathlib import Path
import subprocess


ANSIBLE = Path(__file__).resolve().parents[1]
TEMPLATES = ANSIBLE / "roles" / "engineserv" / "templates"
IMAGE = "docker.io/pgvector/pgvector@sha256:4bdc16048580b56345bca441bffe8d9b45dd2f5d76963808c853df1661df6e00"


def render(tmp_path: Path, filename: str, jev: bool = False) -> str:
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
    env.update(ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"), ANSIBLE_NOCOLOR="1")
    result = subprocess.run(
        [
            "ansible-playbook",
            "-i",
            "localhost,",
            str(playbook),
            "-e",
            "engineserv_container_user=pgtest",
            "-e",
            json.dumps({"engineserv_jev_enabled": jev}),
        ],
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
    assert render(tmp_path, "engineserv.pod.j2", jev=True) == POD_OFF
