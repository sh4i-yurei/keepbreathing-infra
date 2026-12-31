"""Repository CI must exercise Python tests on every pull request and every push to main."""

from pathlib import Path
import re

import pytest
import yaml

from ci.run_driver import job_steps


ROOT = Path(__file__).resolve().parents[2]
COLLECTION_JOBS = (
    "b2-bucket",
    "b2-copy",
    "backup-prune",
    "backup-server",
    "baseline-container-account",
    "break-glass-sheet",
    "engineserv-host",
    "engineserv-postgres",
    "hub-backup-disk",
    "hub-pull",
    "openbao",
    "openbao-backup",
    "openbao-client",
    "openbao-config",
    "staging",
    "ticket-band",
    "vaultwarden-backup",
    "web",
    "ansible-lint",
    "syntax-check",
)
INSTALL = "ansible-galaxy collection install -r collections/requirements.yml"
CACHE_KEY = "${{ runner.os }}-ansible-collections-${{ hashFiles('ansible/collections/requirements.yml') }}"
REQUIRED_CHECKS = (
    "The `main` ruleset requires `ansible-lint`, `syntax-check`, "
    "`python / checks` and `tailscale / checks` by name."
)


def architecture_row(piece):
    return next(
        line.split(" | ")
        for line in (ROOT / "ARCHITECTURE.md").read_text().splitlines()
        if line.startswith(f"| `{piece}` |")
    )


def workflow():
    return yaml.load(
        (ROOT / ".github/workflows/ci.yml").read_text(), Loader=yaml.BaseLoader
    )


def test_collection_install_has_immediately_preceding_cache():
    jobs = workflow()["jobs"]
    collection_jobs = {
        name
        for name, job in jobs.items()
        if any(step.get("run") == INSTALL for step in job.get("steps", []))
    }
    assert collection_jobs == set(COLLECTION_JOBS)
    for name in sorted(collection_jobs):
        steps = jobs[name]["steps"]
        installs = [
            index for index, step in enumerate(steps) if step.get("run") == INSTALL
        ]
        assert len(installs) == 1, name
        install_index = installs[0]
        assert steps[install_index] == {"run": INSTALL}, name
        assert steps[install_index - 1] == {
            "uses": "actions/cache@v6",
            "with": {
                "path": "~/.ansible/collections",
                "key": CACHE_KEY,
            },
        }, name


@pytest.mark.parametrize(
    "job",
    (
        "openbao",
        "b2-bucket",
        "ticket-band",
        "baseline-container-account",
        "openbao-config",
        "staging",
        "openbao-client",
        "openbao-backup",
        "web",
    ),
)
def test_local_runner_run_steps_match_main(job, tmp_path):
    source = ROOT / ".github/workflows/ci.yml"
    data = workflow()
    for spec in data["jobs"].values():
        if "steps" in spec:
            spec["steps"] = [
                step
                for step in spec["steps"]
                if not step.get("uses", "").startswith("actions/cache@")
            ]
    without_cache = tmp_path / "ci.yml"
    without_cache.write_text(yaml.safe_dump(data))
    assert job_steps(source, job) == job_steps(without_cache, job)


def test_architecture_describes_collection_cache_and_python_exception():
    row = next(
        line
        for line in (ROOT / "ARCHITECTURE.md").read_text().splitlines()
        if line.startswith("| `.github/workflows/ci.yml` |")
    )
    assert (
        "twenty jobs restore Ansible collections from a cache keyed on `ansible/collections/requirements.yml`"
        in row
    )
    assert (
        "the `python` job's install runs in `ci-workflows`' shared workflow without it"
        in row
    )


def test_docs_describe_pull_request_and_main_trigger() -> None:
    agents = (ROOT / "AGENTS.md").read_text()
    row = next(
        line
        for line in (ROOT / "ARCHITECTURE.md").read_text().splitlines()
        if line.startswith("| `.github/workflows/ci.yml` |")
    )
    assert "on every pull request and on every push to `main`" in agents
    assert "on every pull request and every push to `main`." in row
    assert (
        "The `changes` job selects drivers for pull requests; main runs all drivers."
        in row
    )
    assert "branch push" not in agents
    assert "branch push" not in row


def test_docs_name_every_required_check():
    agents = " ".join((ROOT / "AGENTS.md").read_text().split())
    interface = architecture_row(".github/workflows/ci.yml")[2]
    assert REQUIRED_CHECKS in agents
    assert "requires the lint and syntax jobs" not in agents
    assert interface.startswith(REQUIRED_CHECKS)


def test_ci_row_names_what_fails_each_kind_of_job():
    row = architecture_row(".github/workflows/ci.yml")
    assert (
        "The `tailscale` job checks every grant in `tailscale/policy.hujson` "
        "against Tailscale's validate endpoint on every pull request and "
        "every push to `main`."
    ) in row[1]
    assert row[3] == (
        "A role, backup, restore or refusal-check regression fails its job; "
        "an alert rule, rule test, Alertmanager configuration or route, or "
        "Alloy relabel regression fails `hub-rules`; and a policy Tailscale "
        "refuses, a failing policy test, or a grant whose deleted or widened "
        "copy no test catches fails `tailscale`."
    )


def test_policy_row_says_ci_checks_the_policy():
    row = architecture_row("tailscale/policy.hujson")
    assert row[2].endswith(
        "The `tailscale` CI job validates it and checks every grant's deleted "
        "and widened copies on every pull request and every push to `main`."
    )
    assert row[3].endswith(
        "A grant no test catches when deleted or widened fails that job."
    )


def test_python_job_and_pull_request_trigger() -> None:
    data = workflow()
    assert data["on"] == {"push": {"branches": ["main"]}, "pull_request": {}}
    # The commit moves with each update, so only its form is fixed, and both callers name the same one.
    prefix, _, commit = data["jobs"]["python"]["uses"].partition("@")
    assert prefix == "sh4i-yurei/ci-workflows/.github/workflows/python.yml"
    assert re.fullmatch(r"[0-9a-f]{40}", commit)
    assert data["jobs"]["tailscale"]["uses"] == (
        f"sh4i-yurei/ci-workflows/.github/workflows/tailscale.yml@{commit}"
    )
    assert data["jobs"]["python"]["with"] == {
        "coverage_floor": "100",
        "caller_workflow": ".github/workflows/ci.yml",
        "caller_job": "python",
        "system_packages": '["podman", "openssh-server", "sudo"]',
        "install_command": (
            "python -m pip install -r requirements.txt pytest==9.1.1 "
            "pytest-cov==7.1.0 shfmt-py==4.3.0 && ansible-galaxy collection install "
            "-r ansible/collections/requirements.yml"
        ),
    }


def test_architecture_lists_every_folder_with_a_bash_driver():
    description = architecture_row("ansible/tests/")[1]
    before, found, _ = description.partition(" have bash drivers and test playbooks")
    assert found
    listed = set(re.findall(r"`([^`]+)/`", before.rsplit(". ", 1)[-1]))
    drivers = {path.parent.name for path in (ROOT / "ansible/tests").glob("*/run.sh")}
    assert listed == drivers
