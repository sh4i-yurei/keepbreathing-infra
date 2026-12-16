"""The diagnosis role's rendered files: the key line, both sshd configurations, sudo, the hosts and the firewall rule."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

import pytest
import yaml


ANSIBLE = Path(__file__).resolve().parents[1]
ROLE = ANSIBLE / "roles" / "diagnosis"
CHECK = ANSIBLE / "roles" / "access" / "files" / "sudo-nopasswd-check.py"
SIX = {"hub", "vaultserv", "control", "engineserv", "web", "mail"}
TAILNET = {"hub", "vaultserv", "control", "engineserv"}
CLIENT = "100.109.30.18"
KEYS_PATH = "/etc/ssh/authorized_keys/%u"
PUBLIC_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJSMbnJDdVv6WUMJaxD3hQlqpXNNXLoRZe4BpFrXgK0v diagnosis\n"
COMMANDS = [
    "/usr/bin/firewall-cmd --list-all",
    "/usr/bin/firewall-cmd --get-active-zones",
    "/usr/bin/fail2ban-client status",
    "/usr/bin/fail2ban-client status sshd",
    "/usr/sbin/sshd -T",
]
CONTROL_OPTIONS = (
    'restrict,port-forwarding,permitopen="10.128.0.3:22",permitopen="10.128.0.4:22"'
)
CRYPTO_CIPHER = "aes256-gcm@openssh.com"
RENDERED = ["authorized_keys", "sshd-drop-in.conf", "sshd_config_diagnosis", "sudoers"]


def tool(name):
    """The classic sudo tools are named visudo.ws and cvtsudoers.ws where sudo-rs is the default."""
    search = os.pathsep.join([os.environ["PATH"], "/usr/sbin", "/sbin"])
    for candidate in (f"{name}.ws", name):
        found = shutil.which(candidate, path=search)
        if found:
            return found
    pytest.fail(f"{name} is not installed; CI's python job installs it")


def ansible_environment(path=None):
    environment = {key: os.environ[key] for key in ("PATH", "HOME")}
    if path:
        environment["PATH"] = os.pathsep.join([str(path), environment["PATH"]])
    environment.update(ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"), ANSIBLE_NOCOLOR="1")
    return environment


def run(argv):
    result = subprocess.run(
        argv, cwd=ANSIBLE, env=ansible_environment(), capture_output=True, text=True
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout


def play(directory, tasks, *extra, hosts="all", path=None):
    """Run tasks on the inventory's hosts locally, without become, so no vault lookup runs."""
    playbook = directory / "play.yml"
    playbook.write_text(
        yaml.safe_dump(
            [{"hosts": hosts, "gather_facts": False, "become": False, "tasks": tasks}],
            sort_keys=False,
        )
    )
    argv = [
        "ansible-playbook",
        "-i",
        "inventory.ini",
        str(playbook),
        "-e",
        "ansible_connection=local",
        "-e",
        "ansible_become=false",
        "-e",
        f"ansible_python_interpreter={sys.executable}",
        *extra,
    ]
    return subprocess.run(
        argv, cwd=ANSIBLE, env=ansible_environment(path), capture_output=True, text=True
    )


def read_key():
    return {
        "name": "Read the role's key and defaults",
        "ansible.builtin.include_role": {
            "name": str(ROLE),
            "tasks_from": "key",
            "public": True,
        },
    }


def host_keys(directory):
    key = directory / "host_key"
    subprocess.run(
        ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key)], check=True
    )
    return key


@pytest.fixture(scope="module")
def rendered(tmp_path_factory):
    """Each role template rendered for each of the six, with the runner's own host key and crypto file."""
    directory = tmp_path_factory.mktemp("rendered")
    host_key = host_keys(directory)
    crypto = directory / "opensshserver.config"
    crypto.write_text(f"Ciphers {CRYPTO_CIPHER}\n")
    output = directory / "out"
    tasks = [
        read_key(),
        {
            "ansible.builtin.file": {
                "path": f"{output}/{{{{ inventory_hostname }}}}",
                "state": "directory",
                "mode": "0700",
            }
        },
    ]
    for name in RENDERED:
        tasks.append(
            {
                "ansible.builtin.template": {
                    "src": str(ROLE / "templates" / f"{name}.j2"),
                    "dest": f"{output}/{{{{ inventory_hostname }}}}/{name}",
                    "mode": "0600",
                }
            }
        )
    extra = {
        "diagnosis_host_keys": [str(host_key)],
        "diagnosis_crypto_policy": str(crypto),
    }
    result = play(directory, tasks, "-e", json.dumps(extra))
    return {
        "output": output,
        "host_key": host_key,
        "crypto": crypto,
        "log": result.stdout + result.stderr,
    }


def rendered_file(rendered, host, name):
    path = rendered["output"] / host / name
    assert path.is_file(), f"nothing rendered at {path}:\n{rendered['log']}"
    return path


def sshd_settings(config, connection):
    result = subprocess.run(
        [tool("sshd"), "-T", "-f", str(config), "-C", connection],
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout.splitlines()


def checked(document_text, allow_list):
    return subprocess.run(
        [sys.executable, str(CHECK), json.dumps(allow_list)],
        input=document_text,
        capture_output=True,
        text=True,
    )


def task_files():
    return {
        path.name: yaml.safe_load(path.read_text()) or []
        for path in (ROLE / "tasks").glob("*.yml")
    }


def test_the_public_key_is_the_vault_items():
    key = ROLE / "files" / "diagnosis.pub"
    assert key.is_file(), f"no key file at {key}"
    assert key.read_text() == PUBLIC_KEY


def test_the_sudo_list_is_the_five_read_only_commands():
    variables = yaml.safe_load((ANSIBLE / "group_vars" / "all.yml").read_text())
    assert variables.get("diagnosis_sudo_commands") == COMMANDS
    assert variables.get("diagnosis_client_address") == CLIENT


# Case 12.
@pytest.mark.parametrize("host", sorted(SIX))
def test_the_key_line_per_host(rendered, host):
    options = CONTROL_OPTIONS if host == "control" else "restrict"
    assert (
        rendered_file(rendered, host, "authorized_keys").read_text()
        == f"{options} {PUBLIC_KEY}"
    )


# Case 13.
@pytest.mark.parametrize("host", sorted(SIX))
def test_port_22_refuses_the_key_on_the_three_vms(rendered, host, tmp_path):
    config = tmp_path / "sshd_config"
    config.write_text(
        f"Include {rendered_file(rendered, host, 'sshd-drop-in.conf')}\n"
        "AuthorizedKeysFile .ssh/test_keys\n"
        f"HostKey {rendered['host_key']}\n"
        "PidFile none\n"
    )
    expected = KEYS_PATH if host in {"control", "web", "mail"} else "none"
    diagnosis = sshd_settings(config, f"user=diagnosis,host=x,addr={CLIENT},lport=22")
    assert [line for line in diagnosis if line.startswith("authorizedkeysfile ")] == [
        f"authorizedkeysfile {expected}"
    ]
    own = sshd_settings(config, f"user=keepbreath0,host=x,addr={CLIENT},lport=22")
    assert [line for line in own if line.startswith("authorizedkeysfile ")] == [
        "authorizedkeysfile .ssh/test_keys"
    ]


# Case 14.
@pytest.mark.parametrize("host", sorted(TAILNET))
def test_the_port_2222_configuration(rendered, host):
    defaults = yaml.safe_load((ROLE / "defaults" / "main.yml").read_text())
    assert (
        defaults["diagnosis_crypto_policy"]
        == "/etc/crypto-policies/back-ends/opensshserver.config"
    )
    config = rendered_file(rendered, host, "sshd_config_diagnosis")
    settings = sshd_settings(config, f"user=diagnosis,host=x,addr={CLIENT},lport=2222")
    for expected in [
        "port 2222",
        "allowusers diagnosis",
        "disableforwarding yes",
        "usepam yes",
        "passwordauthentication no",
        "kbdinteractiveauthentication no",
        "pubkeyauthentication yes",
        f"authorizedkeysfile {KEYS_PATH}",
        f"hostkey {rendered['host_key']}",
        f"ciphers {CRYPTO_CIPHER}",
    ]:
        assert expected in settings, (expected, settings)
    assert "port 22" not in settings
    pid_files = [line for line in settings if line.startswith("pidfile ")]
    assert pid_files and all(
        line not in {"pidfile /run/sshd.pid", "pidfile /var/run/sshd.pid"}
        for line in pid_files
    ), pid_files


# Case 15.
@pytest.mark.parametrize("host", sorted(SIX))
def test_the_sudoers_file_matches_the_allow_list(rendered, host, tmp_path):
    sudoers = rendered_file(rendered, host, "sudoers")
    syntax = subprocess.run(
        [tool("visudo"), "-cf", str(sudoers)], capture_output=True, text=True
    )
    assert syntax.returncode == 0, syntax.stdout + syntax.stderr
    variables = yaml.safe_load((ANSIBLE / "group_vars" / "all.yml").read_text())
    allow_list = {"diagnosis": variables["diagnosis_sudo_commands"]}

    parsed = subprocess.run(
        [tool("cvtsudoers"), "-f", "json", str(sudoers)],
        capture_output=True,
        text=True,
        check=True,
    )
    result = checked(parsed.stdout, allow_list)
    assert (result.returncode, result.stdout, result.stderr) == (0, "", "")

    added = tmp_path / "sudoers"
    added.write_text(sudoers.read_text().rstrip("\n") + ", /usr/bin/journalctl\n")
    parsed = subprocess.run(
        [tool("cvtsudoers"), "-f", "json", str(added)],
        capture_output=True,
        text=True,
        check=True,
    )
    result = checked(parsed.stdout, allow_list)
    assert result.returncode == 1, result.stdout + result.stderr
    assert '["/usr/bin/journalctl"]' in result.stdout


# Case 15, continued: a file that only copies today's five commands would pass the case above, so
# the file is also rendered from another list and must follow it.
def test_the_sudoers_file_follows_the_variable(tmp_path):
    commands = [
        "/usr/bin/fail2ban-client status sshd",
        "/usr/bin/systemctl status sshd",
    ]
    sudoers = tmp_path / "sudoers"
    result = play(
        tmp_path,
        [
            {
                "ansible.builtin.template": {
                    "src": str(ROLE / "templates" / "sudoers.j2"),
                    "dest": str(sudoers),
                    "mode": "0600",
                }
            }
        ],
        "-e",
        json.dumps({"diagnosis_sudo_commands": commands}),
        hosts="hub",
    )
    assert result.returncode == 0, result.stdout + result.stderr
    parsed = subprocess.run(
        [tool("cvtsudoers"), "-f", "json", str(sudoers)],
        capture_output=True,
        text=True,
        check=True,
    )
    result = checked(parsed.stdout, {"diagnosis": commands})
    assert (result.returncode, result.stdout, result.stderr) == (0, "", "")


def listed_blocks(text):
    """Every play's host list from --list-hosts."""
    blocks = []
    lines = text.splitlines()
    for index, line in enumerate(lines):
        heading = re.match(r"^\s*hosts \((\d+)\):$", line)
        if not heading:
            continue
        names = []
        for following in lines[index + 1 :]:
            if not following.strip():
                break
            names.append(following.strip())
        assert len(names) == int(heading.group(1)), text
        blocks.append(set(names))
    return blocks


def port_2222_condition():
    """The when of the main.yml task that brings in the tasks writing sshd-diagnosis.service."""
    files = task_files()
    service_files = [
        name
        for name, tasks in files.items()
        if "sshd-diagnosis.service" in json.dumps(tasks)
    ]
    assert service_files, "no task file installs sshd-diagnosis.service"
    including = [
        task
        for task in files["main.yml"]
        if any(name in json.dumps(task) for name in service_files) and "when" in task
    ]
    assert len(including) == 1, including
    when = including[0]["when"]
    clauses = when if isinstance(when, list) else [when]
    return " and ".join(f"({clause})" for clause in clauses)


# Case 16.
def test_the_playbook_targets_the_six_and_the_service_the_tailnet_four(tmp_path):
    blocks = listed_blocks(
        run(
            [
                "ansible-playbook",
                "-i",
                "inventory.ini",
                "playbooks/diagnosis.yml",
                "--list-hosts",
            ]
        )
    )
    assert blocks and all(block == SIX for block in blocks), blocks

    assert listed_blocks(
        run(["ansible", "-i", "inventory.ini", "tailnet", "--list-hosts"])
    ) == [TAILNET]

    condition = port_2222_condition()
    output = tmp_path / "out"
    output.mkdir()
    result = play(
        tmp_path,
        [
            read_key(),
            {
                "ansible.builtin.copy": {
                    "content": f"{{{{ ({condition}) | bool }}}}",
                    "dest": f"{output}/{{{{ inventory_hostname }}}}",
                    "mode": "0600",
                }
            },
        ],
    )
    assert result.returncode == 0, result.stdout + result.stderr
    chosen = {path.name for path in output.iterdir() if path.read_text() == "True"}
    assert chosen == TAILNET


# Case 17.
def test_the_rich_rule_admits_only_the_laptop_on_2222(tmp_path):
    rules = [
        task["ansible.posix.firewalld"]
        for tasks in task_files().values()
        for task in tasks
        if "ansible.posix.firewalld" in task
    ]
    assert len(rules) == 1, rules
    rule = rules[0]
    assert (rule["zone"], rule["permanent"], rule["immediate"], rule["state"]) == (
        "public",
        True,
        True,
        "enabled",
    )
    output = tmp_path / "rule"
    result = play(
        tmp_path,
        [
            read_key(),
            {
                "ansible.builtin.copy": {
                    "content": rule["rich_rule"],
                    "dest": str(output),
                    "mode": "0600",
                }
            },
        ],
        hosts="hub",
    )
    assert result.returncode == 0, result.stdout + result.stderr
    assert output.read_text() == (
        f'rule family="ipv4" source address="{CLIENT}" port port="2222" protocol="tcp" accept'
    )


# Case 18.
def test_access_passes_the_allow_list_to_the_check(tmp_path):
    document = {
        "User_Specs": [
            {
                "User_List": [{"username": "diagnosis"}],
                "Host_List": [{"hostname": "ALL"}],
                "Cmnd_Specs": [
                    {
                        "runasusers": [{"username": "root"}],
                        "Options": [{"authenticate": False}],
                        "Commands": [
                            {"command": command} for command in reversed(COMMANDS)
                        ],
                    }
                ],
            }
        ]
    }
    (tmp_path / "document.json").write_text(json.dumps(document))
    fake = tmp_path / "bin"
    fake.mkdir()
    cvtsudoers = fake / "cvtsudoers"
    cvtsudoers.write_text(f"#!/bin/sh\ncat {tmp_path / 'document.json'}\n")
    cvtsudoers.chmod(0o755)
    status = tmp_path / "status"
    result = play(
        tmp_path,
        [
            {
                "block": [
                    {
                        "ansible.builtin.include_role": {
                            "name": str(ANSIBLE / "roles" / "access"),
                            "tasks_from": "nopasswd",
                        }
                    }
                ],
                "always": [
                    {
                        "ansible.builtin.copy": {
                            "content": "{{ access_nopasswd_check.rc }}",
                            "dest": str(status),
                            "mode": "0600",
                        }
                    }
                ],
            }
        ],
        hosts="hub",
        path=fake,
    )
    assert status.read_text() == "0", result.stdout + result.stderr
    assert result.returncode == 0, result.stdout + result.stderr


HUB_EXPORT_TASKS = ANSIBLE / "roles" / "hub_export" / "tasks" / "main.yml"
HUB_EXPORT_SUDOERS = "/etc/sudoers.d/hub-export"
HUB_EXPORT_LINE = 'hubexport ALL=(root) NOPASSWD: /usr/local/libexec/hub-export ""\n'


def hub_export_sudoers_task():
    """hub_export's task that writes the export account's sudoers file."""
    tasks = yaml.safe_load(HUB_EXPORT_TASKS.read_text())
    writing = [
        task["ansible.builtin.copy"]
        for task in tasks
        if task.get("ansible.builtin.copy", {}).get("dest") == HUB_EXPORT_SUDOERS
    ]
    assert len(writing) == 1, writing
    return writing[0]


def render_hub_export_sudoers(directory, host, *extra):
    """hub_export's sudoers file as the role writes it for the host, with the repository's variables."""
    output = directory / f"hub-export-{host}"
    result = play(
        directory,
        [
            {
                "ansible.builtin.copy": {
                    "content": hub_export_sudoers_task()["content"],
                    "dest": str(output),
                    "mode": "0600",
                }
            }
        ],
        *extra,
        hosts=host,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return output.read_text()


def parsed_policy(directory, *texts):
    """The given sudoers texts read together, as one file, through cvtsudoers -f json."""
    sudoers = directory / "sudoers-together"
    sudoers.write_text("".join(texts))
    syntax = subprocess.run(
        [tool("visudo"), "-cf", str(sudoers)], capture_output=True, text=True
    )
    assert syntax.returncode == 0, syntax.stdout + syntax.stderr
    return subprocess.run(
        [tool("cvtsudoers"), "-f", "json", str(sudoers)],
        capture_output=True,
        text=True,
        check=True,
    ).stdout


def access_check(directory, document_text, hosts, *extra):
    """Run access's nopasswd tasks on the hosts against the document; each host's exit status and output."""
    (directory / "document.json").write_text(document_text)
    fake = directory / "bin"
    fake.mkdir(exist_ok=True)
    cvtsudoers = fake / "cvtsudoers"
    cvtsudoers.write_text(f"#!/bin/sh\ncat {directory / 'document.json'}\n")
    cvtsudoers.chmod(0o755)
    output = directory / "checked"
    output.mkdir(exist_ok=True)
    result = play(
        directory,
        [
            {
                "block": [
                    {
                        "ansible.builtin.include_role": {
                            "name": str(ANSIBLE / "roles" / "access"),
                            "tasks_from": "nopasswd",
                        }
                    }
                ],
                "always": [
                    {
                        "ansible.builtin.copy": {
                            "content": "{{ access_nopasswd_check | to_json }}",
                            "dest": f"{output}/{{{{ inventory_hostname }}}}",
                            "mode": "0600",
                        }
                    }
                ],
            }
        ],
        *extra,
        hosts=hosts,
        path=fake,
    )
    checked_hosts = {}
    for path in output.iterdir():
        registered = json.loads(path.read_text())
        checked_hosts[path.name] = (registered["rc"], registered["stdout"])
    assert set(checked_hosts) == set(hosts.split(":")), result.stdout + result.stderr
    return checked_hosts


# Case 19.
def test_hubexport_passes_only_where_it_belongs(rendered, tmp_path):
    document = parsed_policy(
        tmp_path,
        rendered_file(rendered, "web", "sudoers").read_text(),
        render_hub_export_sudoers(tmp_path, "web"),
    )
    results = access_check(tmp_path, document, "web:mail:hub:control")
    for host in ("web", "mail"):
        assert results[host] == (0, ""), (host, results[host])
    for host in ("hub", "control"):
        status, output = results[host]
        assert status == 1, (host, results[host])
        assert '[{"username":"hubexport"}]' in output, (host, output)


# Case 19, continued: hubexport's rule with an argument added, or without its "", is not the
# allowed command.
@pytest.mark.parametrize(
    "command",
    ["/usr/local/libexec/hub-export --all", "/usr/local/libexec/hub-export"],
    ids=["argument-added", "bare-program"],
)
def test_hubexport_passes_only_with_its_one_command(rendered, tmp_path, command):
    rule = render_hub_export_sudoers(tmp_path, "web")
    changed = rule.replace('/usr/local/libexec/hub-export ""', command)
    assert changed != rule
    document = parsed_policy(
        tmp_path, rendered_file(rendered, "web", "sudoers").read_text(), changed
    )
    status, output = access_check(tmp_path, document, "web")["web"]
    assert status == 1, output
    assert '[{"username":"hubexport"}]' in output, output


# Case 20.
@pytest.mark.parametrize("host", ["web", "mail"])
def test_the_hub_export_sudoers_file_is_unchanged(tmp_path, host):
    assert render_hub_export_sudoers(tmp_path, host) == HUB_EXPORT_LINE


# Requirement 10a: hub_export's rule and its allowance come from the same variable, so changing
# that variable changes both, and the check still passes. A rule written out by hand beside a
# variable the allow-list reads would pass cases 19 and 20 and fail here.
def test_the_hub_export_rule_and_its_allowance_follow_one_variable(rendered, tmp_path):
    variables = yaml.safe_load((ANSIBLE / "group_vars" / "all.yml").read_text())
    named = [
        name
        for name, value in variables.items()
        if value == '/usr/local/libexec/hub-export ""'
    ]
    assert len(named) == 1, named
    other = {named[0]: "/usr/local/libexec/hub-export --check"}
    rule = render_hub_export_sudoers(tmp_path, "web", "-e", json.dumps(other))
    assert (
        rule == "hubexport ALL=(root) NOPASSWD: /usr/local/libexec/hub-export --check\n"
    )
    document = parsed_policy(
        tmp_path, rendered_file(rendered, "web", "sudoers").read_text(), rule
    )
    results = access_check(tmp_path, document, "web", "-e", json.dumps(other))
    assert results["web"] == (0, ""), results["web"]


# Requirement 3: the role refuses to run on anything but one ssh-ed25519 line.
@pytest.mark.parametrize(
    "content",
    [
        None,
        "",
        PUBLIC_KEY + PUBLIC_KEY,
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ diagnosis\n",
        "restrict " + PUBLIC_KEY,
    ],
    ids=["missing", "empty", "two-lines", "rsa", "with-options"],
)
def test_the_role_refuses_a_key_file_that_is_not_one_ed25519_line(tmp_path, content):
    key = tmp_path / "diagnosis.pub"
    if content is not None:
        key.write_text(content)
    result = play(
        tmp_path, [read_key()], "-e", f"diagnosis_public_key_file={key}", hosts="hub"
    )
    assert result.returncode != 0
    assert "must be exactly one ssh-ed25519 line" in result.stdout + result.stderr, (
        result.stdout
    )
