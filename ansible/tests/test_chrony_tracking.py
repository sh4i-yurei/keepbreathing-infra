"""Parse EngineServ's chronyc tracking report through the Ansible filter."""

import pytest
from ansible.errors import AnsibleFilterError

from load_source import load_source


chrony_plugin = load_source("ansible/filter_plugins/chrony_tracking.py")
tracking = chrony_plugin.chrony_tracking
R3 = "\n".join(
    (
        "Reference ID    : C0A80401 (192.168.4.1)",
        "Stratum         : 3",
        "System time     : 0.000069744 seconds slow of NTP time",
        "Leap status     : Normal",
    )
)


def test_r3_tracking() -> None:
    assert tracking(R3) == {"leap_status": "Normal", "offset_seconds": -0.000069744}


def test_fast_tracking() -> None:
    assert tracking(
        R3.replace("0.000069744 seconds slow", "0.150000000 seconds fast")
    ) == {
        "leap_status": "Normal",
        "offset_seconds": 0.15,
    }


@pytest.mark.parametrize(
    ("report", "message"),
    [
        ("Leap status : Normal", "chrony_tracking: no System time line"),
        (
            "System time : 0.1 seconds slow of NTP time",
            "chrony_tracking: no Leap status line",
        ),
        ("", "chrony_tracking: no System time line"),
        (
            R3.replace("0.000069744 seconds slow of NTP time", "soon"),
            "chrony_tracking: cannot read the System time line: System time     : soon",
        ),
        (
            R3.replace("seconds slow", "seconds ahead"),
            "chrony_tracking: cannot read the System time line: System time     : 0.000069744 seconds ahead of NTP time",
        ),
        (
            R3.replace("of NTP time", "of NTP time: 1"),
            "chrony_tracking: cannot read the System time line: System time     : 0.000069744 seconds slow of NTP time: 1",
        ),
        (
            R3.replace(": 0.000069744", ": ahead: 0.000069744"),
            "chrony_tracking: cannot read the System time line: System time     : ahead: 0.000069744 seconds slow of NTP time",
        ),
        (None, "chrony_tracking expects the text of chronyc -n tracking"),
    ],
)
def test_invalid_tracking(report: str | None, message: str) -> None:
    with pytest.raises(AnsibleFilterError) as raised:
        tracking(report)
    assert str(raised.value) == message


def test_padded_lines_and_first_occurrences() -> None:
    padded = "\n".join(f"  {line} " for line in R3.splitlines())
    assert tracking(padded) == {"leap_status": "Normal", "offset_seconds": -0.000069744}
    repeated = (
        R3
        + "\nSystem time : 0.15 seconds fast of NTP time\nLeap status : Not synchronised"
    )
    assert tracking(repeated) == {
        "leap_status": "Normal",
        "offset_seconds": -0.000069744,
    }


def test_empty_leap_status() -> None:
    assert tracking(R3.replace("Leap status     : Normal", "Leap status     :")) == {
        "leap_status": "",
        "offset_seconds": -0.000069744,
    }


def test_leap_status_keeps_text_after_first_colon() -> None:
    assert tracking(
        R3.replace("Leap status     : Normal", "Leap status     : Normal: pending")
    ) == {
        "leap_status": "Normal: pending",
        "offset_seconds": -0.000069744,
    }


def test_ansible_finds_the_filter_by_name() -> None:
    filters = chrony_plugin.FilterModule().filters()
    assert sorted(filters) == ["chrony_tracking"]
    assert filters["chrony_tracking"](R3) == {
        "leap_status": "Normal",
        "offset_seconds": -0.000069744,
    }
