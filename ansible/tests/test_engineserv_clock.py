"""Exercise EngineServ's clock verification through Ansible."""

import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess

import pytest


ANSIBLE = Path(__file__).resolve().parents[1]
R3 = "\n".join(
    (
        "Reference ID    : C0A80401 (192.168.4.1)",
        "Stratum         : 3",
        "System time     : 0.000069744 seconds slow of NTP time",
        "Leap status     : Normal",
    )
)


def run_clock_verify(
    tmp_path: Path, path: str, check: bool = False
) -> subprocess.CompletedProcess[str]:
    playbook = tmp_path / "clock.yml"
    playbook.write_text(
        "---\n- name: Check EngineServ clock\n  hosts: localhost\n  connection: local\n"
        "  gather_facts: false\n  become: false\n  tasks:\n"
        "    - name: Check clock\n      ansible.builtin.import_role:\n"
        "        name: engineserv\n        tasks_from: clock-verify\n"
    )
    env = {
        "PATH": path,
        "HOME": os.environ["HOME"],
        "ANSIBLE_CONFIG": str(ANSIBLE / "ansible.cfg"),
        "ANSIBLE_NOCOLOR": "1",
    }
    command = [
        "ansible-playbook",
        "-i",
        "localhost,",
        str(playbook),
        "-e",
        "ansible_become=false",
    ]
    if check:
        command.append("--check")
    return subprocess.run(command, cwd=ANSIBLE, env=env, capture_output=True, text=True)


def failure_message(output: str) -> str:
    fatal = next(
        line
        for line in output.splitlines()
        if line.startswith("fatal: [localhost]: FAILED! => ")
    )
    return json.loads(fatal.split(" => ", 1)[1])["msg"]


def link_programs_except(name: str, folder: Path) -> None:
    """Link every program on the PATH into folder, except the one called name."""
    folder.mkdir()
    for entry in filter(os.path.isdir, os.environ["PATH"].split(os.pathsep)):
        for program in Path(entry).absolute().iterdir():
            link = folder / program.name
            if (
                program.name != name
                and not link.is_symlink()
                and program.is_file()
                and os.access(program, os.X_OK)
            ):
                link.symlink_to(program)


@pytest.mark.parametrize(
    ("report", "exit_code", "check", "message"),
    [
        (R3, 0, False, None),
        (R3, 0, True, None),
        (
            R3.replace("0.000069744 seconds slow", "0.150000000 seconds fast"),
            0,
            False,
            "engineserv: chrony reports the system time 0.150000000 seconds off its source; the limit is 0.1 seconds",
        ),
        (
            R3.replace("0.000069744 seconds slow", "0.100000000 seconds slow"),
            0,
            False,
            "engineserv: chrony reports the system time 0.100000000 seconds off its source; the limit is 0.1 seconds",
        ),
        (
            R3.replace("Normal", "Not synchronised"),
            0,
            False,
            "engineserv: chrony reports leap status Not synchronised; it must be Normal",
        ),
        (
            R3.replace("Normal", "Not synchronised").replace(
                "0.000069744 seconds slow", "0.150000000 seconds fast"
            ),
            0,
            False,
            "engineserv: chrony reports leap status Not synchronised; it must be Normal",
        ),
        (
            "chronyd is not running",
            1,
            False,
            "engineserv: chronyc -n tracking failed: chronyd is not running",
        ),
    ],
)
def test_clock_verify(
    tmp_path: Path, report: str, exit_code: int, check: bool, message: str | None
) -> None:
    chronyc = tmp_path / "chronyc"
    channel = "stderr" if exit_code else "stdout"
    chronyc.write_text(
        f"#!/usr/bin/env bash\ncat <<'EOF' 1>&{2 if channel == 'stderr' else 1}\n{report}\nEOF\nexit {exit_code}\n"
    )
    chronyc.chmod(0o755)
    result = run_clock_verify(tmp_path, f"{tmp_path}:{os.environ['PATH']}", check)
    output = result.stdout + result.stderr
    if message is None:
        assert result.returncode == 0, output
        assert "failed=0" in output
    else:
        assert result.returncode == 2, output
        assert failure_message(output) == message


def test_clock_verify_says_why_a_missing_chronyc_failed(tmp_path: Path) -> None:
    # A real chronyc may be installed, so the whole PATH is replaced, not prefixed.
    programs = tmp_path / "programs"
    link_programs_except("chronyc", programs)
    assert shutil.which("chronyc", path=str(programs)) is None
    result = run_clock_verify(tmp_path, str(programs))
    output = result.stdout + result.stderr
    assert result.returncode == 2, output
    assert (
        failure_message(output)
        == "engineserv: chronyc -n tracking failed: Error executing command."
    )


@pytest.mark.parametrize(
    ("stdout", "stderr", "reason"),
    [
        pytest.param(
            "",
            "",
            "The command exited with a non-zero return code.",
            id="silent",
        ),
        pytest.param(
            "506 Cannot talk to daemon\n",
            "",
            "506 Cannot talk to daemon",
            id="stdout-only",
        ),
        pytest.param(
            "506 Cannot talk to daemon\n",
            "chronyd is not running\n",
            "chronyd is not running",
            id="stderr-before-stdout",
        ),
        pytest.param(
            "  506 Cannot talk to daemon  \n",
            "  \n",
            "506 Cannot talk to daemon",
            id="blank-stderr-padded-stdout",
        ),
        pytest.param(
            "  \n",
            "",
            "The command exited with a non-zero return code.",
            id="blank-stdout",
        ),
        pytest.param(
            "",
            "  chronyd is not running  \n",
            "chronyd is not running",
            id="padded-stderr",
        ),
    ],
)
def test_clock_verify_says_why_chronyc_failed(
    tmp_path: Path, stdout: str, stderr: str, reason: str
) -> None:
    chronyc = tmp_path / "chronyc"
    chronyc.write_text(
        "#!/usr/bin/env bash\n"
        f"printf %s {shlex.quote(stdout)}\n"
        f"printf %s {shlex.quote(stderr)} >&2\n"
        "exit 1\n"
    )
    chronyc.chmod(0o755)
    result = run_clock_verify(tmp_path, f"{tmp_path}:{os.environ['PATH']}")
    output = result.stdout + result.stderr
    assert result.returncode == 2, output
    assert (
        failure_message(output) == f"engineserv: chronyc -n tracking failed: {reason}"
    )
