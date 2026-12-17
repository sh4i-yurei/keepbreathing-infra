"""The diagnosis client on the laptop: the key, ssh_config, known_hosts and the proxy helper.

Every run here uses a temporary HOME and a stand-in bw that holds a test key, so nothing reads
the real vault item, writes the real ~/.local/share/diagnosis-ssh or reaches a server. The ssh
runs stop at a test proxy on localhost that answers 403.
"""

from __future__ import annotations

import base64
import io
import json
import os
from pathlib import Path
import re
import site
import socket
import stat
import subprocess
import sys
import threading

import pytest
import yaml

from load_source import load_source


ANSIBLE = Path(__file__).resolve().parents[1]
ROLE = ANSIBLE / "roles" / "diagnosis_client"
HELPER = ROLE / "files" / "diagnosis-proxy.py"
PLAYBOOK = ANSIBLE / "playbooks" / "diagnosis-client.yml"
DIAGNOSIS_PUB = ANSIBLE / "roles" / "diagnosis" / "files" / "diagnosis.pub"
ITEM = "diagnosis ed25519"
SIX = {"hub", "vaultserv", "control", "engineserv", "web", "mail"}
TAILNET = {"hub", "vaultserv", "control", "engineserv"}
DOMAIN = "tail4cf2f3.ts.net"
JUMP_ADDRESS = "129.212.184.103"
VPC = {"web": "10.128.0.3", "mail": "10.128.0.4"}
JUMP = "diagnosis-jump"
FETCH = "Fetch the become password"
READ_TASK = "Read the server's host key"
ENCODED_PROXY_USER = "srt%2Buser:tok%3Den"
PROXY_CREDENTIAL = base64.b64encode(b"srt+user:tok=en").decode()
FORBIDDEN = b"HTTP/1.1 403 Forbidden"


# A stand-in TCP proxy on a chosen loopback address and echo server on 127.0.0.1.


def close_listener(server):
    """Stop listening now: a plain close leaves a thread blocked in accept holding the port."""
    try:
        server.shutdown(socket.SHUT_RDWR)
    except OSError:
        pass
    server.close()


class Echo:
    """Echo every byte back until the client stops sending, then close."""

    def __init__(self):
        self.server = socket.create_server(("127.0.0.1", 0))
        self.port = self.server.getsockname()[1]
        self.connections = 0
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                client, _ = self.server.accept()
            except OSError:
                return
            self.connections += 1
            with client:
                while data := client.recv(65536):
                    client.sendall(data)

    def close(self):
        close_listener(self.server)


class Proxy:
    """Record each request head, then answer it; a 200 joins the client to the echo server.

    A banner stands for a far end that greets first, as sshd does: its bytes go out in the same
    send as the answer, and then the far end hangs up.
    """

    def __init__(
        self, answer, echo=None, close_early=False, banner=b"", address="127.0.0.1"
    ):
        family = socket.AF_INET6 if ":" in address else socket.AF_INET
        self.server = socket.create_server((address, 0), family=family)
        self.port = self.server.getsockname()[1]
        self.answer = answer
        self.echo = echo
        self.close_early = close_early
        self.banner = banner
        self.connections = 0
        self.heads = []
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                client, _ = self.server.accept()
            except OSError:
                return
            self.connections += 1
            threading.Thread(target=self.handle, args=(client,), daemon=True).start()

    def handle(self, client):
        with client:
            if self.close_early:
                client.recv(65536)
                return
            head = b""
            while not head.endswith(b"\r\n\r\n"):
                byte = client.recv(1)
                if not byte:
                    return
                head += byte
            self.heads.append(head.decode())
            client.sendall(self.answer + b"\r\n\r\n" + self.banner)
            if self.banner or self.answer.split(b" ")[1:2] != [b"200"]:
                return
            upstream = socket.create_connection(("127.0.0.1", self.echo.port))
            with upstream:
                threading.Thread(
                    target=self.pipe, args=(client, upstream), daemon=True
                ).start()
                self.pipe(upstream, client)

    @staticmethod
    def pipe(source, destination):
        while data := source.recv(65536):
            destination.sendall(data)
        try:
            destination.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    def connects(self):
        return [head.split("\r\n")[0] for head in self.heads]

    def close(self):
        close_listener(self.server)


@pytest.fixture
def echo():
    server = Echo()
    yield server
    server.close()


def proxy_url(port, user=ENCODED_PROXY_USER, host="localhost"):
    return f"http://{user}@{host}:{port}"


# Cases 13 to 16: the helper, run in this process so mutation testing reaches it.


class TestProxyHelper:
    def run_main(self, argv, environ, data=b"hello diagnosis\n"):
        """Run the helper's main with data on its stdin; stop the test if it hangs."""
        helper = load_source("ansible/roles/diagnosis_client/files/diagnosis-proxy.py")
        read_end, write_end = os.pipe()
        stdout = io.BytesIO()
        stderr = io.StringIO()
        result = {}

        def feed():
            # A pipe holds 64 KiB, so a larger stdin is written while the helper reads it.
            try:
                with os.fdopen(write_end, "wb") as pipe:
                    pipe.write(data)
            except BrokenPipeError:
                pass

        def target():
            result["code"] = helper.main(argv, environ, read_end, stdout, stderr)

        writer = threading.Thread(target=feed, daemon=True)
        writer.start()
        thread = threading.Thread(target=target, daemon=True)
        thread.start()
        thread.join(15)
        os.close(read_end)
        writer.join(5)
        assert not thread.is_alive(), "the helper did not finish"
        return result["code"], stdout.getvalue(), stderr.getvalue()

    def test_sandbox_tunnel_sends_decoded_basic_credential_and_relays(self, echo):
        proxy = Proxy(b"HTTP/1.1 200 Connection established", echo)
        environ = {"SANDBOX_RUNTIME": "1", "ALL_PROXY": proxy_url(proxy.port)}
        try:
            code, out, err = self.run_main(
                ["diagnosis-proxy", f"hub.{DOMAIN}", "2222"], environ
            )
        finally:
            proxy.close()
        assert (code, out, err) == (0, b"hello diagnosis\n", "")
        assert proxy.heads == [
            f"CONNECT hub.{DOMAIN}:2222 HTTP/1.1\r\n"
            f"Host: hub.{DOMAIN}:2222\r\n"
            f"Proxy-Authorization: Basic {PROXY_CREDENTIAL}\r\n"
            "\r\n"
        ]
        assert echo.connections == 1

    @pytest.mark.parametrize(
        ("address", "url_host"),
        [("127.0.0.1", "127.0.0.1"), ("127.0.0.2", "127.0.0.2"), ("::1", "[::1]")],
        ids=["sandbox-address", "other-ipv4-loopback", "ipv6-loopback"],
    )
    def test_sandbox_uses_the_given_loopback_proxy(self, echo, address, url_host):
        proxy = Proxy(b"HTTP/1.1 200 Connection established", echo, address=address)
        environ = {
            "SANDBOX_RUNTIME": "1",
            "ALL_PROXY": proxy_url(proxy.port, host=url_host),
        }
        try:
            code, out, err = self.run_main(
                ["diagnosis-proxy", f"hub.{DOMAIN}", "2222"], environ
            )
        finally:
            proxy.close()
        assert (code, out, err) == (0, b"hello diagnosis\n", "")
        assert proxy.heads == [
            f"CONNECT hub.{DOMAIN}:2222 HTTP/1.1\r\n"
            f"Host: hub.{DOMAIN}:2222\r\n"
            f"Proxy-Authorization: Basic {PROXY_CREDENTIAL}\r\n"
            "\r\n"
        ]
        assert echo.connections == 1

    def test_large_stream_is_relayed_whole(self, echo):
        proxy = Proxy(b"HTTP/1.1 200 Connection established", echo)
        environ = {"SANDBOX_RUNTIME": "1", "ALL_PROXY": proxy_url(proxy.port)}
        data = bytes(range(256)) * 512
        try:
            code, out, _ = self.run_main(
                ["diagnosis-proxy", JUMP_ADDRESS, "22"], environ, data
            )
        finally:
            proxy.close()
        assert code == 0 and out == data
        assert proxy.connects() == [f"CONNECT {JUMP_ADDRESS}:22 HTTP/1.1"]

    def test_far_end_bytes_sent_with_the_proxy_answer_are_relayed(self):
        # sshd speaks first, so its banner can arrive in the same packet as the proxy's 200.
        banner = b"SSH-2.0-OpenSSH_10.2\r\n"
        proxy = Proxy(b"HTTP/1.1 200 Connection established", banner=banner)
        environ = {"SANDBOX_RUNTIME": "1", "ALL_PROXY": proxy_url(proxy.port)}
        try:
            code, out, err = self.run_main(
                ["diagnosis-proxy", f"hub.{DOMAIN}", "2222"], environ, b""
            )
        finally:
            proxy.close()
        assert (code, out, err) == (0, banner, "")

    @pytest.mark.parametrize(
        "answer",
        [
            b"HTTP/1.1 502 Bad Gateway",
            FORBIDDEN,
            b"HTTP/1.1 2000 Odd",
            b"HTTP/1.1",
            b"HTTP/1.1  200 Connection established",
            b"HTTP/1.1\t200 Connection established",
        ],
        ids=["502", "403", "2000", "no-status", "double-space-200", "tab-200"],
    )
    def test_proxy_refusal_exits_with_its_status_line(self, echo, answer):
        proxy = Proxy(answer, echo)
        environ = {"SANDBOX_RUNTIME": "1", "ALL_PROXY": proxy_url(proxy.port)}
        try:
            code, out, err = self.run_main(["diagnosis-proxy", "web", "22"], environ)
        finally:
            proxy.close()
        assert code == 1 and out == b""
        assert err == (
            f"diagnosis proxy: the proxy refused web:22: {answer.decode()}\n"
        )
        assert "tok" not in err
        assert echo.connections == 0

    def test_proxy_closing_before_answering_is_an_error(self, echo):
        proxy = Proxy(b"", echo, close_early=True)
        environ = {"SANDBOX_RUNTIME": "1", "ALL_PROXY": proxy_url(proxy.port)}
        try:
            code, out, err = self.run_main(["diagnosis-proxy", "web", "22"], environ)
        finally:
            proxy.close()
        assert (code, out) == (1, b"")
        assert err == (
            "diagnosis proxy: the proxy closed the connection before answering\n"
        )

    @pytest.mark.parametrize(
        ("all_proxy", "reason"),
        [
            (None, "SANDBOX_RUNTIME is 1 but ALL_PROXY is not set"),
            ("", "SANDBOX_RUNTIME is 1 but ALL_PROXY is not set"),
            (
                "socks5h://srt%2Buser:tok%3Den@localhost:{port}",
                "ALL_PROXY is not an http:// proxy",
            ),
            (
                "https://srt%2Buser:tok%3Den@localhost:{port}",
                "ALL_PROXY is not an http:// proxy",
            ),
            *[
                (
                    f"http://srt%2Buser:tok%3Den@{host}:{{port}}",
                    "ALL_PROXY is not a loopback proxy with a port",
                )
                for host in (
                    "proxy.example",
                    "10.0.0.1",
                    "0.0.0.0",
                    "127.0.0.1.example",
                    "localhost.example",
                )
            ],
            (
                "http://srt%2Buser:tok%3Den@127.0.0.1",
                "ALL_PROXY is not a loopback proxy with a port",
            ),
            (
                "http://srt%2Buser:tok%3Den@localhost:port",
                "ALL_PROXY's port is not a number",
            ),
            ("http://localhost:{port}", "ALL_PROXY carries no user and token"),
            (
                "http://srt%2Buser@localhost:{port}",
                "ALL_PROXY carries no user and token",
            ),
        ],
        ids=[
            "unset",
            "empty",
            "socks5h",
            "https",
            "proxy-host",
            "private-ipv4",
            "unspecified-ipv4",
            "ipv4-name",
            "localhost-name",
            "no-port",
            "bad-port",
            "no-credential",
            "no-token",
        ],
    )
    def test_sandbox_without_a_usable_proxy_connects_nowhere(
        self, echo, all_proxy, reason
    ):
        proxy = Proxy(b"HTTP/1.1 200 Connection established", echo)
        environ = {"SANDBOX_RUNTIME": "1"}
        if all_proxy is not None:
            environ["ALL_PROXY"] = all_proxy.format(port=proxy.port)
        try:
            code, out, err = self.run_main(
                ["diagnosis-proxy", "127.0.0.1", str(echo.port)], environ
            )
        finally:
            proxy.close()
        assert (code, out, err) == (1, b"", f"diagnosis proxy: {reason}\n")
        assert proxy.connections == 0 and echo.connections == 0

    @pytest.mark.parametrize("sandbox", [None, "0", ""], ids=["unset", "zero", "empty"])
    def test_outside_the_sandbox_connects_directly(self, echo, sandbox):
        proxy = Proxy(b"HTTP/1.1 200 Connection established", echo)
        environ = {"ALL_PROXY": proxy_url(proxy.port)}
        if sandbox is not None:
            environ["SANDBOX_RUNTIME"] = sandbox
        try:
            code, out, err = self.run_main(
                ["diagnosis-proxy", "127.0.0.1", str(echo.port)], environ
            )
        finally:
            proxy.close()
        assert (code, out, err) == (0, b"hello diagnosis\n", "")
        assert proxy.connections == 0 and echo.connections == 1

    def test_direct_connection_failure_is_an_error(self, echo):
        port = echo.port
        echo.close()
        code, out, err = self.run_main(["diagnosis-proxy", "127.0.0.1", str(port)], {})
        assert (code, out) == (1, b"")
        assert err.startswith("diagnosis proxy: ") and "refused" in err.lower()

    @pytest.mark.parametrize(
        "argv",
        [
            ["diagnosis-proxy"],
            ["diagnosis-proxy", "hub"],
            ["diagnosis-proxy", "hub", "22", "extra"],
            ["diagnosis-proxy", "-oProxyCommand=x", "22"],
            ["diagnosis-proxy", ".hub", "22"],
            ["diagnosis-proxy", "hub;true", "22"],
            ["diagnosis-proxy", "hub", "0"],
            ["diagnosis-proxy", "hub", "022"],
            ["diagnosis-proxy", "hub", "65536"],
            ["diagnosis-proxy", "hub", "123456"],
            ["diagnosis-proxy", "hub", "22x"],
        ],
    )
    def test_bad_arguments_are_refused_before_connecting(self, echo, argv):
        proxy = Proxy(b"HTTP/1.1 200 Connection established", echo)
        environ = {"SANDBOX_RUNTIME": "1", "ALL_PROXY": proxy_url(proxy.port)}
        try:
            code, out, err = self.run_main(argv, environ)
        finally:
            proxy.close()
        assert (code, out, err) == (2, b"", "usage: diagnosis-proxy HOST PORT\n")
        assert proxy.connections == 0

    def test_highest_port_is_accepted(self, echo):
        proxy = Proxy(FORBIDDEN, echo)
        environ = {"SANDBOX_RUNTIME": "1", "ALL_PROXY": proxy_url(proxy.port)}
        try:
            code, _, _ = self.run_main(["diagnosis-proxy", "a-1.b", "65535"], environ)
        finally:
            proxy.close()
        assert code == 1
        assert proxy.connects() == ["CONNECT a-1.b:65535 HTTP/1.1"]

    def test_script_runs_main_with_its_own_arguments(self):
        result = subprocess.run(
            [sys.executable, str(HELPER), "hub"],
            capture_output=True,
            text=True,
            env={
                name: value
                for name, value in os.environ.items()
                if name not in ("SANDBOX_RUNTIME", "ALL_PROXY")
            },
        )
        assert (result.returncode, result.stdout, result.stderr) == (
            2,
            "",
            "usage: diagnosis-proxy HOST PORT\n",
        )


# The role and playbook, run with a temporary HOME and a stand-in bw.


FAKE_BW = """#!/usr/bin/env python3
import json
import os
import sys

with open(os.environ['FAKE_BW_LOG'], 'a') as log:
    log.write(json.dumps(sys.argv[1:]) + '\\n')
items = json.loads(os.environ['FAKE_BW_ITEMS'])
if sys.argv[1:4] == ['list', 'items', '--search'] and len(sys.argv) == 5:
    print(json.dumps([item for item in items if sys.argv[4] in item['name']]))
else:
    sys.exit(1)
"""


def keypair(path, comment):
    subprocess.run(
        ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", comment, "-f", str(path)],
        check=True,
    )
    return path.read_text(), Path(f"{path}.pub").read_text()


def key_fields(line):
    return " ".join(line.split()[:2])


class Laptop:
    """A temporary HOME, a stand-in bw holding a test key, and six test host keys."""

    def __init__(self, root):
        self.root = root
        self.home = root / "home"
        self.home.mkdir()
        self.directory = self.home / ".local" / "share" / "diagnosis-ssh"
        bin_dir = root / "bin"
        bin_dir.mkdir()
        (bin_dir / "bw").write_text(FAKE_BW)
        (bin_dir / "bw").chmod(0o755)
        runtime = root / "runtime"
        runtime.mkdir()
        (runtime / "bw-session").write_text("session-1")
        self.log = root / "bw.jsonl"
        self.private, public = keypair(root / "client", "diagnosis-test")
        # The given diagnosis.pub carries a comment; the stored public key does not.
        self.public_file = root / "diagnosis.pub"
        self.public_file.write_text(key_fields(public) + " diagnosis\n")
        self.host_keys = {}
        for host in sorted(SIX):
            _, host_public = keypair(root / f"host-{host}", f"root@{host}")
            self.host_keys[host] = key_fields(host_public)
        self.items = [self.item(public)]
        self.runs = []
        self.environment = {
            "PATH": os.pathsep.join([str(bin_dir), os.environ["PATH"]]),
            "HOME": str(self.home),
            # A user-installed Ansible is found from HOME, which this replaces.
            "PYTHONUSERBASE": site.getuserbase(),
            "XDG_RUNTIME_DIR": str(runtime),
            "FAKE_BW_LOG": str(self.log),
            "ANSIBLE_CONFIG": str(ANSIBLE / "ansible.cfg"),
            "ANSIBLE_NOCOLOR": "1",
            "ANSIBLE_REMOTE_TMP": str(root / "ansible-tmp"),
        }

    def item(self, public):
        return {
            "object": "item",
            "type": 5,
            "name": ITEM,
            "sshKey": {
                "privateKey": self.private.rstrip("\n"),
                "publicKey": key_fields(public),
                "keyFingerprint": "SHA256:test",
            },
        }

    def calls(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def run(self, argv):
        environment = self.environment | {"FAKE_BW_ITEMS": json.dumps(self.items)}
        return subprocess.run(
            argv, cwd=ANSIBLE, env=environment, capture_output=True, text=True
        )

    def apply_role(self, *extra, **variables):
        """Apply the role on localhost with the test host keys and the test diagnosis.pub."""
        values = {
            "diagnosis_client_host_keys": self.host_keys,
            "diagnosis_client_public_key_file": str(self.public_file),
        } | variables
        values = {name: value for name, value in values.items() if value is not None}
        (self.root / "values.json").write_text(json.dumps(values))
        playbook = self.root / "role.yml"
        playbook.write_text(
            yaml.safe_dump(
                [
                    {
                        "hosts": "localhost",
                        "connection": "local",
                        "gather_facts": False,
                        "become": False,
                        "vars": {"ansible_become": False},
                        "roles": [str(ROLE)],
                    }
                ]
            )
        )
        return self.run(
            [
                "ansible-playbook",
                "-i",
                "inventory.ini",
                str(playbook),
                "-e",
                f"@{self.root / 'values.json'}",
                *extra,
            ]
        )

    def run_playbook(self, *extra):
        """The real playbook, its servers stood in for by this machine reading one test key."""
        host_key = self.root / "host-hub.pub"
        return self.run(
            [
                "ansible-playbook",
                "-i",
                "inventory.ini",
                str(PLAYBOOK),
                "-e",
                "ansible_connection=local",
                "-e",
                f"ansible_python_interpreter={sys.executable}",
                "-e",
                f"diagnosis_client_host_key_path={host_key}",
                *extra,
            ]
        )

    def ssh_settings(self, host):
        result = subprocess.run(
            ["ssh", "-G", "-F", str(self.directory / "ssh_config"), host],
            env={"PATH": os.environ["PATH"], "HOME": str(self.home)},
            capture_output=True,
            text=True,
        )
        assert result.returncode == 0, result.stderr
        settings = {}
        for line in result.stdout.splitlines():
            name, _, value = line.partition(" ")
            settings.setdefault(name, []).append(value)
        return settings


@pytest.fixture(scope="module")
def installed(tmp_path_factory):
    """The role applied twice: first verbosely with diffs, then plainly."""
    laptop = Laptop(tmp_path_factory.mktemp("laptop"))
    first = laptop.apply_role("-vvv", "--diff")
    assert first.returncode == 0, first.stdout + first.stderr
    second = laptop.apply_role()
    assert second.returncode == 0, second.stdout + second.stderr
    laptop.runs = [first, second]
    return laptop


def helper_path(laptop):
    return str(laptop.directory / "diagnosis-proxy")


COMMON = {
    "user": ["diagnosis"],
    "identitiesonly": ["yes"],
    "identityagent": ["none"],
    "globalknownhostsfile": ["/dev/null"],
    "stricthostkeychecking": ["true"],
    "updatehostkeys": ["false"],
    "controlmaster": ["false"],
    "batchmode": ["yes"],
    "passwordauthentication": ["no"],
}


def assert_common(laptop, settings):
    for name, value in COMMON.items():
        assert settings.get(name) == value, name
    assert settings["identityfile"] == [str(laptop.directory / "diagnosis_ed25519")]
    assert settings["userknownhostsfile"] == [str(laptop.directory / "known_hosts")]
    # ssh -G prints a control path only when one is set; ControlPath none prints nothing.
    assert "controlpath" not in settings


@pytest.mark.parametrize("host", sorted(TAILNET))
def test_tailnet_hosts_go_to_port_2222_through_the_helper(installed, host):
    settings = installed.ssh_settings(host)
    assert settings["hostname"] == [f"{host}.{DOMAIN}"]
    assert settings["port"] == ["2222"]
    assert settings["proxycommand"] == [f"{helper_path(installed)} %h %p"]
    assert "proxyjump" not in settings
    assert_common(installed, settings)


@pytest.mark.parametrize("host", ["web", "mail"])
def test_droplets_go_through_the_jump_entry(installed, host):
    settings = installed.ssh_settings(host)
    assert settings["hostname"] == [VPC[host]]
    assert settings["port"] == ["22"]
    assert settings["proxyjump"] == [JUMP]
    assert "proxycommand" not in settings
    assert_common(installed, settings)


def test_jump_entry_reaches_the_public_address_through_the_helper(installed):
    settings = installed.ssh_settings(JUMP)
    assert settings["hostname"] == [JUMP_ADDRESS]
    assert settings["port"] == ["22"]
    assert settings["proxycommand"] == [f"{helper_path(installed)} %h %p"]
    assert "proxyjump" not in settings
    assert_common(installed, settings)


@pytest.mark.parametrize(
    ("host", "connect"),
    [
        ("hub", f"CONNECT hub.{DOMAIN}:2222 HTTP/1.1"),
        ("engineserv", f"CONNECT engineserv.{DOMAIN}:2222 HTTP/1.1"),
        ("web", f"CONNECT {JUMP_ADDRESS}:22 HTTP/1.1"),
        ("mail", f"CONNECT {JUMP_ADDRESS}:22 HTTP/1.1"),
    ],
)
def test_ssh_asks_the_sandbox_proxy_for_the_right_target(
    installed, echo, host, connect
):
    proxy = Proxy(FORBIDDEN, echo)
    environment = {
        "PATH": os.environ["PATH"],
        "HOME": str(installed.home),
        "SANDBOX_RUNTIME": "1",
        "ALL_PROXY": proxy_url(proxy.port, host="127.0.0.1"),
    }
    try:
        result = subprocess.run(
            ["ssh", "-F", str(installed.directory / "ssh_config"), host, "true"],
            env=environment,
            capture_output=True,
            text=True,
            timeout=30,
        )
    finally:
        proxy.close()
    assert result.returncode != 0
    assert proxy.connects() == [connect]
    assert f"Proxy-Authorization: Basic {PROXY_CREDENTIAL}\r\n" in proxy.heads[0]
    assert all("10.128.0." not in head for head in proxy.heads)
    assert "tok=en" not in result.stderr and "tok%3Den" not in result.stderr
    assert echo.connections == 0


def known(laptop, name):
    result = subprocess.run(
        ["ssh-keygen", "-F", name, "-f", str(laptop.directory / "known_hosts")],
        capture_output=True,
        text=True,
    )
    return [line for line in result.stdout.splitlines() if not line.startswith("#")]


@pytest.mark.parametrize(
    ("name", "host"),
    [(f"[{host}.{DOMAIN}]:2222", host) for host in sorted(TAILNET)]
    + [(JUMP_ADDRESS, "control"), (VPC["web"], "web"), (VPC["mail"], "mail")],
)
def test_known_hosts_holds_each_server_under_the_name_ssh_checks(installed, name, host):
    assert known(installed, name) == [f"{name} {installed.host_keys[host]}"]


@pytest.mark.parametrize(
    "name", [f"hub.{DOMAIN}", "hub", "[10.128.0.3]:2222", f"[web.{DOMAIN}]:2222"]
)
def test_known_hosts_holds_no_other_names(installed, name):
    assert known(installed, name) == []


def test_known_hosts_has_one_line_per_name(installed):
    lines = (installed.directory / "known_hosts").read_text().splitlines()
    assert len(lines) == 7 and len({line.split()[0] for line in lines}) == 7


def test_files_have_their_modes_and_the_key_is_exact(installed):
    expected = {
        installed.directory: 0o700,
        installed.directory / "diagnosis_ed25519": 0o600,
        installed.directory / "ssh_config": 0o644,
        installed.directory / "known_hosts": 0o644,
        installed.directory / "diagnosis-proxy": 0o755,
    }
    for path, mode in expected.items():
        status = path.stat()
        assert stat.S_IMODE(status.st_mode) == mode, path
        assert status.st_uid == os.getuid(), path
    assert sorted(path.name for path in installed.directory.iterdir()) == sorted(
        path.name for path in expected if path != installed.directory
    )
    key = (installed.directory / "diagnosis_ed25519").read_bytes()
    assert key == installed.private.encode()
    helper = (installed.directory / "diagnosis-proxy").read_bytes()
    assert helper == HELPER.read_bytes()


def test_second_run_changes_nothing(installed):
    first, second = installed.runs
    assert re.search(r"localhost\s+: ok=\d+\s+changed=[1-9]", first.stdout)
    assert re.search(r"localhost\s+: ok=\d+\s+changed=0\s", second.stdout)


def test_no_line_of_the_private_key_is_shown(installed):
    shown = "".join(run.stdout + run.stderr for run in installed.runs)
    lines = [line for line in installed.private.splitlines() if line]
    assert lines
    assert all(line not in shown for line in lines)


def test_reads_only_the_diagnosis_item(installed):
    assert installed.calls() and all(
        call == ["list", "items", "--search", ITEM] for call in installed.calls()
    )


def test_a_stored_public_key_other_than_the_given_one_writes_nothing(tmp_path):
    laptop = Laptop(tmp_path)
    _, other = keypair(tmp_path / "other", "other")
    laptop.items = [laptop.item(other)]
    result = laptop.apply_role()
    shown = result.stdout + result.stderr
    assert result.returncode != 0
    assert f"The vault item '{ITEM}' holds a public key other than" in shown
    assert not laptop.directory.exists()
    assert all(line not in shown for line in laptop.private.splitlines() if line)


def test_the_given_public_key_is_the_diagnosis_roles_by_default(tmp_path):
    laptop = Laptop(tmp_path)
    laptop.items = [laptop.item(DIAGNOSIS_PUB.read_text())]
    result = laptop.apply_role(diagnosis_client_public_key_file=None)
    assert result.returncode == 0, result.stdout + result.stderr
    assert (laptop.directory / "diagnosis_ed25519").read_text() == laptop.private


# Case 12 and its two refusals: the playbook's plays and what they may reach.


def listed_plays(*flags):
    environment = {key: os.environ[key] for key in ("PATH", "HOME")}
    environment.update(
        ANSIBLE_CONFIG=str(ANSIBLE / "ansible.cfg"),
        ANSIBLE_NOCOLOR="1",
        ANSIBLE_LOCAL_TEMP="/tmp",
    )
    result = subprocess.run(
        ["ansible-playbook", str(PLAYBOOK), "--list-hosts", *flags],
        cwd=ANSIBLE,
        env=environment,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    plays = []
    for block in re.split(r"(?=^  play #\d+ )", result.stdout, flags=re.MULTILINE)[1:]:
        name = re.search(r"^  play #\d+ \([^)]*\): ([^\t\n]+)", block).group(1)
        hosts = set(re.findall(r"^      (\S+)$", block, re.MULTILINE))
        plays.append((name, hosts))
    return plays


def test_plays_reach_the_six_then_the_laptop():
    assert listed_plays("--limit", "all:localhost") == [
        (FETCH, SIX | {"localhost"}),
        ("Read each server's host key", SIX),
        ("Install the diagnosis client", {"localhost"}),
    ]


def test_full_run_never_asks_for_a_sudo_password(tmp_path):
    laptop = Laptop(tmp_path)
    laptop.items = [laptop.item(DIAGNOSIS_PUB.read_text())] + [
        {
            "object": "item",
            "type": 1,
            "name": f"keepbreath0 sudo ({host})",
            "login": {"username": "keepbreath0", "password": f"pw-{host}-1"},
        }
        for host in sorted(SIX | {"localhost"})
    ]
    result = laptop.run_playbook("--limit", "all:localhost")
    shown = result.stdout + result.stderr
    assert result.returncode == 0, shown
    assert laptop.calls() and all(
        call == ["list", "items", "--search", ITEM] for call in laptop.calls()
    )
    hub_key = key_fields((tmp_path / "host-hub.pub").read_text())
    assert known(laptop, f"[web.{DOMAIN}]:2222") == []
    assert known(laptop, VPC["web"]) == [f"{VPC['web']} {hub_key}"]
    assert all(f"pw-{host}-1" not in shown for host in SIX)


def test_run_without_limit_is_refused_before_reading_host_keys(tmp_path):
    laptop = Laptop(tmp_path)
    result = laptop.run_playbook()
    shown = result.stdout + result.stderr
    assert result.returncode != 0
    assert (
        "This run would reach 7 machines (control, engineserv, hub, localhost, mail, "
        "vaultserv, web) without --limit." in shown
    )
    assert READ_TASK not in shown
    assert laptop.calls() == []
    assert not laptop.directory.exists()


def test_keys_from_five_servers_write_nothing(tmp_path):
    laptop = Laptop(tmp_path)
    laptop.items = [laptop.item(DIAGNOSIS_PUB.read_text())]
    result = laptop.run_playbook("--limit", "all:localhost:!mail")
    shown = result.stdout + result.stderr
    assert result.returncode != 0
    assert "No host key came from mail." in shown
    assert not laptop.directory.exists()
    assert laptop.calls() == []


def test_role_with_keys_from_five_servers_writes_nothing(tmp_path):
    laptop = Laptop(tmp_path)
    five = {host: key for host, key in laptop.host_keys.items() if host != "web"}
    result = laptop.apply_role(diagnosis_client_host_keys=five)
    assert result.returncode != 0
    assert "No host key came from web." in result.stdout + result.stderr
    assert not laptop.directory.exists()
