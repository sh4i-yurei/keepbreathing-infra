"""Tests for the check that finds negated commands errexit skips, and for ci.yml's own checks."""

import os
import re
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest
import yaml

from ci.errexit_check import (
    ACCEPTED_SHELLS,
    ErrexitCheckError,
    Finding,
    find_skipped_negations,
)
from ci.run_driver import SHELLS

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"
REFUSAL_STEP = "Refuse existing backup prune test resources"
CLEANUP_STEP = "Backup prune role integration cases and cleanup"
FAILURE_STEP = "Failure after role cleans up all test resources"
FAILURE_LOG = "/tmp/backup-prune-failure.log"


def write_workflow(tmp_path, text):
    path = tmp_path / "workflow.yml"
    path.write_text(textwrap.dedent(text))
    return path


def script_workflow(tmp_path, *scripts):
    """Write one job, demo, with one unnamed `run: |` step for each script."""
    text = "jobs:\n  demo:\n    steps:\n"
    for script in scripts:
        text += "      - run: |\n" + textwrap.indent(script, " " * 10) + "\n"
    path = tmp_path / "workflow.yml"
    path.write_text(text)
    return path


def lines_holding(path, text):
    """The 1-based numbers of the file's lines that hold the text."""
    return [
        number
        for number, line in enumerate(path.read_text().splitlines(), 1)
        if text in line
    ]


def refusal(path):
    with pytest.raises(ErrexitCheckError) as error:
        find_skipped_negations(path)
    return str(error.value)


# G1
def test_no_step_in_ci_holds_a_negation_errexit_skips():
    findings = find_skipped_negations(WORKFLOW)

    assert findings == [], "errexit skips these negations:\n" + "\n".join(
        f"{finding.job}, {finding.step}, ci.yml line {finding.line}"
        for finding in findings
    )


# G2
def test_a_middle_negation_is_found_and_a_last_one_is_not(tmp_path):
    path = write_workflow(
        tmp_path,
        """\
        jobs:
          reusable:
            uses: ./.github/workflows/other.yml
          demo:
            steps:
              - uses: actions/checkout@v7
              - name: checks the account
                run: |
                  id x
                  ! id y
                  echo z
              - name: checks the log
                shell: bash
                run: |
                  id x
                  ! grep -q a f
        """,
    )

    assert find_skipped_negations(path) == [Finding("demo", "checks the account", 10)]


# G3
@pytest.mark.parametrize(
    "form",
    [
        "true && ! id y",
        "false || ! id y",
        "case a in\n  a) ! id y ;;\nesac",
        "x=$(! id y; echo q)",
        "! id y | grep q",
        "f() { ! id y; }\nf",
        "{ ! id y; }",
        "if a; then :; else ! id y; fi",
        "if a; then :; elif c; then ! id y; fi",
        "if ! id y; true; then :; fi",
        "while ! id y; false; do :; done",
        "{ ! id y; echo q; } && true",
        "if { ! id y; true; }; then :; fi",
    ],
)
def test_a_negation_whose_status_nothing_uses_is_found(tmp_path, form):
    path = script_workflow(tmp_path, f"id x\n{form}\necho z")

    [line] = lines_holding(path, "! id y")
    assert find_skipped_negations(path) == [Finding("demo", 0, line)]


def test_a_function_negation_under_an_unlisted_ast_key_is_found(tmp_path):
    path = script_workflow(tmp_path, "f() ! true\necho after")

    assert find_skipped_negations(path) == [
        Finding("demo", 0, *lines_holding(path, "! true"))
    ]


# G4
def test_a_negation_whose_status_is_used_is_not_found(tmp_path):
    path = script_workflow(
        tmp_path,
        textwrap.dedent(
            """\
            echo start
            if ! grep -q a f; then exit 1; fi
            if a; then :; elif ! b; then :; fi
            while ! a; do :; done
            until ! a; do :; done
            ! a && b
            ! a || b
            a && ! b && c
            ! a && b &
            if a && ! b; then :; fi
            test ! -e /x
            [[ ! -e /x ]]
            sleep 1 & listener=$!
            echo end"""
        ),
    )

    assert find_skipped_negations(path) == []


# G5
def test_a_last_line_uses_a_chain_but_not_a_group(tmp_path):
    path = script_workflow(
        tmp_path,
        "echo a\ntrue && ! false",
        "echo a\nfalse || ! true",
        "echo a\n( ! true )",
        "echo a\n{ ! true; }",
    )

    assert find_skipped_negations(path) == [
        Finding("demo", 2, *lines_holding(path, "( ! true )")),
        Finding("demo", 3, *lines_holding(path, "{ ! true; }")),
    ]


# G6
def test_a_script_shfmt_cannot_parse_is_refused(tmp_path):
    path = write_workflow(
        tmp_path,
        """\
        jobs:
          demo:
            steps:
              - name: broken
                run: |
                  if true; then
        """,
    )

    assert refusal(path) == (
        "demo step broken: shfmt can't parse its script: "
        "1:10: `then` must be followed by a statement list"
    )


# G7
def test_github_expressions_do_not_move_the_line(tmp_path):
    path = script_workflow(
        tmp_path,
        textwrap.dedent(
            """\
            echo "${{ github.ref }}"
            echo "${{
              github.event_name == 'push' &&
              github.ref }}"
            ! id y
            echo z"""
        ),
    )

    assert find_skipped_negations(path) == [Finding("demo", 0, 9)]


# G8
@pytest.mark.parametrize(
    ("text", "message"),
    [
        (
            """\
            jobs:
              demo:
                steps:
                  - name: odd
                    shell: sh
                    run: id y
            """,
            "demo step odd: uses shell sh, and only bash is checked",
        ),
        (
            """\
            jobs:
              demo:
                defaults:
                  run:
                    shell: bash
                steps:
                  - run: id y
            """,
            "demo: sets a default shell, which this check doesn't read",
        ),
        (
            """\
            defaults:
              run:
                shell: bash
            jobs:
              demo:
                steps:
                  - run: id y
            """,
            "the workflow: sets a default shell, which this check doesn't read",
        ),
        (
            """\
            jobs:
              demo:
                container: alpine
                steps:
                  - shell: bash
                    run: id y
                  - run: id y
            """,
            "demo step 1: names no shell in a job with a container, where GitHub runs sh",
        ),
    ],
)
def test_a_shell_the_check_cannot_be_sure_of_is_refused(tmp_path, text, message):
    assert refusal(write_workflow(tmp_path, text)) == message


@pytest.mark.parametrize(
    "setting", ["defaults: {run: {working-directory: x}}", "container: alpine"]
)
def test_settings_that_leave_the_shell_alone_are_checked(tmp_path, setting):
    path = write_workflow(
        tmp_path,
        f"""\
        jobs:
          demo:
            {setting}
            steps:
              - uses: actions/checkout@v7
              - shell: bash
                run: |
                  ! id y
                  echo z
        """,
    )

    assert find_skipped_negations(path) == [Finding("demo", 1, 8)]


# G9
def test_shfmt_is_found_beside_python_and_its_absence_is_refused(tmp_path, monkeypatch):
    path = script_workflow(tmp_path, "! id y\necho z")
    empty = tmp_path / "empty"
    empty.mkdir()
    stand_in(tmp_path / "venv", "shfmt", """echo '{"Type":"File"}'""")
    monkeypatch.setenv("PATH", str(empty))

    monkeypatch.setattr(sys, "executable", str(tmp_path / "venv" / "python"))
    assert find_skipped_negations(path) == []

    monkeypatch.setattr(sys, "executable", str(empty / "python"))
    assert refusal(path) == (
        "demo step 0: shfmt-py isn't installed; run the python job's install_command "
        "from .github/workflows/ci.yml"
    )


def test_shfmt_on_path_is_used_when_python_has_no_adjacent_copy(tmp_path, monkeypatch):
    path = script_workflow(tmp_path, "! id y\necho z")
    folder = tmp_path / "bin"
    stand_in(
        folder,
        "shfmt",
        """echo '{"Stmts":[{"Pos":{"Line":1},"Negated":true},{"Pos":{"Line":2}}]}'""",
    )
    monkeypatch.setenv("PATH", str(folder))
    monkeypatch.setattr(sys, "executable", str(tmp_path / "absent" / "python"))

    assert find_skipped_negations(path) == [
        Finding("demo", 0, *lines_holding(path, "! id y"))
    ]


# G10
def test_the_accepted_shells_are_the_ones_the_runner_starts_with_errexit():
    assert ACCEPTED_SHELLS == set(SHELLS)
    for arguments in SHELLS.values():
        assert arguments[0] == "bash"
        assert any(re.fullmatch("-[a-z]*e[a-z]*", word) for word in arguments[1:])


# G11
def test_lines_are_mapped_for_plain_and_literal_scripts(tmp_path):
    path = write_workflow(
        tmp_path,
        """\
        jobs:
          demo:
            steps:
              - run: ! id y
              - run: |-
                  id x
                  ! id y
                  echo z
              - run: true; ! id y; echo z
        """,
    )

    assert find_skipped_negations(path) == [
        Finding("demo", 1, 7),
        Finding("demo", 2, 9),
    ]


@pytest.mark.parametrize(
    ("run", "reason"),
    [
        (">\n    id x\n    ! id y", "its run lines can't be mapped to the file"),
        ('"id x\n    ! id y"', "its run lines can't be mapped to the file"),
        ("id x\n    id y", "its run lines can't be mapped to the file"),
        ("{id: y}", "its run isn't a string"),
    ],
)
def test_a_run_whose_lines_cannot_be_mapped_is_refused(tmp_path, run, reason):
    path = tmp_path / "workflow.yml"
    step = textwrap.indent(f"- name: odd\n  run: {run}\n", " " * 6)
    path.write_text(f"jobs:\n  demo:\n    steps:\n{step}")

    assert refusal(path) == f"demo step odd: {reason}"


# G12
def test_a_backgrounded_last_line_is_found(tmp_path):
    path = script_workflow(tmp_path, "true\n! id y &", "true\ntrue && ! id y &")

    first, second = lines_holding(path, "! id y &")
    assert find_skipped_negations(path) == [
        Finding("demo", 0, first),
        Finding("demo", 1, second),
    ]


def test_multiline_expression_preserves_a_condition_last_statement(tmp_path):
    path = script_workflow(
        tmp_path,
        "if ! ${{\n  github.ref\n}}\nthen :; fi\necho z",
    )

    assert find_skipped_negations(path) == []


def backup_prune_step(name):
    workflow = yaml.safe_load(WORKFLOW.read_text())
    [step] = [
        step
        for step in workflow["jobs"]["backup-prune"]["steps"]
        if step.get("name") == name
    ]
    return step


def check_line(step, text):
    """The step's one line that holds the text."""
    [line] = [line for line in step["run"].splitlines() if text in line]
    return line


def stand_in(folder, name, body):
    folder.mkdir(exist_ok=True)
    path = folder / name
    path.write_text(f"#!/bin/sh\n{body}\n")
    path.chmod(0o755)


def run_check(tmp_path, step, line, **commands):
    """Run a committed line as GitHub runs its step, with stand-ins first on PATH."""
    folder = tmp_path / "bin"
    folder.mkdir(exist_ok=True)
    for name, body in commands.items():
        stand_in(folder, name, body)
    script = tmp_path / "step.sh"
    script.write_text(f"{line}\necho REACHED\n")
    return subprocess.run(
        [*SHELLS[step.get("shell")], str(script)],
        env={**os.environ, "PATH": f"{folder}{os.pathsep}{os.environ['PATH']}"},
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )


def assert_stopped(result, message=""):
    assert result.returncode != 0, result.stdout
    assert message in result.stdout
    assert "REACHED" not in result.stdout


def assert_went_on(result):
    assert result.returncode == 0, result.stdout
    assert result.stdout.endswith("REACHED\n")


SUDO = 'exec "$@"'


# C1, C2 and C6
@pytest.mark.parametrize(
    ("name", "message"),
    [
        (REFUSAL_STEP, "bptest survived unit refusal"),
        (CLEANUP_STEP, "bptest survived cleanup"),
        (FAILURE_STEP, "bptest survived failure cleanup"),
    ],
)
def test_a_surviving_account_stops_the_step(tmp_path, name, message):
    step = backup_prune_step(name)
    if name == REFUSAL_STEP:
        lines = step["run"].splitlines()
        line = lines[lines.index("test -e /etc/systemd/system/backup-prune@.timer") + 1]
    else:
        line = check_line(step, "id bptest")

    survived = run_check(tmp_path, step, line, id='[ "$*" = bptest ]')
    assert_stopped(survived, f"ASSERTION FAILED: {message}\n")

    assert_went_on(run_check(tmp_path, step, line, id="exit 1"))


# C3 and C7
@pytest.mark.parametrize(
    ("name", "message"),
    [
        (CLEANUP_STEP, "backup.img loop device survived cleanup"),
        (FAILURE_STEP, "backup.img loop device survived failure cleanup"),
    ],
)
def test_a_surviving_loop_device_stops_the_step(tmp_path, name, message):
    step = backup_prune_step(name)
    line = check_line(step, "losetup --list")

    def run(losetup):
        return run_check(tmp_path, step, line, sudo=SUDO, losetup=losetup)

    only_list = '[ "$*" = --list ] || exit 2\n'
    survived = run(only_list + "echo '/dev/loop0: []: (/tmp/backup.img)'")
    assert_stopped(survived, f"ASSERTION FAILED: {message}\n")

    assert_went_on(run(only_list))

    assert_stopped(run("exit 1"))


# C4 and C8
@pytest.mark.parametrize(
    ("name", "message"),
    [
        (CLEANUP_STEP, "backup-prune-weed container survived cleanup"),
        (FAILURE_STEP, "backup-prune-weed container survived failure cleanup"),
    ],
)
def test_a_surviving_container_stops_the_step(tmp_path, name, message):
    step = backup_prune_step(name)
    line = check_line(step, "container exists backup-prune-weed")

    def run(status):
        podman = (
            '[ "$*" = "container exists backup-prune-weed" ] || exit 125\n'
            f"exit {status}"
        )
        return run_check(tmp_path, step, line, sudo=SUDO, podman=podman)

    assert_stopped(run(0), f"ASSERTION FAILED: {message}\n")

    assert_went_on(run(1))

    assert_stopped(run(125), "ASSERTION FAILED: podman container exists exited 125\n")


# C5
def test_a_reported_cleanup_failure_stops_the_step(tmp_path):
    step = backup_prune_step(FAILURE_STEP)
    line = check_line(step, "CLEANUP FAILED:")
    assert FAILURE_LOG in line
    log = tmp_path / "driver.log"
    line = line.replace(FAILURE_LOG, str(log))

    log.write_text("CLEANUP FAILED: x\n")
    assert_stopped(
        run_check(tmp_path, step, line),
        "ASSERTION FAILED: driver reported a cleanup failure\n",
    )

    log.write_text("ok\n")
    assert_went_on(run_check(tmp_path, step, line))
