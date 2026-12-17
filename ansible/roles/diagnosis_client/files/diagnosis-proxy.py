#!/usr/bin/python3 -I
"""Open the diagnosis account's ssh connection to one host and port, then relay it.

ssh runs this as its ProxyCommand with the host and port, and talks to the far sshd over this
program's stdin and stdout. Inside the agent sandbox (SANDBOX_RUNTIME=1) a direct connection
is blocked, so this asks the sandbox's HTTP proxy for a CONNECT tunnel, with the user and
token that ALL_PROXY carries. Outside it, this connects straight to the host.

Inside the sandbox it never falls back to a direct connection: a missing or unusable
ALL_PROXY is an error. The proxy's token never appears in an argument, an output or an error.
"""

import base64
import ipaddress
import os
import re
import selectors
import socket
import sys
from urllib.parse import unquote, urlsplit

USAGE = "usage: diagnosis-proxy HOST PORT"
HOST = re.compile(r"[A-Za-z0-9][A-Za-z0-9.-]*")
PORT = re.compile(r"[1-9][0-9]{0,4}")
CHUNK = 65536


class Refused(Exception):
    """A connection this program will not make, or a proxy answer it will not use."""


def proxy_settings(value):
    """The host, port, user and token of an HTTP proxy on a loopback address."""
    if not value:
        raise Refused("SANDBOX_RUNTIME is 1 but ALL_PROXY is not set")
    parts = urlsplit(value)
    try:
        port = parts.port
    except ValueError:
        raise Refused("ALL_PROXY's port is not a number") from None
    if parts.scheme != "http":
        raise Refused("ALL_PROXY is not an http:// proxy")
    host = parts.hostname
    if host == "localhost":
        loopback = True
    else:
        try:
            loopback = ipaddress.ip_address(host).is_loopback
        except ValueError:
            loopback = False
    if not loopback or port is None:
        raise Refused("ALL_PROXY is not a loopback proxy with a port")
    if parts.username is None or parts.password is None:
        raise Refused("ALL_PROXY carries no user and token")
    return host, port, unquote(parts.username), unquote(parts.password)


def read_head(connection):
    """The proxy's answer up to the blank line that ends its headers, byte by byte."""
    head = b""
    while not head.endswith(b"\r\n\r\n"):
        byte = connection.recv(1)
        if not byte:
            raise Refused("the proxy closed the connection before answering")
        head += byte
    return head


def open_tunnel(host, port, settings):
    """A socket that the proxy has joined to host:port, or Refused with its status line."""
    proxy_host, proxy_port, user, token = settings
    connection = socket.create_connection((proxy_host, proxy_port))
    target = f"{host}:{port}"
    credential = base64.b64encode(f"{user}:{token}".encode()).decode()
    connection.sendall(
        f"CONNECT {target} HTTP/1.1\r\n"
        f"Host: {target}\r\n"
        f"Proxy-Authorization: Basic {credential}\r\n"
        "\r\n".encode()
    )
    try:
        status = read_head(connection).split(b"\r\n", 1)[0].decode("latin-1")
    except Refused:
        connection.close()
        raise
    if status.split(" ")[1:2] != ["200"]:
        connection.close()
        raise Refused(f"the proxy refused {target}: {status}")
    return connection


def relay(connection, stdin, stdout):
    """Copy stdin to the connection and the connection to stdout until the far end closes."""
    selector = selectors.DefaultSelector()
    selector.register(connection, selectors.EVENT_READ)
    selector.register(stdin, selectors.EVENT_READ)
    try:
        while True:
            for key, _ in selector.select():
                if key.fileobj is connection:
                    data = connection.recv(CHUNK)
                    if not data:
                        return
                    stdout.write(data)
                    stdout.flush()
                else:
                    data = os.read(stdin, CHUNK)
                    if not data:
                        selector.unregister(stdin)
                        connection.shutdown(socket.SHUT_WR)
                    else:
                        connection.sendall(data)
    finally:
        selector.close()
        connection.close()


def main(argv, environ, stdin, stdout, stderr):
    if (
        len(argv) != 3
        or not HOST.fullmatch(argv[1])
        or not PORT.fullmatch(argv[2])
        or int(argv[2]) > 65535
    ):
        print(USAGE, file=stderr)
        return 2
    host, port = argv[1], int(argv[2])
    try:
        if environ.get("SANDBOX_RUNTIME") == "1":
            settings = proxy_settings(environ.get("ALL_PROXY"))
            connection = open_tunnel(host, port, settings)
        else:
            connection = socket.create_connection((host, port))
        relay(connection, stdin, stdout)
    except (Refused, OSError) as error:
        print(f"diagnosis proxy: {error}", file=stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(
        main(sys.argv, os.environ, sys.stdin.fileno(), sys.stdout.buffer, sys.stderr)
    )
