#!/usr/bin/env python3
"""Show that the Alloy journal check rejects the specified wrong builds."""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


TEMPLATE = (
    Path(__file__).resolve().parents[2] / "roles/hub/templates/alloy-config.alloy.j2"
)
CHECK = Path(__file__).with_name("check.py")
RULE = re.compile(r'  rule \{\n    source_labels = \["unit"\]\n.*?\n  \}\n', re.S)
COPY = re.compile(
    r'  rule \{\n    source_labels = \["__journal__systemd_unit"\]\n.*?\n  \}\n', re.S
)
OTHER = re.compile(
    r'  rule \{\n    source_labels = \["__journal_(?:syslog_identifier|priority_keyword|_transport)"\]\n.*?\n  \}\n',
    re.S,
)
REGEX = r"session-c?[0-9]+\\.scope"


def single(pattern, text):
    match = pattern.search(text)
    if not match or pattern.search(text, match.end()):
        raise AssertionError(f"expected one template block matching {pattern.pattern}")
    return match.group()


def change_regex(text, replacement):
    if text.count(REGEX) != 1:
        raise AssertionError("expected exactly one session rewrite regex")
    return text.replace(REGEX, replacement)


def main():
    original = TEMPLATE.read_text()
    rewrite = single(RULE, original)
    copy = single(COPY, original)
    other_rules = OTHER.findall(original)
    if len(other_rules) != 3:
        raise AssertionError("expected identifier, level and transport rules")

    mutations = [
        (
            "no-rewrite",
            original.replace(rewrite, ""),
            ("FAIL case1-hub", "FAIL case2-hub"),
        ),
        (
            "tailscale-only",
            change_regex(original, r"session-c[0-9]+\\.scope"),
            ("FAIL case2-hub",),
        ),
        (
            "sshd-only",
            change_regex(original, r"session-[0-9]+\\.scope"),
            ("FAIL case1-hub",),
        ),
        ("trailing-wildcard", change_regex(original, REGEX + ".*"), ("FAIL case4",)),
        ("all-units", change_regex(original, ".*"), ("FAIL case3", "FAIL case5")),
        (
            "before-copy",
            original.replace(rewrite, "").replace(copy, rewrite + copy),
            ("FAIL case1-hub", "FAIL case2-hub"),
        ),
        ("other-rules-removed", OTHER.sub("", original), ("FAIL case6",)),
        ("leading-wildcard", change_regex(original, ".*" + REGEX), ("FAIL case8",)),
    ]
    for label in ("syslog_identifier", "priority_keyword", "_transport"):
        pattern = re.compile(
            r'  rule \{\n    source_labels = \["__journal_'
            + label
            + r'"\]\n.*?\n  \}\n',
            re.S,
        )
        mutations.append(
            (f"without-{label}", pattern.sub("", original), ("FAIL case6",))
        )

    base = original.replace(rewrite, "").replace(
        'loki.relabel "journal"', 'loki.relabel "journal_base"', 1
    )
    block = base.split('loki.write "local"', 1)[0]
    first, separator, pulled = original.partition(
        "{% for source in hub_journal_sources %}"
    )
    if not separator or pulled.count("relabel_rules = loki.relabel.journal.rules") != 1:
        raise AssertionError("expected one pulled-source relabel reference")
    hub_only = (
        first
        + separator
        + pulled.replace(
            "relabel_rules = loki.relabel.journal.rules",
            "relabel_rules = loki.relabel.journal_base.rules",
        )
        + "\n"
        + block
    )
    mutations.append(("hub-only", hub_only, ("FAIL case1-web", "FAIL case2-web")))

    with tempfile.TemporaryDirectory(prefix="hub-alloy-mutants-") as temp:
        for name, content, expected in mutations:
            if content == original:
                raise AssertionError(f"{name} did not change the template")
            template = Path(temp) / f"{name}.j2"
            template.write_text(content)
            result = subprocess.run(
                [sys.executable, str(CHECK)],
                env={**os.environ, "HUB_ALLOY_TEMPLATE": str(template)},
                capture_output=True,
                text=True,
            )
            output = result.stdout + result.stderr
            if result.returncode == 0 or any(case not in output for case in expected):
                raise AssertionError(f"{name} did not reject {expected}:\n{output}")
            print(f"{name}: rejected ({', '.join(expected)})")
    print("hub Alloy self-test: all wrong builds rejected")


if __name__ == "__main__":
    main()
