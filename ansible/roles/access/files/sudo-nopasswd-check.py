#!/usr/bin/python3
"""Report parsed sudo policy entries that disable password authentication.

The optional first argument is an allow-list: a JSON object mapping a user name to the
exact commands that user may run as root without a password (decision 38 as amended by
decision 73). Such a user's rule passes only when it is exactly that list, as root, on
every host, with no other options.
"""

import json
import sys
from typing import Any, Optional

PLAIN_COMMAND_SPEC_KEYS = ("runasusers", "Options", "Commands")
ONLY_ROOT = [{"username": "root"}]
ONLY_PASSWORDLESS = [{"authenticate": False}]
EVERY_HOST = [{"hostname": "ALL"}]


def section(document: dict[str, Any], name: str) -> list[dict[str, Any]]:
    """Return one cvtsudoers section, rejecting malformed input."""
    entries = document.get(name, [])
    if not isinstance(entries, list) or not all(
        isinstance(entry, dict) for entry in entries
    ):
        raise ValueError(f"{name} is not a list of objects")
    return entries


def disables_authentication(options: Any) -> bool:
    """Return whether an options list contains authenticate=false."""
    if options is None:
        return False
    if not isinstance(options, list) or not all(
        isinstance(option, dict) for option in options
    ):
        raise ValueError("Options is not a list of objects")
    return any(option.get("authenticate") is False for option in options)


def is_only_root(binding: Any) -> bool:
    """Return whether a binding names exactly the root user and nothing else."""
    return binding == [{"username": "root"}]


def compact(value: Any) -> str:
    """Render a policy binding on one stable output line."""
    return json.dumps(value, separators=(",", ":"), sort_keys=True)


def read_allow_list(arguments: list[str]) -> dict[str, list[str]]:
    """Parse the optional allow-list argument, rejecting anything but user -> commands."""
    if len(arguments) > 1:
        raise ValueError(
            f"expected at most one allow-list argument, got {len(arguments)}"
        )
    if not arguments:
        return {}
    allow_list = json.loads(arguments[0])
    if not isinstance(allow_list, dict):
        raise ValueError("the allow-list is not a JSON object")
    for user, commands in allow_list.items():
        if not isinstance(commands, list) or not all(
            isinstance(command, str) for command in commands
        ):
            raise ValueError(f"the allow-list for {user} is not a list of strings")
    return allow_list


def allow_listed_user(
    user_list: list[Any], allow_list: dict[str, list[str]]
) -> Optional[str]:
    """Return the user's name when the entry names exactly one allow-listed user."""
    if len(user_list) != 1:
        return None
    name = user_list[0].get("username") if isinstance(user_list[0], dict) else None
    if not isinstance(name, str) or name not in allow_list:
        return None
    if compact(user_list) != compact([{"username": name}]):
        return None
    return name


def command_spec_faults(
    index: int, spec_index: int, command_spec: dict[str, Any], commands: list[str]
) -> list[str]:
    """Report how one Cmnd_Spec departs from a plain root rule, collecting its commands."""
    faults: list[str] = []
    label = f"Cmnd_Specs[{spec_index}]"
    path = f"User_Specs[{index}].{label}"

    extra_keys = sorted(set(command_spec) - set(PLAIN_COMMAND_SPEC_KEYS))
    if extra_keys:
        faults.append(
            f"{label} holds more than runasusers, Options and Commands: {compact(extra_keys)}"
        )
    runas = command_spec.get("runasusers")
    if compact(runas) != compact(ONLY_ROOT):
        faults.append(f"{label} runs as {compact(runas)}, not root alone")
    options = command_spec.get("Options")
    if compact(options) != compact(ONLY_PASSWORDLESS):
        faults.append(
            f"{label} has options {compact(options)}, not authenticate=false alone"
        )

    entries = command_spec.get("Commands")
    if not isinstance(entries, list) or not all(
        isinstance(entry, dict) for entry in entries
    ):
        raise ValueError(f"{path}.Commands is not a list of objects")
    for entry_index, entry in enumerate(entries):
        entry_label = f"{label}.Commands[{entry_index}]"
        if "command" in entry:
            command = entry["command"]
            if not isinstance(command, str):
                raise ValueError(
                    f"{path}.Commands[{entry_index}].command is not a string"
                )
            commands.append(command)
        if set(entry) != {"command"}:
            faults.append(f"{entry_label} is not a plain command: {compact(entry)}")
        elif " " not in entry["command"]:
            faults.append(
                f"{entry_label} is a bare program, which sudo runs with any arguments: "
                f"{json.dumps(entry['command'])}"
            )
    return faults


def allow_list_faults(
    index: int, entry: dict[str, Any], allowed_commands: list[str]
) -> list[str]:
    """Report how an allow-listed user's entry departs from its exact allowed rule."""
    faults: list[str] = []
    host_list = entry.get("Host_List")
    if compact(host_list) != compact(EVERY_HOST):
        faults.append(f"Host_List is {compact(host_list)}, not ALL")

    commands: list[str] = []
    for spec_index, command_spec in enumerate(entry["Cmnd_Specs"]):
        faults.extend(command_spec_faults(index, spec_index, command_spec, commands))

    extra = sorted(set(commands) - set(allowed_commands))
    missing = sorted(set(allowed_commands) - set(commands))
    if extra:
        faults.append(f"has commands not in its allow-list: {compact(extra)}")
    if missing:
        faults.append(f"lacks commands in its allow-list: {compact(missing)}")
    return faults


def findings(
    document: dict[str, Any], allow_list: Optional[dict[str, list[str]]] = None
) -> list[str]:
    """Find policy entries that let anything other than root skip a password."""
    allow_list = allow_list or {}
    result: list[str] = []

    for index, entry in enumerate(section(document, "Defaults")):
        if not disables_authentication(entry.get("Options")):
            continue
        binding = entry.get("Binding")
        if not is_only_root(binding):
            applies_to = "all users" if binding is None else compact(binding)
            result.append(f"Defaults[{index}] sets authenticate=false for {applies_to}")

    for index, entry in enumerate(section(document, "User_Specs")):
        user_list = entry.get("User_List")
        command_specs = entry.get("Cmnd_Specs")
        if not isinstance(user_list, list):
            raise TypeError(f"User_Specs[{index}].User_List is not a list")
        if not isinstance(command_specs, list) or not all(
            isinstance(command_spec, dict) for command_spec in command_specs
        ):
            raise ValueError(f"User_Specs[{index}].Cmnd_Specs is not a list of objects")
        if is_only_root(user_list):
            continue
        if not any(
            disables_authentication(command_spec.get("Options"))
            for command_spec in command_specs
        ):
            continue
        finding = (
            f"User_Specs[{index}] sets authenticate=false for {compact(user_list)}"
        )
        user = allow_listed_user(user_list, allow_list)
        if user is None:
            result.append(finding)
            continue
        faults = allow_list_faults(index, entry, allow_list[user])
        if faults:
            result.append(f"{finding} outside its allow-list: {'; '.join(faults)}")

    return result


def main() -> int:
    """Read cvtsudoers JSON from stdin and return a fail-closed status."""
    try:
        allow_list = read_allow_list(sys.argv[1:])
    except ValueError as error:
        print(f"Could not read the allow-list safely: {error}")
        return 2

    try:
        document = json.load(sys.stdin)
        if not isinstance(document, dict):
            raise TypeError("the top-level JSON value is not an object")
        if not any(name in document for name in ("Defaults", "User_Specs")):
            raise ValueError("the JSON has no Defaults or User_Specs section")
        unsafe_entries = findings(document, allow_list)
    except (json.JSONDecodeError, OSError, TypeError, ValueError) as error:
        print(f"Could not parse cvtsudoers JSON safely: {error}")
        return 2

    for entry in unsafe_entries:
        print(entry)
    return 1 if unsafe_entries else 0


if __name__ == "__main__":
    sys.exit(main())
