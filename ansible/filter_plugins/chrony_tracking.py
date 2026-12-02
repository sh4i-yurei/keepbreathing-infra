"""Parse chronyc tracking output for EngineServ's clock check."""

import re

from ansible.errors import AnsibleFilterError


_SYSTEM_TIME = re.compile(r"^System time *:")
_LEAP_STATUS = re.compile(r"^Leap status *:")
_OFFSET = re.compile(r"^([0-9]+(?:\.[0-9]+)?) seconds (slow|fast) of NTP time\Z")


def chrony_tracking(report: str) -> dict[str, str | float]:
    """Return the first system offset and leap status in a tracking report."""
    if not isinstance(report, str):
        raise AnsibleFilterError(
            "chrony_tracking expects the text of chronyc -n tracking"
        )

    lines = [line.strip() for line in report.splitlines()]
    system_line = next((line for line in lines if _SYSTEM_TIME.match(line)), None)
    if system_line is None:
        raise AnsibleFilterError("chrony_tracking: no System time line")

    offset = _OFFSET.fullmatch(system_line.split(":", 1)[1].strip())
    if offset is None:
        raise AnsibleFilterError(
            f"chrony_tracking: cannot read the System time line: {system_line}"
        )

    leap_line = next((line for line in lines if _LEAP_STATUS.match(line)), None)
    if leap_line is None:
        raise AnsibleFilterError("chrony_tracking: no Leap status line")

    seconds = float(offset.group(1))
    if offset.group(2) == "slow":
        seconds = -seconds
    return {
        "leap_status": leap_line.split(":", 1)[1].strip(),
        "offset_seconds": seconds,
    }


class FilterModule:
    def filters(self):
        return {"chrony_tracking": chrony_tracking}
