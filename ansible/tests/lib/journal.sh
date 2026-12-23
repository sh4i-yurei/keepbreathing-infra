#!/usr/bin/env bash
# Sync waits for journald to store stream messages before reading. A process can exit
# before journald records its unit metadata, so filter by uid and podman instead.
# Keep each cursor-to-read window to one run of this user's podman.
journal_cursor() { journalctl --no-pager -n 1 --show-cursor -o cat | sed -n 's/^-- cursor: //p'; }
journal_read() {
  journalctl --sync || return
  journalctl --no-pager -o cat --after-cursor="$1" "_UID=$2" SYSLOG_IDENTIFIER=podman >"$3"
}
