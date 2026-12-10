"""The hub monitors EngineServ and the clock rule replaces the mixin's skew rule (ESV 3).

promtool tests the rule's behaviour in prometheus-rules-test.yml (cases A1 to A5). These tests
read the role's files and render its templates the way Ansible does, because the hub's live
runs happen only after the merge.
"""

from pathlib import Path
import re

from jinja2 import Environment
import yaml


ANSIBLE = Path(__file__).resolve().parents[1]
ROLE = ANSIBLE / "roles/hub"
SKEW_RULE = "NodeClockSkewDetected"

# The alert names in node-mixin-alerts.yml at e4113c4, in file order, before the skew rule left.
MIXIN_ALERTS_AT_BASE = [
    "NodeFilesystemSpaceFillingUp",
    "NodeFilesystemSpaceFillingUp",
    "NodeFilesystemAlmostOutOfSpace",
    "NodeFilesystemAlmostOutOfSpace",
    "NodeFilesystemFilesFillingUp",
    "NodeFilesystemFilesFillingUp",
    "NodeFilesystemAlmostOutOfFiles",
    "NodeFilesystemAlmostOutOfFiles",
    "NodeNetworkReceiveErrs",
    "NodeNetworkTransmitErrs",
    "NodeHighNumberConntrackEntriesUsed",
    "NodeTextFileCollectorScrapeError",
    SKEW_RULE,
    "NodeClockNotSynchronising",
    "NodeRAIDDegraded",
    "NodeRAIDDiskFailure",
    "NodeFileDescriptorLimit",
    "NodeFileDescriptorLimit",
    "NodeCPUHighUsage",
    "NodeSystemSaturation",
    "NodeMemoryMajorPagesFaults",
    "NodeMemoryHighUtilization",
    "NodeDiskIOSaturation",
    "NodeSystemdServiceFailed",
    "NodeSystemdServiceCrashlooping",
    "NodeBondingDegraded",
]


def read(path: Path):
    return yaml.safe_load(path.read_text())


def defaults() -> dict:
    return read(ROLE / "defaults/main.yml")


def host_vars() -> dict:
    return {
        path.stem: read(path) for path in sorted((ANSIBLE / "host_vars").glob("*.yml"))
    }


def alert_names(path: Path) -> list[str]:
    return [
        rule["alert"]
        for group in read(path)["groups"]
        for rule in group["rules"]
        if "alert" in rule
    ]


def render(template: str, **variables) -> str:
    return Environment().from_string((ROLE / "templates" / template).read_text()).render(
        **variables
    )


def scrape_jobs() -> dict:
    settings = defaults()
    hosts = host_vars()
    rendered = render(
        "prometheus.yml.j2",
        **settings
        | {
            "groups": {"droplets": []},
            "hostvars": hosts,
            "hub_podman_exporter_droplet_hosts": [],
        },
    )
    return {job["job_name"]: job for job in read_text(rendered)["scrape_configs"]}


def read_text(text: str):
    return yaml.safe_load(text)


def test_k1_the_mixin_drops_only_the_clock_skew_rule():
    names = alert_names(ROLE / "files/node-mixin-alerts.yml")

    assert SKEW_RULE not in names
    assert "NodeClockNotSynchronising" in names
    assert names == [name for name in MIXIN_ALERTS_AT_BASE if name != SKEW_RULE]


def test_the_setup_comment_records_why_the_skew_rule_was_removed():
    comment = (ROLE / "tasks/prometheus-setup.yml").read_text().split(
        "- name: prometheus-setup | Write the mixins' alert rules"
    )[0]

    assert SKEW_RULE in comment
    assert "node_timex_offset_seconds" in comment
    assert "chrony" in comment


def test_the_clock_drift_rule_is_a_warning_in_its_own_group():
    groups = {group["name"]: group for group in read(ROLE / "files/prometheus-rules.yml")["groups"]}
    rules = groups["clock"]["rules"]

    assert [rule["alert"] for rule in rules] == ["HostClockDrift"]
    rule = rules[0]
    assert rule["expr"].strip() == (
        'abs(node_time_seconds{job="node"} - timestamp(node_time_seconds{job="node"})) > 0.1'
    )
    assert rule["for"] == "10m"
    assert rule["labels"] == {"severity": "warning"}
    assert rule["annotations"]["summary"] == (
        "The clock on {{ $labels.instance }} has drifted."
    )
    assert "chronyc tracking" in rule["annotations"]["description"]
    assert "decision 18" in (ROLE / "files/prometheus-rules.yml").read_text()


def test_the_rule_test_file_has_the_five_clock_cases():
    cases = read(ROLE / "files/prometheus-rules-test.yml")["tests"]
    clock = [
        test
        for test in cases
        if any(
            "HostClockDrift" == check["alertname"]
            for check in test.get("alert_rule_test", [])
        )
    ]
    series = [
        entry["values"] for test in clock for entry in test["input_series"]
    ]

    assert series == [
        "0.2+60x20",
        "-0.2+60x20",
        "0.09+60x20",
        "0.2+60x5 360.01+60x14",
        "0.11+60x20",
    ]


def test_r1_prometheus_scrapes_engineserv_over_the_tailnet():
    jobs = scrape_jobs()

    node = jobs["node-engineserv"]
    assert node["basic_auth"]["password_file"] == "/etc/prometheus/node-engineserv-password"
    assert node["static_configs"] == [
        {"targets": ["100.107.182.46:9100"], "labels": {"instance": "engineserv"}}
    ]
    assert node["relabel_configs"] == [{"target_label": "job", "replacement": "node"}]
    assert "scheme" not in node

    podman = jobs["podman-engineserv"]
    assert podman["basic_auth"]["password_file"] == "/etc/prometheus/podman-engineserv-password"
    assert podman["static_configs"] == [
        {"targets": ["100.107.182.46:9882"], "labels": {"instance": "engineserv"}}
    ]
    assert podman["relabel_configs"] == [{"target_label": "job", "replacement": "podman"}]


def test_r2_container_missing_covers_engineserv_containers():
    settings = defaults()
    container_names = sorted(
        re.sub(r"\.container\.j2$", "", path.name)
        for path in (ROLE / "templates").glob("*.container.j2")
    )
    hosts = settings["hub_podman_exporter_droplet_hosts"] + settings["hub_podman_exporter_tailnet_hosts"]
    rendered = render(
        "container-missing-rules.yml.j2",
        hub_container_names=container_names,
        hub_podman_exporter_hosts=hosts,
        hostvars=host_vars(),
    )
    expression = read_text(rendered)["groups"][0]["rules"][0]["expr"]

    for container in ("podman-exporter", "engineserv-postgres"):
        assert (
            f'absent(podman_container_state{{job="podman",instance="engineserv",name="{container}"}})'
            in expression
        )
    assert not re.search(r"\bor\s*\)", expression)
    assert not re.search(r"\bor\s+or\b", expression)


def test_r3_the_hub_pulls_engineserv_journal_and_keeps_the_other_sources():
    environment = Environment()
    hosts = host_vars()
    sources = {
        source["name"]: environment.from_string(source["address"]).render(hostvars=hosts)
        for source in defaults()["hub_journal_sources"]
    }

    assert sources == {
        "web": "10.128.0.3:19531",
        "mail": "10.128.0.4:19531",
        "control": "100.91.226.31:19531",
        "vaultserv": "100.65.221.62:19531",
        "almaserv": "100.116.219.6:19531",
        "engineserv": "100.107.182.46:19531",
    }


def test_the_node_and_podman_lists_name_engineserv_beside_the_others():
    settings = defaults()

    assert settings["hub_node_exporter_tailnet_hosts"] == [
        {"name": "vaultserv", "address": "100.65.221.62:9100"},
        {"name": "almaserv", "address": "100.116.219.6:9100"},
        {"name": "engineserv", "address": "100.107.182.46:9100"},
    ]
    assert settings["hub_podman_exporter_tailnet_hosts"] == ["vaultserv", "engineserv"]


def test_v1_the_hub_verify_waits_for_the_clock_rule():
    tasks = (ROLE / "tasks/prometheus-verify.yml").read_text()

    assert "'BackupStageStale', 'HostClockDrift']" in re.sub(r"\s+", " ", tasks)


def test_the_architecture_note_says_the_hub_monitors_engineserv():
    text = " ".join((ANSIBLE.parent / "ARCHITECTURE.md").read_text().split())

    assert "does not yet pull its journal" not in text
    assert "do not list it" not in text
