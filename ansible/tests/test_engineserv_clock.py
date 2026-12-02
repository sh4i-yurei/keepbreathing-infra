"""Exercise EngineServ's clock verification through Ansible."""

import json
import os
from pathlib import Path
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
    playbook = tmp_path / "clock.yml"
    playbook.write_text(
        "---\n- name: Check EngineServ clock\n  hosts: localhost\n  connection: local\n"
        "  gather_facts: false\n  become: false\n  tasks:\n"
        "    - name: Check clock\n      ansible.builtin.import_role:\n"
        "        name: engineserv\n        tasks_from: clock-verify\n"
    )
    env = {key: os.environ[key] for key in ("PATH", "HOME")}
    env["PATH"] = f"{tmp_path}:{env['PATH']}"
    env.update(ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"), ANSIBLE_NOCOLOR="1")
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
    result = subprocess.run(
        command, cwd=ANSIBLE, env=env, capture_output=True, text=True
    )
    output = result.stdout + result.stderr
    if message is None:
        assert result.returncode == 0, output
        assert "failed=0" in output
    else:
        assert result.returncode == 2, output
        fatal = next(
            line
            for line in output.splitlines()
            if line.startswith("fatal: [localhost]: FAILED! => ")
        )
        assert json.loads(fatal.split(" => ", 1)[1])["msg"] == message
