"""Read container state samples from Podman exporter metrics."""

import re

from ansible.errors import AnsibleFilterError

_BLANK = r"[ \t]*"
_STRING = r'"(?:[^"\\\n]|\\[\\"n])*"'
_KEY_STRING = r'"(?:[^"\\\n]|\\[\\"n])+"'
_IDENTIFIER = r"[a-zA-Z_][a-zA-Z0-9_]*"
_LABEL = rf"(?:{_IDENTIFIER}|{_KEY_STRING}){_BLANK}={_BLANK}{_STRING}"
_LABELS = rf"{_BLANK}(?:{_LABEL}(?:{_BLANK},{_BLANK}{_LABEL})*{_BLANK},?)?{_BLANK}"
_NUMBER = r"[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?"
_SPECIAL = r"(?i:nan|[+-]?(?:inf|infinity))"
_VALUE = rf"(?:{_NUMBER}|{_SPECIAL})"
_SAMPLE = re.compile(
    rf"podman_container_state(?:{_BLANK}\{{(?P<labels>{_LABELS})\}}{_BLANK}|[ \t]+)"
    rf"(?P<value>{_VALUE})(?:[ \t]+(?P<timestamp>[+-]?[0-9]+))?\Z",
    re.ASCII,
)
_PAIR = re.compile(
    rf"{_BLANK}(?P<key>{_IDENTIFIER}|{_KEY_STRING}){_BLANK}={_BLANK}(?P<value>{_STRING}){_BLANK}(?:,|\Z)",
    re.ASCII,
)
_METRIC = re.compile(r"podman_container_state(?=[{ \t]|\Z)")


def _decode(value):
    """Decode the three escapes allowed in a Prometheus quoted string."""
    return re.sub(
        r'\\([\\"n])',
        lambda match: {"\\": "\\", '"': '"', "n": "\n"}[match.group(1)],
        value[1:-1],
    )


def podman_container_states(text):
    """Return each named container's state from exporter samples."""
    if not isinstance(text, str):
        raise AnsibleFilterError(
            "podman_container_states expects the Podman exporter's metrics text"
        )

    result = {}
    for raw in text.split("\n"):
        line = raw.strip(" \t")
        if not line or line.startswith("#") or not _METRIC.match(line):
            continue
        sample = _SAMPLE.fullmatch(line)
        if sample is None:
            raise AnsibleFilterError(f"podman_container_states: cannot parse {line}")
        timestamp = sample.group("timestamp")
        if timestamp is not None:
            digits = timestamp[1:] if timestamp[0] in "+-" else timestamp
            if len(digits) > 19 or not -(2**63) <= int(timestamp) <= 2**63 - 1:
                raise AnsibleFilterError(
                    f"podman_container_states: cannot parse {line}"
                )

        labels = {}
        body = (sample.group("labels") or "").strip(" \t")
        position = 0
        while position < len(body):
            pair = _PAIR.match(body, position)
            key = pair.group("key")
            if key.startswith('"'):
                key = _decode(key)
            value = _decode(pair.group("value"))
            if key in labels:
                raise AnsibleFilterError(
                    f"podman_container_states: label {key} repeated in {line}"
                )
            labels[key] = value
            position = pair.end()
        if "name" not in labels:
            raise AnsibleFilterError(
                f"podman_container_states: no name label in {line}"
            )
        name = labels["name"]
        if name in result:
            raise AnsibleFilterError(
                f"podman_container_states: two series for container {name}"
            )
        result[name] = float(sample.group("value"))
    return result


class FilterModule:
    def filters(self):
        return {"podman_container_states": podman_container_states}
