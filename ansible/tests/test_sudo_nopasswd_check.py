"""The sudo policy checker reports unsafe bindings and fails closed on bad JSON."""

from __future__ import annotations

import io
import json
import subprocess
import sys
from pathlib import Path

import pytest
from load_source import load_source

checker = load_source("ansible/roles/access/files/sudo-nopasswd-check.py")


@pytest.mark.parametrize(
    ("document", "status", "output"),
    [
        ({"Defaults": []}, 0, ""),
        (
            {
                "Defaults": [
                    {
                        "Options": [{"authenticate": False}],
                        "Binding": [{"username": "root"}],
                    }
                ]
            },
            0,
            "",
        ),
        ({"Defaults": [{"Options": [{"authenticate": True}]}]}, 0, ""),
        ({"Defaults": [{"Options": None}]}, 0, ""),
        ({"Defaults": [{"Options": [{}]}]}, 0, ""),
        (
            {
                "Defaults": [
                    {"Options": [{"authenticate": True}]},
                    {"Options": [{"authenticate": False}]},
                ]
            },
            1,
            "Defaults[1] sets authenticate=false for all users\n",
        ),
        (
            {"Defaults": [{"Options": [{"authenticate": False}]}]},
            1,
            "Defaults[0] sets authenticate=false for all users\n",
        ),
        (
            {
                "Defaults": [
                    {
                        "Options": [{"authenticate": False}],
                        "Binding": [{"username": "alice"}],
                    }
                ]
            },
            1,
            'Defaults[0] sets authenticate=false for [{"username":"alice"}]\n',
        ),
        (
            {"User_Specs": [{"User_List": [{"username": "root"}], "Cmnd_Specs": []}]},
            0,
            "",
        ),
        (
            {
                "User_Specs": [
                    {
                        "User_List": [{"username": "root"}],
                        "Cmnd_Specs": [{"Options": [{"authenticate": False}]}],
                    }
                ]
            },
            0,
            "",
        ),
        (
            {
                "User_Specs": [
                    {
                        "User_List": [{"username": "alice"}],
                        "Cmnd_Specs": [{"Options": [{"authenticate": False}]}],
                    }
                ]
            },
            1,
            'User_Specs[0] sets authenticate=false for [{"username":"alice"}]\n',
        ),
        (
            {
                "User_Specs": [
                    {
                        "User_List": [{"username": "alice"}],
                        "Cmnd_Specs": [{"Options": [{"authenticate": True}]}],
                    }
                ]
            },
            0,
            "",
        ),
        (
            {"Defaults": "bad"},
            2,
            "Could not parse cvtsudoers JSON safely: Defaults is not a list of objects\n",
        ),
        (
            {"Defaults": ["bad"]},
            2,
            "Could not parse cvtsudoers JSON safely: Defaults is not a list of objects\n",
        ),
        (
            {"Defaults": [{"Options": "bad"}]},
            2,
            "Could not parse cvtsudoers JSON safely: Options is not a list of objects\n",
        ),
        (
            {"Defaults": [{"Options": ["bad"]}]},
            2,
            "Could not parse cvtsudoers JSON safely: Options is not a list of objects\n",
        ),
        (
            {"User_Specs": [{"User_List": None, "Cmnd_Specs": []}]},
            2,
            "Could not parse cvtsudoers JSON safely: User_Specs[0].User_List is not a list\n",
        ),
        (
            {"User_Specs": [{"User_List": [], "Cmnd_Specs": None}]},
            2,
            "Could not parse cvtsudoers JSON safely: User_Specs[0].Cmnd_Specs is not a list of objects\n",
        ),
        (
            {"User_Specs": [{"User_List": [], "Cmnd_Specs": [None]}]},
            2,
            "Could not parse cvtsudoers JSON safely: User_Specs[0].Cmnd_Specs is not a list of objects\n",
        ),
        (
            {"User_Specs": [{"User_List": [], "Cmnd_Specs": [{"Options": "bad"}]}]},
            2,
            "Could not parse cvtsudoers JSON safely: Options is not a list of objects\n",
        ),
        (
            {},
            2,
            "Could not parse cvtsudoers JSON safely: the JSON has no Defaults or User_Specs section\n",
        ),
        (
            [],
            2,
            "Could not parse cvtsudoers JSON safely: the top-level JSON value is not an object\n",
        ),
    ],
)
def test_policy_status_and_output(
    monkeypatch, capsys, document, status, output
) -> None:
    monkeypatch.setattr(checker.sys, "stdin", io.StringIO(json.dumps(document)))
    assert checker.main() == status
    assert capsys.readouterr().out == output


def test_invalid_json_fails_closed(monkeypatch, capsys) -> None:
    monkeypatch.setattr(checker.sys, "stdin", io.StringIO("{"))
    assert checker.main() == 2
    assert capsys.readouterr().out == (
        "Could not parse cvtsudoers JSON safely: Expecting property name enclosed in double quotes: line 1 column 2 (char 1)\n"
    )


def test_command_entrypoint_reports_unsafe_policy() -> None:
    path = (
        Path(__file__).resolve().parents[1]
        / "roles/access/files/sudo-nopasswd-check.py"
    )
    result = subprocess.run(
        [sys.executable, str(path)],
        input='{"Defaults":[{"Options":[{"authenticate":false}]}]}',
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 1
    assert result.stdout == "Defaults[0] sets authenticate=false for all users\n"
    assert result.stderr == ""


def test_binding_output_sorts_keys_and_has_no_extra_whitespace(
    monkeypatch, capsys
) -> None:
    document = {
        "Defaults": [
            {
                "Options": [{"authenticate": False}],
                "Binding": [{"username": "alice", "role": "ops"}],
            }
        ]
    }
    monkeypatch.setattr(checker.sys, "stdin", io.StringIO(json.dumps(document)))
    assert checker.main() == 1
    assert capsys.readouterr().out == (
        'Defaults[0] sets authenticate=false for [{"role":"ops","username":"alice"}]\n'
    )


def test_later_unsafe_entries_are_all_reported(monkeypatch, capsys) -> None:
    document = {
        "Defaults": [
            {"Options": [{"authenticate": False}], "Binding": [{"username": "root"}]},
            {"Options": [{"authenticate": False}], "Binding": [{"username": "alice"}]},
        ],
        "User_Specs": [
            {"User_List": [{"username": "root"}], "Cmnd_Specs": []},
            {
                "User_List": [{"username": "alice"}],
                "Cmnd_Specs": [{"Options": [{"authenticate": False}]}],
            },
        ],
    }
    monkeypatch.setattr(checker.sys, "stdin", io.StringIO(json.dumps(document)))
    assert checker.main() == 1
    assert capsys.readouterr().out == (
        'Defaults[1] sets authenticate=false for [{"username":"alice"}]\n'
        'User_Specs[1] sets authenticate=false for [{"username":"alice"}]\n'
    )


# The allow-list (decision 38 as amended by Ansible configuration management decision 73):
# one user's NOPASSWD rule is allowed only when it is exactly that user's command list,
# as root, on every host, with no other options.

COMMANDS = [
    "/usr/bin/firewall-cmd --list-all",
    "/usr/bin/firewall-cmd --get-active-zones",
    "/usr/bin/fail2ban-client status",
    "/usr/bin/fail2ban-client status sshd",
    "/usr/sbin/sshd -T",
]
ALLOW_LIST = json.dumps({"diagnosis": COMMANDS})
OUTSIDE = (
    'User_Specs[0] sets authenticate=false for [{"username":"diagnosis"}] '
    "outside its allow-list: "
)


@pytest.fixture(autouse=True)
def no_arguments(monkeypatch):
    """Run every test as the bare script, whatever arguments pytest itself was given."""
    monkeypatch.setattr(checker.sys, "argv", ["sudo-nopasswd-check.py"])


def diagnosis_rule(
    commands=None,
    user_list=None,
    host_list=None,
    runas=None,
    options=None,
    extra=None,
    command_entries=None,
):
    """The cvtsudoers JSON of diagnosis's rule, as F3 shows it, with one part changed."""
    command_spec = {
        "runasusers": [{"username": "root"}] if runas is None else runas,
        "Options": [{"authenticate": False}] if options is None else options,
        "Commands": (
            [{"command": command} for command in (commands or list(reversed(COMMANDS)))]
            if command_entries is None
            else command_entries
        ),
    }
    command_spec.update(extra or {})
    return {
        "User_Specs": [
            {
                "User_List": [{"username": "diagnosis"}]
                if user_list is None
                else user_list,
                "Host_List": [{"hostname": "ALL"}] if host_list is None else host_list,
                "Cmnd_Specs": [command_spec],
            }
        ]
    }


def check(monkeypatch, capsys, document, *arguments):
    monkeypatch.setattr(checker.sys, "argv", ["sudo-nopasswd-check.py", *arguments])
    monkeypatch.setattr(checker.sys, "stdin", io.StringIO(json.dumps(document)))
    status = checker.main()
    return status, capsys.readouterr().out


def test_case_1_the_exact_rule_in_another_order_passes(monkeypatch, capsys) -> None:
    assert check(monkeypatch, capsys, diagnosis_rule(), ALLOW_LIST) == (0, "")


@pytest.mark.parametrize(
    ("document", "reason"),
    [
        pytest.param(
            diagnosis_rule(commands=[*COMMANDS, "/usr/bin/journalctl"]),
            'Cmnd_Specs[0].Commands[5] is a bare program, which sudo runs with any arguments: "/usr/bin/journalctl"; '
            'has commands not in its allow-list: ["/usr/bin/journalctl"]',
            id="case-2-extra-command",
        ),
        pytest.param(
            diagnosis_rule(commands=COMMANDS[:4]),
            'lacks commands in its allow-list: ["/usr/sbin/sshd -T"]',
            id="case-3-missing-command",
        ),
        pytest.param(
            diagnosis_rule(
                commands=["/usr/bin/firewall-cmd --list-all-zones", *COMMANDS[1:]]
            ),
            'has commands not in its allow-list: ["/usr/bin/firewall-cmd --list-all-zones"]; '
            'lacks commands in its allow-list: ["/usr/bin/firewall-cmd --list-all"]',
            id="case-4-changed-arguments",
        ),
        pytest.param(
            diagnosis_rule(
                commands=[*COMMANDS[:3], "/usr/bin/fail2ban-client", COMMANDS[4]]
            ),
            'Cmnd_Specs[0].Commands[3] is a bare program, which sudo runs with any arguments: "/usr/bin/fail2ban-client"; '
            'has commands not in its allow-list: ["/usr/bin/fail2ban-client"]; '
            'lacks commands in its allow-list: ["/usr/bin/fail2ban-client status sshd"]',
            id="case-5-bare-program",
        ),
        pytest.param(
            diagnosis_rule(
                command_entries=[
                    {"command": COMMANDS[0], "negated": True},
                    *({"command": command} for command in COMMANDS[1:]),
                ]
            ),
            'Cmnd_Specs[0].Commands[0] is not a plain command: {"command":"/usr/bin/firewall-cmd --list-all","negated":true}',
            id="case-6-negated-command",
        ),
        pytest.param(
            diagnosis_rule(runas=[{"username": "ALL"}]),
            'Cmnd_Specs[0] runs as [{"username":"ALL"}], not root alone',
            id="case-8-runas-all",
        ),
        pytest.param(
            diagnosis_rule(extra={"runasgroups": [{"usergroup": "wheel"}]}),
            'Cmnd_Specs[0] holds more than runasusers, Options and Commands: ["runasgroups"]',
            id="case-8-runasgroups",
        ),
        pytest.param(
            diagnosis_rule(host_list=[{"hostname": "web"}]),
            'Host_List is [{"hostname":"web"}], not ALL',
            id="case-8-other-host",
        ),
        pytest.param(
            diagnosis_rule(options=[{"authenticate": False}, {"setenv": True}]),
            'Cmnd_Specs[0] has options [{"authenticate":false},{"setenv":true}], not authenticate=false alone',
            id="case-10-extra-options",
        ),
    ],
)
def test_a_rule_outside_the_allow_list_is_reported(
    monkeypatch, capsys, document, reason
) -> None:
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (
        1,
        OUTSIDE + reason + "\n",
    )


@pytest.mark.parametrize(
    ("user_list", "output"),
    [
        pytest.param(
            [{"username": "nobody"}],
            'User_Specs[0] sets authenticate=false for [{"username":"nobody"}]\n',
            id="case-7-other-user",
        ),
        pytest.param(
            [{"username": "diagnosis"}, {"username": "nobody"}],
            'User_Specs[0] sets authenticate=false for [{"username":"diagnosis"},{"username":"nobody"}]\n',
            id="case-7-two-users",
        ),
        pytest.param(
            [{"username": "diagnosis", "negated": True}],
            'User_Specs[0] sets authenticate=false for [{"negated":true,"username":"diagnosis"}]\n',
            id="negated-user",
        ),
    ],
)
def test_case_7_only_the_allow_listed_user_alone_is_allowed(
    monkeypatch, capsys, user_list, output
) -> None:
    assert check(
        monkeypatch, capsys, diagnosis_rule(user_list=user_list), ALLOW_LIST
    ) == (1, output)


@pytest.mark.parametrize(
    "arguments", [(), ("{}",)], ids=["no-argument", "empty-object"]
)
def test_case_9_no_allow_list_behaves_as_before(monkeypatch, capsys, arguments) -> None:
    assert check(monkeypatch, capsys, diagnosis_rule(), *arguments) == (
        1,
        'User_Specs[0] sets authenticate=false for [{"username":"diagnosis"}]\n',
    )


@pytest.mark.parametrize(
    ("arguments", "error"),
    [
        pytest.param(("[]",), "the allow-list is not a JSON object", id="list"),
        pytest.param(("null",), "the allow-list is not a JSON object", id="null"),
        pytest.param(
            ('{"diagnosis": "/usr/sbin/sshd -T"}',),
            "the allow-list for diagnosis is not a list of strings",
            id="string-value",
        ),
        pytest.param(
            ('{"diagnosis": ["/usr/sbin/sshd -T", 1]}',),
            "the allow-list for diagnosis is not a list of strings",
            id="number-in-list",
        ),
        pytest.param(
            ("{",),
            "Expecting property name enclosed in double quotes: line 1 column 2 (char 1)",
            id="not-json",
        ),
        pytest.param(
            (ALLOW_LIST, ALLOW_LIST),
            "expected at most one allow-list argument, got 2",
            id="two-arguments",
        ),
    ],
)
def test_case_11_a_malformed_allow_list_fails_closed(
    monkeypatch, capsys, arguments, error
) -> None:
    assert check(monkeypatch, capsys, diagnosis_rule(), *arguments) == (
        2,
        f"Could not read the allow-list safely: {error}\n",
    )


@pytest.mark.parametrize(
    ("command_entries", "error"),
    [
        pytest.param(None, "Commands is not a list of objects", id="missing"),
        pytest.param("x", "Commands is not a list of objects", id="string"),
        pytest.param(["x"], "Commands is not a list of objects", id="list-of-strings"),
        pytest.param(
            [{"command": 5}], "Commands[0].command is not a string", id="number"
        ),
    ],
)
def test_malformed_commands_of_an_allow_listed_user_fail_closed(
    monkeypatch, capsys, command_entries, error
) -> None:
    document = diagnosis_rule()
    command_spec = document["User_Specs"][0]["Cmnd_Specs"][0]
    if command_entries is None:
        del command_spec["Commands"]
    else:
        command_spec["Commands"] = command_entries
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (
        2,
        f"Could not parse cvtsudoers JSON safely: User_Specs[0].Cmnd_Specs[0].{error}\n",
    )


def test_an_alias_digest_or_missing_host_list_is_reported(monkeypatch, capsys) -> None:
    document = diagnosis_rule(
        command_entries=[
            {"cmndalias": "READ_ONLY"},
            {"command": COMMANDS[0], "sha256": "abc"},
            *({"command": command} for command in COMMANDS[1:]),
        ]
    )
    del document["User_Specs"][0]["Host_List"]
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (
        1,
        OUTSIDE
        + "Host_List is null, not ALL; "
        + 'Cmnd_Specs[0].Commands[0] is not a plain command: {"cmndalias":"READ_ONLY"}; '
        + 'Cmnd_Specs[0].Commands[1] is not a plain command: {"command":"/usr/bin/firewall-cmd --list-all","sha256":"abc"}\n',
    )


def test_every_command_spec_of_the_rule_is_checked(monkeypatch, capsys) -> None:
    """The command set spans the entry; the second spec's own faults are named by index."""
    document = diagnosis_rule(commands=COMMANDS[:3])
    document["User_Specs"][0]["Cmnd_Specs"].append(
        {
            "runasusers": [{"username": "root"}],
            "Options": [{"authenticate": True}],
            "Commands": [{"command": command} for command in COMMANDS[3:]],
        }
    )
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (
        1,
        OUTSIDE
        + 'Cmnd_Specs[1] has options [{"authenticate":true}], not authenticate=false alone\n',
    )
    document["User_Specs"][0]["Cmnd_Specs"][1]["Options"] = [{"authenticate": False}]
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (0, "")


def test_authenticate_zero_is_not_authenticate_false(monkeypatch, capsys) -> None:
    """JSON 0 equals False in Python; the allow-list compares JSON values exactly."""
    document = diagnosis_rule(commands=COMMANDS[:3])
    document["User_Specs"][0]["Cmnd_Specs"].append(
        {
            "runasusers": [{"username": "root"}],
            "Options": [{"authenticate": 0}],
            "Commands": [{"command": command} for command in COMMANDS[3:]],
        }
    )
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (
        1,
        OUTSIDE
        + 'Cmnd_Specs[1] has options [{"authenticate":0}], not authenticate=false alone\n',
    )


def test_a_rule_with_a_password_is_not_checked_against_the_allow_list(
    monkeypatch, capsys
) -> None:
    document = diagnosis_rule(
        options=[{"authenticate": True}], commands=["/usr/bin/journalctl"]
    )
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (0, "")


def test_defaults_are_not_widened_by_the_allow_list(monkeypatch, capsys) -> None:
    document = {
        "Defaults": [
            {
                "Options": [{"authenticate": False}],
                "Binding": [{"username": "diagnosis"}],
            }
        ]
    }
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (
        1,
        'Defaults[0] sets authenticate=false for [{"username":"diagnosis"}]\n',
    )


def test_rules_after_a_password_rule_and_an_unlisted_rule_are_still_checked(
    monkeypatch, capsys
) -> None:
    """A rule that asks for a password, or one already reported, doesn't end the scan."""
    passwordless = [{"authenticate": False}]
    document = {
        "User_Specs": [
            {
                "User_List": [{"username": "alice"}],
                "Cmnd_Specs": [{"Options": [{"authenticate": True}]}],
            },
            {
                "User_List": [{"username": "bob"}],
                "Cmnd_Specs": [{"Options": passwordless}],
            },
            {
                "User_List": [{"username": "carol"}],
                "Cmnd_Specs": [{"Options": passwordless}],
            },
            diagnosis_rule(commands=COMMANDS[:4])["User_Specs"][0],
        ]
    }
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (
        1,
        'User_Specs[1] sets authenticate=false for [{"username":"bob"}]\n'
        'User_Specs[2] sets authenticate=false for [{"username":"carol"}]\n'
        'User_Specs[3] sets authenticate=false for [{"username":"diagnosis"}] '
        'outside its allow-list: lacks commands in its allow-list: ["/usr/sbin/sshd -T"]\n',
    )


def test_a_user_named_by_a_bare_string_is_reported(monkeypatch, capsys) -> None:
    """Only a user object can match the allow-list; anything else is reported, not a crash."""
    document = diagnosis_rule(user_list=["diagnosis"])
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (
        1,
        'User_Specs[0] sets authenticate=false for ["diagnosis"]\n',
    )


def test_root_stays_allowed_with_an_allow_list(monkeypatch, capsys) -> None:
    document = diagnosis_rule(user_list=[{"username": "root"}], commands=["ALL"])
    assert check(monkeypatch, capsys, document, ALLOW_LIST) == (0, "")


def test_command_entrypoint_reads_the_allow_list_argument() -> None:
    path = (
        Path(__file__).resolve().parents[1]
        / "roles/access/files/sudo-nopasswd-check.py"
    )
    document = json.dumps(diagnosis_rule())
    passing = subprocess.run(
        [sys.executable, str(path), ALLOW_LIST],
        input=document,
        capture_output=True,
        text=True,
        check=False,
    )
    assert (passing.returncode, passing.stdout, passing.stderr) == (0, "", "")
    bare = subprocess.run(
        [sys.executable, str(path)],
        input=document,
        capture_output=True,
        text=True,
        check=False,
    )
    assert bare.returncode == 1
