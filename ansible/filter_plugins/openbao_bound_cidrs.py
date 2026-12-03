"""Validate and normalize OpenBao AppRole bound address lists."""

from __future__ import annotations

import ipaddress

from ansible.errors import AnsibleFilterError


def openbao_bound_cidr_problems(cidrs: object) -> list[str]:
    """Return noncanonical network entries in input order."""
    if not isinstance(cidrs, list):
        raise AnsibleFilterError("openbao bound addresses must be a list")

    problems = []
    for entry in cidrs:
        if not isinstance(entry, str):
            problems.append(str(entry))
            continue
        try:
            network = ipaddress.ip_network(entry)
        except ValueError:
            problems.append(entry)
            continue
        if str(network) != entry:
            problems.append(entry)
    return problems


def openbao_token_bound_cidrs(cidrs: object) -> list[str]:
    """Render canonical host networks as OpenBao returns token bounds."""
    problems = openbao_bound_cidr_problems(cidrs)
    if problems:
        raise AnsibleFilterError(
            f"openbao bound address {problems[0]} is not a network in canonical form"
        )

    result = []
    for entry in cidrs:
        network = ipaddress.ip_network(entry)
        result.append(
            str(network.network_address) if network.num_addresses == 1 else entry
        )
    return result


class FilterModule:
    """Expose OpenBao bound address filters to Ansible."""

    def filters(self) -> dict[str, object]:
        return {
            "openbao_bound_cidr_problems": openbao_bound_cidr_problems,
            "openbao_token_bound_cidrs": openbao_token_bound_cidrs,
        }
