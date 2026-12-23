"""Find negated commands in a workflow's steps whose failure errexit ignores.

GitHub runs a step's script with bash -e, but bash never exits on a pipeline that starts with
an exclamation mark. Such a check can only fail its step where something uses its status, so
find_skipped_negations reads each script's syntax tree from shfmt and returns the others.
Whatever it can't read exactly as GitHub runs it is an error, never an empty result.
"""

import json
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

import yaml

# The shells whose steps run in bash with errexit: no shell named, and bash.
ACCEPTED_SHELLS = frozenset({None, "bash"})

EXPRESSION = re.compile(r"\$\{\{.*?\}\}", re.DOTALL)
PLACEHOLDER = "GHEXPR"


class ErrexitCheckError(ValueError):
    """The workflow holds something the check can't read exactly."""


@dataclass(frozen=True)
class Finding:
    job: str
    step: str | int
    line: int


def find_skipped_negations(workflow_path):
    """Return a Finding for each negated statement whose exit status nothing uses."""
    workflow = yaml.compose(Path(workflow_path).read_bytes())
    _refuse_default_shell(workflow, "the workflow")
    findings = []
    for job_key, job in _get(workflow, "jobs").value:
        _refuse_default_shell(job, job_key.value)
        steps = _get(job, "steps")
        if steps is None:
            continue
        container = _get(job, "container") is not None
        for index, step in enumerate(steps.value):
            run = _get(step, "run")
            if run is None:
                continue
            name = _text(step, "name")
            label = index if name is None else name
            try:
                _refuse_shell(_text(step, "shell"), container)
                lines = _skipped_file_lines(run)
            except ErrexitCheckError as error:
                raise ErrexitCheckError(
                    f"{job_key.value} step {label}: {error}"
                ) from error
            findings += [Finding(job_key.value, label, line) for line in lines]
    return findings


def _get(mapping, key):
    for name, value in mapping.value:
        if name.value == key:
            return value
    return None


def _text(mapping, key):
    node = _get(mapping, key)
    return None if node is None else node.value


def _refuse_default_shell(owner, label):
    defaults = _get(owner, "defaults")
    run = None if defaults is None else _get(defaults, "run")
    if run is not None and _get(run, "shell") is not None:
        raise ErrexitCheckError(
            f"{label}: sets a default shell, which this check doesn't read"
        )


def _refuse_shell(shell, container):
    if shell not in ACCEPTED_SHELLS:
        raise ErrexitCheckError(f"uses shell {shell}, and only bash is checked")
    if container and shell is None:
        raise ErrexitCheckError(
            "names no shell in a job with a container, where GitHub runs sh"
        )


def _skipped_file_lines(run):
    if not isinstance(run, yaml.ScalarNode):
        raise ErrexitCheckError("its run isn't a string")
    # PyYAML counts lines from 0 and shfmt from 1, so a plain run needs no correction, and a
    # literal block starts one line below its run key.
    if run.style == "|":
        before = run.start_mark.line + 1
    elif run.style is None and run.start_mark.line == run.end_mark.line:
        before = run.start_mark.line
    else:
        raise ErrexitCheckError("its run lines can't be mapped to the file")
    script = EXPRESSION.sub(
        lambda match: PLACEHOLDER + "\n" * match[0].count("\n"), run.value
    )
    tree = _parse(script)
    return sorted(before + line for line in _in_order(tree.get("Stmts", [])))


def _parse(script):
    shfmt = shutil.which("shfmt") or shutil.which(
        "shfmt", path=Path(sys.executable).parent
    )
    if shfmt is None:
        raise ErrexitCheckError(
            "shfmt-py isn't installed; run the python job's install_command "
            "from .github/workflows/ci.yml"
        )
    result = subprocess.run(
        [shfmt, "-ln", "bash", "--to-json"],
        input=script.encode(),
        capture_output=True,
    )
    if result.returncode != 0:
        raise ErrexitCheckError(
            f"shfmt can't parse its script: {result.stderr.decode().strip()}"
        )
    return json.loads(result.stdout)


def _in_order(statements):
    """Walk a list whose last statement gives the whole list its status, which is used."""
    for position, statement in enumerate(statements, 1):
        yield from _skipped(statement, position == len(statements))


def _skipped(node, used):
    """Yield the script line of each negated statement under node whose status is unused.

    used says whether something uses node's own exit status. Every key is walked, and any key
    not named here clears it, so a statement in an unlisted construct is still seen.
    """
    if isinstance(node, list):
        for item in node:
            yield from _skipped(item, False)
    if not isinstance(node, dict):
        return
    # Nothing waits for the status of a command that runs in the background.
    used = used and not node.get("Background")
    if node.get("Negated") and not used:
        yield node["Pos"]["Line"]
    chain = node.get("Op") in ("&&", "||")
    for key, value in node.items():
        if key == "Cond" and isinstance(value, list):
            yield from _in_order(value)
        elif chain and key == "X":
            yield from _skipped(value, True)
        elif key == "Cmd" or (chain and key == "Y"):
            yield from _skipped(value, used)
        else:
            yield from _skipped(value, False)
