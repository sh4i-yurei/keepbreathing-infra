#!/usr/bin/env bash
# Keep each cursor-to-read window to one run of this user's podman.
journal_cursor() { journalctl --no-pager -n 1 --show-cursor -o cat | sed -n 's/^-- cursor: //p'; }
journal_read() { journalctl --no-pager -o cat >"$3"; }
