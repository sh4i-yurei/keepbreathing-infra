"""Check that EngineServ allows no listener on port 5432."""

import inspect
import re

import pytest
from ansible.errors import AnsibleFilterError

from load_source import load_source


ss_listeners_plugin = load_source("ansible/filter_plugins/ss_listeners.py")


def listeners(lines: str, port: int = 5432) -> list[str]:
    check = ss_listeners_plugin.FilterModule().filters()["ss_listeners"]
    arguments: list = [lines, port]
    # The filter once also took the tailnet addresses; passing them then lets a
    # test fail on the old filter's answer and not on the number of arguments.
    if len(inspect.signature(check).parameters) == 3:
        arguments.append(["100.107.182.46", "fd7a:115c:a1e0::1331:b62f"])
    return check(*arguments)


def line(address: str, process: str | None = None) -> str:
    users = f' users:(("{process}",pid=888,fd=32))' if process else ""
    return f"LISTEN 0 4096 {address} 0.0.0.0:*{users}"


def test_every_listener_on_the_port_is_returned() -> None:
    sample = (
        'LISTEN 0 4096 100.107.182.46%tailscale0:5432 0.0.0.0:* users:(("tailscaled",pid=924,fd=24))\n'
        'LISTEN 0 128 127.0.0.1:5432 0.0.0.0:* users:(("pasta.avx2",pid=1862,fd=153))\n'
        'LISTEN 0 4096 [fd7a:115c:a1e0::1331:b62f]%tailscale0:5432 [::]:* users:(("tailscaled",pid=924,fd=30))\n'
    )
    assert listeners(sample) == [
        "100.107.182.46%tailscale0:5432 tailscaled",
        "127.0.0.1:5432 pasta.avx2",
        "[fd7a:115c:a1e0::1331:b62f]%tailscale0:5432 tailscaled",
    ]


def test_other_ports_are_ignored() -> None:
    sample = "\n".join(
        [
            line("100.107.182.46%tailscale0:55434", "tailscaled"),
            line("127.0.0.1:55433", "pasta.avx2"),
            line("[fd7a:115c:a1e0::1331:b62f]%tailscale0:55434", "tailscaled"),
        ]
    )
    assert listeners(sample) == []


@pytest.mark.parametrize(
    ("address", "process"),
    [
        ("0.0.0.0:5432", "postgres"),
        ("[::]:5432", "postgres"),
        ("192.168.88.35:5432", "pasta"),
        ("127.0.0.1:5432", "pasta"),
    ],
)
def test_listener_is_returned_whatever_holds_it(address: str, process: str) -> None:
    assert listeners(line(address, process)) == [f"{address} {process}"]


def test_missing_process_and_shared_socket() -> None:
    assert listeners(line("127.0.0.1:5432")) == ["127.0.0.1:5432 -"]
    shared = line("127.0.0.1:5432", "pasta.avx2").replace(
        "fd=32))", 'fd=32),("python3",pid=6000,fd=3))'
    )
    assert listeners(shared) == ["127.0.0.1:5432 pasta.avx2", "127.0.0.1:5432 python3"]


def test_blank_line_and_other_port_do_not_end_the_check() -> None:
    sample = "\n".join(
        [
            "",
            line("127.0.0.1:55433", "pasta.avx2"),
            "   " + line("0.0.0.0:5432", "postgres"),
        ]
    )
    assert listeners(sample) == ["0.0.0.0:5432 postgres"]


@pytest.mark.parametrize(
    "row",
    [
        "garbage",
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
