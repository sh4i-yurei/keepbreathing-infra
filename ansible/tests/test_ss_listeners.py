"""Check which port 5432 listeners EngineServ may keep."""

import re

import pytest
from ansible.errors import AnsibleFilterError

from load_source import load_source


ss_listeners_plugin = load_source("ansible/filter_plugins/ss_listeners.py")
TAILNET = ["100.107.182.46", "fd7a:115c:a1e0::1331:b62f"]


def listeners(lines: str, port: int = 5432) -> list[str]:
    return ss_listeners_plugin.FilterModule().filters()["ss_listeners"](
        lines, port, TAILNET
    )


def line(address: str, process: str | None = None) -> str:
    users = f' users:(("{process}",pid=888,fd=32))' if process else ""
    return f"LISTEN 0 4096 {address} 0.0.0.0:*{users}"


def test_allowed_and_other_ports() -> None:
    sample = (
        "\n".join(
            [
                line("100.107.182.46%tailscale0:55434", "tailscaled"),
                line("127.0.0.1:55433", "pasta.avx2"),
                line("[fd7a:115c:a1e0::1331:b62f]%tailscale0:55434", "tailscaled"),
            ]
        )
        + "\n"
    )
    assert listeners(sample, 55434) == []
    assert listeners(sample, 55433) == []
    for padded in (False, True):
        sample_5432 = sample.replace("55434", "5432").replace("55433", "5432")
        if padded:
            sample_5432 = "\n\n".join("   " + item for item in sample_5432.splitlines())
        assert listeners(sample_5432) == []


@pytest.mark.parametrize(
    ("address", "process"),
    [
        ("0.0.0.0:5432", "postgres"),
        ("[::]:5432", "postgres"),
        ("192.168.88.35:5432", "pasta"),
        ("100.107.182.46%tailscale0:5432", "python3"),
        ("127.0.0.1:5432", "postgres"),
        ("[fd7a:115c:a1e0::1331:b62f]%tailscale0:5432", "python3"),
    ],
)
def test_reject_unexpected_listener(address: str, process: str) -> None:
    assert listeners(line(address, process)) == [f"{address} {process}"]


def test_reject_missing_process_and_shared_socket() -> None:
    assert listeners(line("127.0.0.1:5432")) == ["127.0.0.1:5432 -"]
    shared = line("127.0.0.1:5432", "pasta.avx2").replace(
        "fd=32))", 'fd=32),("python3",pid=6000,fd=3))'
    )
    assert listeners(shared) == ["127.0.0.1:5432 python3"]


def test_reject_malformed_line() -> None:
    with pytest.raises(
        AnsibleFilterError, match="ss_listeners: cannot read line: garbage"
    ):
        listeners("garbage")


def test_allow_plain_pasta_on_loopback() -> None:
    assert listeners(line("127.0.0.1:5432", "pasta")) == []


def test_blank_line_and_other_port_do_not_end_the_check() -> None:
    sample = "\n".join(
        [
            line("127.0.0.1:5432", "pasta.avx2"),
            "",
            line("127.0.0.1:55433", "pasta.avx2"),
            line("0.0.0.0:5432", "postgres"),
        ]
    )
    assert listeners(sample) == ["0.0.0.0:5432 postgres"]


@pytest.mark.parametrize(
    "row",
    [
        "LISTEN 0 4096 0.0.0.0:postgresql 0.0.0.0:*",
        "LISTEN 0 4096 0.0.0.0:5432 0.0.0.0:* garbage",
        "LISTEN 0 4096 0.0.0.0:5432 0.0.0.0:* users:((garbage))",
        'LISTEN 0 4096 127.0.0.1:5432 0.0.0.0:* users:(("pasta",pid=888,fd=32)',
    ],
)
def test_reject_unreadable_listener(row: str) -> None:
    with pytest.raises(
        AnsibleFilterError, match=re.escape(f"ss_listeners: cannot read line: {row}")
    ):
        listeners(row)
