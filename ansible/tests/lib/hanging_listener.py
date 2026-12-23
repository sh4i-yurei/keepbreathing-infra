"""A listener that accepts every connection and never answers, for the backup drivers.

It listens on 127.0.0.1 and keeps each accepted connection open, so a client such as restic waits
until its own unit's time limit. It writes its port to READY once it listens, and creates HELD each
time it accepts a connection.

Usage: python3 hanging_listener.py PORT READY HELD   (PORT 0 picks a free port)
"""

import pathlib
import socket
import sys


def main():
    port, ready, held = sys.argv[1:]
    server = socket.create_server(("127.0.0.1", int(port)))
    pathlib.Path(ready).write_text(str(server.getsockname()[1]))
    connections = []
    while True:
        connection, _ = server.accept()
        # The list keeps each socket referenced, so none is closed by garbage collection.
        connections.append(connection)
        pathlib.Path(held).touch()


if __name__ == "__main__":
    main()
