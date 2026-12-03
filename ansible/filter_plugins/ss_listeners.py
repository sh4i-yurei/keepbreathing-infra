"""Identify listeners that violate EngineServ's PostgreSQL port boundary."""

import re

from ansible.errors import AnsibleFilterError


_ROW = re.compile(r"^LISTEN\s+\d+\s+\d+\s+(\S+)\s+(\S+)(?:\s+(.*))?$")
_PROCESS = re.compile(r'\("([^"\n]+)",pid=\d+,fd=\d+\)')


def ss_listeners(output: str, port: int, tailnet_addresses: list[str]) -> list[str]:
    """Return disallowed local address and process pairs on the requested port."""
    bad = []
    for raw in output.splitlines():
        row = raw.strip()
        if not row:
            continue
        parsed = _ROW.fullmatch(row)
        if parsed is None:
            raise AnsibleFilterError(f"ss_listeners: cannot read line: {row}")
        address, _peer, users = parsed.groups()
        try:
            local_port = int(address.rsplit(":", 1)[1])
        except (IndexError, ValueError) as error:
            raise AnsibleFilterError(
                f"ss_listeners: cannot read line: {row}"
            ) from error
        if local_port != port:
            continue
        if users is None:
            processes = ["-"]
        elif users.startswith("users:((") and users.endswith("))"):
            processes = _PROCESS.findall(users)
            if not processes:
                raise AnsibleFilterError(f"ss_listeners: cannot read line: {row}")
        else:
            raise AnsibleFilterError(f"ss_listeners: cannot read line: {row}")
        allowed_tailnet = {
            f"{ip}%tailscale0:{port}" if ":" not in ip else f"[{ip}]%tailscale0:{port}"
            for ip in tailnet_addresses
        }
        for process in processes:
            allowed = (
                address == f"127.0.0.1:{port}" and process in {"pasta", "pasta.avx2"}
            ) or (address in allowed_tailnet and process == "tailscaled")
            if not allowed:
                bad.append(f"{address} {process}")
    return bad


class FilterModule:
    """Expose the listener check to Ansible."""

    def filters(self) -> dict[str, object]:
        return {"ss_listeners": ss_listeners}
