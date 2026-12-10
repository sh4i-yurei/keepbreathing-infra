#!/usr/bin/env python3
"""Check the rendered hub Alloy relabel rules with real journal files."""

import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import time
import uuid


ROOT = Path(__file__).resolve().parents[2]
TEMPLATE = ROOT / "roles/hub/templates/alloy-config.alloy.j2"
DEFAULTS = ROOT / "roles/hub/defaults/main.yml"
LEVELS = ["emerg", "alert", "crit", "error", "warning", "notice", "info", "debug"]
ROWS = [
    ("case1-hub", "hub", "session-c4711.scope", "session.scope", 0, "kernel"),
    ("case2-hub", "hub", "session-12.scope", "session.scope", 1, "syslog"),
    ("case3", "hub", "sshd.service", "sshd.service", 2, "journal"),
    (
        "case4",
        "hub",
        "session-c4711.scope.extra",
        "session-c4711.scope.extra",
        3,
        "stdout",
    ),
    ("case5", "hub", "user@1000.service", "user@1000.service", 4, "audit"),
    ("case8", "hub", "x-session-12.scope", "x-session-12.scope", 5, "driver"),
    ("case1-web", "web", "session-c4711.scope", "session.scope", 6, "service"),
    ("case2-web", "web", "session-12.scope", "session.scope", 7, "container"),
    ("case-mail", "mail", "mail.service", "mail.service", 6, "journal"),
]


def render(scratch):
    template = Path(os.environ.get("HUB_ALLOY_TEMPLATE", TEMPLATE))
    config = scratch / "config.alloy"
    result = subprocess.run(
        [
            "ansible-playbook",
            "-i",
            "localhost,",
            "tests/hub_alloy/render.yml",
            "-e",
            f"hub_alloy_template={template}",
            "-e",
            f"hub_alloy_output={config}",
            "-e",
            json.dumps({"hub_journal_sources": [{"name": "web"}, {"name": "mail"}]}),
        ],
        cwd=ROOT,
        capture_output=True,
        text=True,
    )
    if result.returncode:
        raise RuntimeError(
            f"Alloy template render failed:\n{result.stdout}{result.stderr}"
        )
    original = config.read_text()
    changed = original.replace(
        "loki.write.local.receiver", "loki.echo.journal_test.receiver"
    )
    if changed == original:
        raise AssertionError("rendered config did not contain the write receiver")
    config.write_text(changed + '\nloki.echo "journal_test" {}\n')
    return config


def write_export(path, rows, boot_id):
    now_us = time.time_ns() // 1000
    with path.open("w") as stream:
        for index, (case, host, unit, _wanted, priority, transport) in enumerate(rows):
            fields = {
                "__REALTIME_TIMESTAMP": str(now_us + index),
                "__MONOTONIC_TIMESTAMP": str(index + 1),
                "_BOOT_ID": boot_id,
                "_SYSTEMD_UNIT": unit,
                "SYSLOG_IDENTIFIER": case,
                "PRIORITY": str(priority),
                "_TRANSPORT": transport,
                "_HOSTNAME": host,
                "MESSAGE": case,
            }
            stream.write(
                "\n".join(f"{key}={value}" for key, value in fields.items()) + "\n\n"
            )


def make_journals(scratch):
    journal = scratch / "journal"
    (journal / "remote").mkdir(parents=True)
    writer = os.environ.get(
        "HUB_ALLOY_JOURNAL_REMOTE", "/usr/lib/systemd/systemd-journal-remote"
    )
    boot_id = uuid.uuid4().hex
    for host in ("hub", "web", "mail"):
        directory = journal if host == "hub" else journal / "remote" / host
        directory.mkdir(exist_ok=True)
        exported = scratch / f"{host}.export"
        write_export(exported, [row for row in ROWS if row[1] == host], boot_id)
        with exported.open("rb") as stream:
            result = subprocess.run(
                [writer, "--output", str(directory / "test.journal"), "-"],
                stdin=stream,
                capture_output=True,
                text=True,
            )
        if result.returncode or "writing 0 entries" in result.stderr:
            raise RuntimeError(
                f"journal writer failed for {host}: {result.stdout}{result.stderr}"
            )
    for path in journal.rglob("*"):
        path.chmod(0o755 if path.is_dir() else 0o644)
    return journal


def echoed_entries(output):
    found = {}
    for line in output.splitlines():
        unescaped = line.replace('\\"', '"')
        for case, *_ in ROWS:
            if re.search(rf"(?<![\w-]){re.escape(case)}(?![\w-])", unescaped):
                for block in re.findall(r"\{[^{}]*\}", unescaped):
                    labels = dict(re.findall(r'(\w+)="([^"]*)"', block))
                    if "host" in labels:
                        found[case] = labels
    return found


def mismatches(found):
    failures = []
    for case, host, _unit, wanted, priority, transport in ROWS:
        expected = {
            "host": host,
            "unit": wanted,
            "identifier": case,
            "level": LEVELS[priority],
            "transport": transport,
            "job": f"loki.source.journal.{host}",
        }
        actual = found.get(case)
        if actual != expected:
            if actual is not None and any(
                actual.get(label) != expected[label]
                for label in ("identifier", "level", "transport")
            ):
                failures.append(f"FAIL case6 {case}: expected {expected}, got {actual}")
            else:
                failures.append(f"FAIL {case}: expected {expected}, got {actual}")
    return failures


def run_alloy(scratch, config, journal):
    runtime = shlex.split(os.environ.get("HUB_ALLOY_RUNTIME", "docker"))
    image = next(
        line.split(": ", 1)[1]
        for line in DEFAULTS.read_text().splitlines()
        if line.startswith("hub_alloy_image: ")
    )
    storage = scratch / "storage"
    storage.mkdir()
    storage.chmod(0o777)
    command = runtime + [
        "run",
        "--rm",
        "-v",
        f"{config}:/etc/alloy/config.alloy:ro,Z",
        "-v",
        f"{journal}:/var/log/journal:ro,Z",
        "-v",
        f"{storage}:/tmp/alloy:Z",
        image,
        "run",
        "--disable-reporting",
        "--storage.path=/tmp/alloy",
        "/etc/alloy/config.alloy",
    ]
    log = scratch / "alloy.log"
    with log.open("w") as stream:
        process = subprocess.Popen(
            command, stdout=stream, stderr=subprocess.STDOUT, text=True
        )
        try:
            deadline = time.monotonic() + 25
            while time.monotonic() < deadline:
                if (
                    len(echoed_entries(log.read_text())) >= len(ROWS)
                    or process.poll() is not None
                ):
                    break
                time.sleep(0.25)
        finally:
            if process.poll() is None:
                process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
    return log.read_text()


def main():
    with tempfile.TemporaryDirectory(prefix="hub-alloy-") as temp:
        scratch = Path(temp)
        scratch.chmod(0o755)
        config = render(scratch)
        journal = make_journals(scratch)
        output = run_alloy(scratch, config, journal)
        errors = [line for line in output.splitlines() if "level=error" in line.lower()]
        failures = mismatches(echoed_entries(output))
        if errors or failures:
            for line in errors + failures:
                print(line)
            raise SystemExit(1)
        print(f"hub Alloy journal check: {len(ROWS)} entries matched exact labels")


if __name__ == "__main__":
    main()
