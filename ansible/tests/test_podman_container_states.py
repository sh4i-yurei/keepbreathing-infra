"""Check Podman exporter state parsing through the Ansible filter."""

import math

import pytest
from ansible.errors import AnsibleFilterError
from load_source import load_source

plugin = load_source("ansible/filter_plugins/podman_container_states.py")


def states(text):
    return plugin.FilterModule().filters()["podman_container_states"](text)


R27 = (
    "# HELP podman_container_state Container current state (-1=unknown,0=created,1=initialized,2=running,3=stopped,4=paused,5=exited,6=removing,7=stopping).\n"
    "# TYPE podman_container_state gauge\n"
    'podman_container_state{id="1df5d9dd1ede",image="quay.io/navidys/prometheus-podman-exporter@sha256:ddaa9003e86f435f2d958ab68041959e4d2bb290a350a2649a123c449db032db",image_id="5b0f402d3e54",name="podman-exporter",pod_id="",pod_name="",ports="100.107.182.46:9882->9882/tcp"} 2\n'
    'podman_container_state{id="677a9bfe8387",image="docker.io/pgvector/pgvector@sha256:4bdc16048580b56345bca441bffe8d9b45dd2f5d76963808c853df1661df6e00",image_id="6bc26b783199",name="engineserv-postgres",pod_id="931d083a49d1",pod_name="engineserv",ports="127.0.0.1:5432->5432/tcp"} 2\n'
    'podman_container_state{id="9b9cf264250d",image="",image_id="",name="engineserv-infra",pod_id="931d083a49d1",pod_name="engineserv",ports="127.0.0.1:5432->5432/tcp"} 2\n'
)

HUB = (
    "\n".join(
        f'podman_container_state{{id="{id_}",name="{name}",pod_name="hubpod"}} 2'
        for id_, name in (
            ("a1", "alertmanager"),
            ("g1", "gatus"),
            ("n1", "ntfy"),
            ("p1", "podman-exporter"),
        )
    )
    + "\n"
)


def test_real_exporter_text():
    assert states(R27) == {
        "podman-exporter": 2.0,
        "engineserv-postgres": 2.0,
        "engineserv-infra": 2.0,
    }


def test_name_is_not_pod_name():
    assert states(
        'podman_container_state{pod_name="engineserv",name="engineserv-postgres"} 2'
    ) == {"engineserv-postgres": 2.0}


def test_escaped_values_and_timestamp():
    assert states(
        r'podman_container_state{image="a\",name=\"x,y",name="real\\one\nz",} 5 1733236200000'
    ) == {"real\\one\nz": 5.0}


def test_escaped_quote_in_name():
    assert states(r'podman_container_state{name="a\"b"} 2') == {'a"b': 2.0}


def test_only_blanks_and_tabs_trimmed():
    assert states('\rpodman_container_state{name="a"} 2') == {}
    line = 'podman_container_state{name="a"} 2X'
    with pytest.raises(AnsibleFilterError) as error:
        states(line)
    assert str(error.value) == f"podman_container_states: cannot parse {line}"


@pytest.mark.parametrize(
    "line, expected",
    [
        ('podman_container_state{ name = "a" ,\tid="1" }\t3', {"a": 3.0}),
        ('podman_container_state{"name"="b"} 2', {"b": 2.0}),
        ('podman_container_state {name="c"} 2', {"c": 2.0}),
        ('podman_container_state{name="d"}2', {"d": 2.0}),
        ('podman_container_state{name="e"} .5 -9223372036854775808', {"e": 0.5}),
        ('podman_container_state{name="f"} 1. +9223372036854775807', {"f": 1.0}),
        ('podman_container_state{"na\\me"="g"} 1e3', None),
    ],
)
def test_accepted_forms(line, expected):
    if expected is None:
        with pytest.raises(AnsibleFilterError, match="cannot parse"):
            states(line)
    else:
        assert states(line) == expected


def test_special_values():
    result = states(
        "\n".join(
            f'podman_container_state{{name="{name}"}} {value}'
            for name, value in (
                ("a", "NaN"),
                ("b", "+Inf"),
                ("c", "-Inf"),
                ("d", "inf"),
            )
        )
    )
    assert math.isnan(result["a"])
    assert result["b"] == result["d"] == math.inf
    assert result["c"] == -math.inf


def test_other_lines_are_ignored():
    assert (
        states(
            '# HELP podman_container_state x\n\n podman_container_info{name="a"} 1\npodman_container_state_seconds{name="a"} 4\n'
        )
        == {}
    )


@pytest.mark.parametrize("value", [None, []])
def test_input_type(value):
    with pytest.raises(
        AnsibleFilterError,
        match="^podman_container_states expects the Podman exporter's metrics text$",
    ):
        states(value)


@pytest.mark.parametrize(
    "line",
    [
        'podman_container_state{name="a"}',
        'podman_container_state{name="a} 2',
        r'podman_container_state{name="a\q"} 2',
        'podman_container_state{name="a"} two',
        'podman_container_state{name="a"} 2 17 extra',
        'podman_container_state{name="a" id="1"} 2',
        "podman_container_state{,} 2",
        'podman_container_state{name="a"} 1_0',
        'podman_container_state{name="a"} 0x1p1',
        'podman_container_state{name="a"} 2 9223372036854775808',
        'podman_container_state{name="a"} 2 -9223372036854775809',
        'podman_container_state{name="a"} 2 ' + "0" * 20,
        'podman_container_state{name="a"} 2 +' + "0" * 20,
        'podman_container_state{name="a"} 2 -' + "0" * 20,
        'podman_container_state{name="a"} 2 ' + "1" * 5000,
        'podman_container_state{name="a"} 2 -' + "1" * 5000,
        'podman_container_state{""="x",name="a"} 2',
        "podman_container_state",
        *(
            f'podman_container_state{{name="a"}} {value}'
            for value in ("+NaN", "-NaN", "+nan", "-nan")
        ),
    ],
)
def test_invalid_syntax(line):
    with pytest.raises(AnsibleFilterError) as error:
        states(line)
    assert str(error.value) == f"podman_container_states: cannot parse {line}"


@pytest.mark.parametrize(
    "line",
    [
        'podman_container_state{id="1"} 2',
        "podman_container_state{} 2",
        "podman_container_state{ } 2",
        "podman_container_state 2",
        'podman_container_state{Xname="a"} 2',
    ],
)
def test_no_name(line):
    with pytest.raises(AnsibleFilterError) as error:
        states(line)
    assert str(error.value) == f"podman_container_states: no name label in {line}"


@pytest.mark.parametrize(
    "line",
    [
        'podman_container_state{name="a",name="b"} 2',
        'podman_container_state{name="a","name"="b"} 2',
    ],
)
def test_repeated_label(line):
    with pytest.raises(AnsibleFilterError) as error:
        states(line)
    assert str(error.value) == f"podman_container_states: label name repeated in {line}"


def test_duplicate_series():
    with pytest.raises(AnsibleFilterError) as error:
        states('podman_container_state{name="a"} 2\npodman_container_state{name="a"} 3')
    assert str(error.value) == "podman_container_states: two series for container a"
