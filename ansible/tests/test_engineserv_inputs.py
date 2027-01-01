"""Check EngineServ's retired names and Jev inputs through the role entry points."""

import json
import os
from pathlib import Path
import subprocess
import tempfile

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


def run(
    tmp_path: Path, variables: dict[str, object], tasks_from: str = "inputs"
) -> subprocess.CompletedProcess[str]:
    playbook = tmp_path / "inputs.yml"
    playbook.write_text(
        "---\n- hosts: localhost\n  connection: local\n  gather_facts: false\n"
        "  become: false\n  tasks:\n    - ansible.builtin.import_role:\n"
        "        name: engineserv\n        tasks_from: " + tasks_from + "\n"
    )
    vars_file = tmp_path / "vars.json"
    vars_file.write_text(json.dumps(variables))
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env.update(
        ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"),
        ANSIBLE_NOCOLOR="1",
        ANSIBLE_LOCAL_TEMP=tempfile.gettempdir(),
        ANSIBLE_REMOTE_TEMP=tempfile.gettempdir(),
    )
    return subprocess.run(
        ["ansible-playbook", "-i", "localhost,", str(playbook), "-e", f"@{vars_file}"],
        cwd=ANSIBLE,
        env=env,
        capture_output=True,
        text=True,
    )


LOGINS = ["jev_migrate", "jev_runtime", "jev_read"]
FAILING_LOOKUP = "{{ lookup('ansible.builtin.file', '/nonexistent') }}"
# A real verifier of the password "engineserv-golden-vector-2026".
VERIFIER = (
    "SCRAM-SHA-256$4096:9sQF7GUrv6Ab5t5/byJlZg==$W6LKiO5KrkehVEiBEy8nfFmcycQvsmn4AOrZYXbpUIE=:"
    "Nqd3cJNIKRalIW8KFbHD92piwCdOm7P2/o9bv0orVNs="
)
VERIFIERS = {name: VERIFIER for name in LOGINS}
NAMES_MESSAGE = "engineserv: engineserv_jev_verifiers must name exactly jev_migrate, jev_runtime and jev_read"


def jev(tmp_path: Path, variables: dict[str, object]) -> tuple[int, str]:
    result = run(tmp_path, variables, "jev-inputs")
    return result.returncode, result.stdout + result.stderr


def test_the_argument_check_does_not_evaluate_the_verifiers(tmp_path: Path) -> None:
    result = run(
        tmp_path,
        {
            "engineserv_jev_enabled": False,
            "engineserv_jev_verifiers": FAILING_LOOKUP,
            "engineserv_data_uuid": "wrong",
            "engineserv_container_user": "esdtest",
        },
        "main",
    )
    output = result.stdout + result.stderr
    assert result.returncode == 2, output
    assert "engineserv: engineserv_data_uuid wrong is not a filesystem UUID" in output


def test_the_verifiers_are_evaluated_only_with_the_switch_on(tmp_path: Path) -> None:
    code, output = jev(
        tmp_path,
        {"engineserv_jev_enabled": False, "engineserv_jev_verifiers": FAILING_LOOKUP},
    )
    assert code == 0, output
    code, output = jev(
        tmp_path,
        {"engineserv_jev_enabled": True, "engineserv_jev_verifiers": FAILING_LOOKUP},
    )
    assert code == 2, output
    assert "/nonexistent" in output


@pytest.mark.parametrize(
    "verifiers",
    [
        {"jev_migrate": VERIFIER, "jev_runtime": VERIFIER},
        {**VERIFIERS, "jev_backup": VERIFIER},
        {"jev_migrate": VERIFIER, "jev_runtime": VERIFIER, "jev_reader": VERIFIER},
        LOGINS,
        "jev_migrate",
    ],
)
def test_the_verifiers_name_exactly_the_three_logins(
    tmp_path: Path, verifiers: object
) -> None:
    code, output = jev(
        tmp_path,
        {"engineserv_jev_enabled": True, "engineserv_jev_verifiers": verifiers},
    )
    assert code == 2, output
    assert NAMES_MESSAGE in output


@pytest.mark.parametrize(
    ("login", "value"),
    [
        ("jev_runtime", "plain-secret-password"),
        ("jev_migrate", VERIFIER.rsplit("$", 1)[0]),
        ("jev_migrate", VERIFIER[:-10]),
        ("jev_read", "SCRAM-SHA-256"),
        ("jev_read", VERIFIER.replace("$4096:", "$8192:")),
        ("jev_runtime", VERIFIER + "'"),
        ("jev_runtime", VERIFIER + "\n"),
    ],
)
def test_a_wrong_verifier_is_refused_and_never_shown(
    tmp_path: Path, login: str, value: str
) -> None:
    code, output = jev(
        tmp_path,
        {
            "engineserv_jev_enabled": True,
            "engineserv_jev_verifiers": {**VERIFIERS, login: value},
        },
    )
    assert code == 2, output
    assert (
        f"engineserv: engineserv_jev_verifiers.{login} is not a SCRAM-SHA-256 verifier; "
        "give the verifier from the vault item, never a password" in output
    )
    # The message and the task's name hold the words "SCRAM-SHA-256 verifier" themselves, and one
    # case's value is exactly the first of them.
    assert value.rstrip("\n") not in output.replace("SCRAM-SHA-256 verifier", "")


def test_three_right_verifiers_pass(tmp_path: Path) -> None:
    code, output = jev(
        tmp_path,
        {"engineserv_jev_enabled": True, "engineserv_jev_verifiers": VERIFIERS},
    )
    assert code == 0, output
    assert VERIFIER not in output


def test_the_switch_is_a_boolean(tmp_path: Path) -> None:
    code, output = jev(tmp_path, {"engineserv_jev_enabled": "yes"})
    assert code == 2, output
    assert "engineserv: engineserv_jev_enabled is not true or false" in output


@pytest.mark.parametrize(
    "image",
    [
        "ghcr.io/sh4i-yurei/jev-decision-layer:latest",
        "ghcr.io/sh4i-yurei/jev-decision-layer@sha256:" + "a" * 63,
        "ghcr.io/sh4i-yurei/jev-decision-layer@sha256:" + "a" * 65,
    ],
)
def test_jev_image_requires_a_full_digest_when_enabled(
    tmp_path: Path, image: str
) -> None:
    code, output = jev(
        tmp_path,
        {
            "engineserv_jev_enabled": True,
            "engineserv_jev_verifiers": VERIFIERS,
            "engineserv_jev_image": image,
        },
    )
    assert code == 2, output
    assert "engineserv: engineserv_jev_image is not pinned by digest" in output
    code, output = jev(
        tmp_path, {"engineserv_jev_enabled": False, "engineserv_jev_image": image}
    )
    assert code == 0, output


def test_jev_image_default_is_the_agreed_digest() -> None:
    defaults = (ANSIBLE / "roles/engineserv/defaults/main.yml").read_text()
    assert (
        "engineserv_jev_image: ghcr.io/sh4i-yurei/jev-decision-layer@sha256:02e253b2c28607251e1406a3069622d0aa7ebafd36867ce5c1aff206c648a6d9\n"
        in defaults
    )


@pytest.mark.parametrize(
    ("list_name", "name"),
    [("engineserv_retired_databases", "jev")]
    + [("engineserv_retired_logins", name) for name in [*LOGINS, "jev_backup"]],
)
def test_a_jev_name_cannot_be_retired_and_in_use(
    tmp_path: Path, list_name: str, name: str
) -> None:
    variables = {list_name: [name], "engineserv_jev_verifiers": VERIFIERS}
    code, output = jev(tmp_path, {**variables, "engineserv_jev_enabled": True})
    assert code == 2, output
    assert f"engineserv: {name} is both retired and in use" in output
    code, output = jev(tmp_path, {**variables, "engineserv_jev_enabled": False})
    assert code == 0, output
