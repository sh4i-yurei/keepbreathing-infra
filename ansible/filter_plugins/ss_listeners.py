"""List the listeners on EngineServ's PostgreSQL port, where none may be."""

import re

from ansible.errors import AnsibleFilterError


_ROW = re.compile(r"^LISTEN\s+\d+\s+\d+\s+(\S+)\s+(\S+)(?:\s+(.*))?$")
_PROCESS = re.compile(r'\("([^"\n]+)",pid=\d+,fd=\d+\)')


def ss_listeners(output: str, port: int) -> list[str]:
    """Return the local address and process pairs listening on the requested port."""
    found = []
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
        found.extend(f"{address} {process}" for process in processes)
    return found


class FilterModule:
    """Expose the listener check to Ansible."""

    def filters(self) -> dict[str, object]:
        return {"ss_listeners": ss_listeners}
