#!/usr/bin/env bash
set -euo pipefail

if [[ $(printenv RUNNER_ENVIRONMENT 2>/dev/null) != github-hosted ]] || (( EUID != 0 )); then
  printf 'lib_waits driver: requires a root GitHub-hosted runner\n' >&2
  exit 2
fi

source tests/lib/journal.sh
source tests/lib/unmount.sh

work=$(mktemp -d)
chmod 0755 "$work"
journald_pid=$(systemctl show --property=MainPID --value systemd-journald.service)
if [[ ! $journald_pid =~ ^[0-9]+$ ]] || (( journald_pid < 2 )); then
  printf 'lib_waits driver: setup: journald has no main pid\n' >&2
  exit 2
fi

driver_cleanup() {
  kill -CONT "$journald_pid" 2>/dev/null || true
  rm -rf "$work" || true
}
trap driver_cleanup EXIT

case_writer= case_reader= case_holder= case_mount= case_submount= case_fifo_open=
case_label= case_dir=
case_cleanup() {
  kill -CONT "$journald_pid" 2>/dev/null || true
  if [[ -n $case_reader ]]; then kill "$case_reader" 2>/dev/null || true; wait "$case_reader" 2>/dev/null || true; fi
  if [[ -n $case_writer ]]; then kill "$case_writer" 2>/dev/null || true; wait "$case_writer" 2>/dev/null || true; fi
  if [[ -n $case_holder ]]; then kill "$case_holder" 2>/dev/null || true; wait "$case_holder" 2>/dev/null || true; fi
  if [[ -n $case_fifo_open ]]; then exec 4>&- || true; fi
  if [[ -n $case_submount ]] && mountpoint -q "$case_submount"; then umount "$case_submount" 2>/dev/null || true; fi
  if [[ -n $case_mount ]] && mountpoint -q "$case_mount"; then umount "$case_mount" 2>/dev/null || true; fi
}
case_fail() { printf 'FAIL %s: %s\n' "$case_label" "$*" >&2; return 1; }
case_setup() { "$@" || case_fail "setup: $*"; }
case_begin() {
  case_writer= case_reader= case_holder= case_mount= case_submount= case_fifo_open=
  case_dir="$work/$case_label"
  case_setup mkdir -m 0755 "$case_dir"
}
case_token() { printf 'lib-waits-%s-%s-%s' "$case_label" "$BASHPID" "$RANDOM"; }
case_nobody_uid() { id -u nobody; }
case_log_nobody() { runuser -u nobody -- logger -t "$1" "$2"; }
case_sync() { journalctl --sync; }
case_contains() { grep -Fxq "$2" "$1"; }

case_J_a() {
  trap case_cleanup EXIT
  case_begin
  local uid ready line cursor out attempt
  uid=$(case_nobody_uid)
  ready=$(case_token)
  line=$(case_token)
  out="$case_dir/out"
  case_setup mkfifo -m 0644 "$case_dir/fifo"
  runuser -u nobody -- systemd-cat -t podman cat "$case_dir/fifo" &
  case_writer=$!
  exec 4>"$case_dir/fifo" || case_fail 'setup: fifo writer could not open'
  case_fifo_open=1
  printf '%s\n' "$ready" >&4
  for ((attempt=0; attempt<50; attempt++)); do
    if journalctl --no-pager -o cat "_UID=$uid" SYSLOG_IDENTIFIER=podman "MESSAGE=$ready" | grep -Fxq "$ready"; then break; fi
    sleep 0.1
  done
  (( attempt < 50 )) || case_fail 'setup: ready line did not reach the journal'
  case_setup case_sync
  cursor=$(journal_cursor)
  [[ -n $cursor ]] || case_fail 'setup: no journal cursor'
  case_setup kill -STOP "$journald_pid"
  printf '%s\n' "$line" >&4
  timeout 20 bash -c 'source tests/lib/journal.sh; journal_read "$1" "$2" "$3"' _ "$cursor" "$uid" "$out" &
  case_reader=$!
  sleep 1
  kill -0 "$case_reader" 2>/dev/null || case_fail 'read returned while journald was stopped'
  case_setup kill -CONT "$journald_pid"
  wait "$case_reader" || case_fail 'read failed after journald resumed'
  case_reader=
  case_contains "$out" "$line" || case_fail 'synced read did not contain the test line'
}
case_J_b() {
  trap case_cleanup EXIT
  case_begin
  local uid cursor line out export_file
  uid=$(case_nobody_uid)
  line=$(case_token)
  out="$case_dir/out"
  export_file="$case_dir/entry"
  cursor=$(journal_cursor)
  [[ -n $cursor ]] || case_fail 'setup: no journal cursor'
  case_setup case_log_nobody podman "$line"
  case_setup case_sync
  case_setup journalctl --no-pager -o export "--after-cursor=$cursor" "_UID=$uid" SYSLOG_IDENTIFIER=podman "MESSAGE=$line" >"$export_file"
  [[ $(grep -c '^__CURSOR=' "$export_file") == 1 ]] || case_fail 'setup: control did not select exactly one stored entry'
  ! grep -q '^_SYSTEMD_USER_UNIT=' "$export_file" || case_fail 'control entry unexpectedly has a user-unit field'
  journal_read "$cursor" "$uid" "$out" || case_fail 'read failed'
  case_contains "$out" "$line" || case_fail 'read missed a stored line without a user-unit field'
}
case_J_c1() {
  trap case_cleanup EXIT
  case_begin
  local uid before after cursor out
  uid=$(case_nobody_uid)
  before=$(case_token)
  after=$(case_token)
  out="$case_dir/out"
  case_setup case_log_nobody podman "$before"
  case_setup case_sync
  cursor=$(journal_cursor)
  [[ -n $cursor ]] || case_fail 'setup: no journal cursor'
  case_setup case_log_nobody podman "$after"
  case_setup case_sync
  journal_read "$cursor" "$uid" "$out" || case_fail 'read failed'
  case_contains "$out" "$after" || case_fail 'read missed the line after the cursor'
  ! case_contains "$out" "$before" || case_fail 'read included the line before the cursor'
}
case_J_c2() {
  trap case_cleanup EXIT
  case_begin
  local uid root_line nobody_line cursor out
  uid=$(case_nobody_uid)
  root_line=$(case_token)
  nobody_line=$(case_token)
  out="$case_dir/out"
  cursor=$(journal_cursor)
  [[ -n $cursor ]] || case_fail 'setup: no journal cursor'
  case_setup logger -t podman "$root_line"
  case_setup case_log_nobody podman "$nobody_line"
  case_setup case_sync
  journal_read "$cursor" "$uid" "$out" || case_fail 'read failed'
  case_contains "$out" "$nobody_line" || case_fail 'read missed the nobody line'
  ! case_contains "$out" "$root_line" || case_fail 'read included the root line'
}
case_J_c3() {
  trap case_cleanup EXIT
  case_begin
  local uid other_line podman_line cursor out
  uid=$(case_nobody_uid)
  other_line=$(case_token)
  podman_line=$(case_token)
  out="$case_dir/out"
  cursor=$(journal_cursor)
  [[ -n $cursor ]] || case_fail 'setup: no journal cursor'
  case_setup case_log_nobody other "$other_line"
  case_setup case_log_nobody podman "$podman_line"
  case_setup case_sync
  journal_read "$cursor" "$uid" "$out" || case_fail 'read failed'
  case_contains "$out" "$podman_line" || case_fail 'read missed the podman line'
  ! case_contains "$out" "$other_line" || case_fail 'read included the other identifier'
}
case_J_d() {
  trap case_cleanup EXIT
  case_begin
  local uid cursor out rc
  uid=$(case_nobody_uid)
  cursor=$(journal_cursor)
  [[ -n $cursor ]] || case_fail 'setup: no journal cursor'
  out="$case_dir/out"
  journalctl() {
    if [[ $1 == --sync ]]; then return 3; fi
    command journalctl "$@"
  }
  if journal_read "$cursor" "$uid" "$out"; then
    case_fail 'sync failure was accepted inside an if'
  else
    rc=$?
    [[ $rc == 3 ]] || case_fail "sync failure returned $rc instead of 3"
  fi
}
case_mount_tmpfs() {
  case_mount="$case_dir/point"
  case_setup mkdir "$case_mount"
  case_setup mount -t tmpfs tmpfs "$case_mount"
}
case_wait_holder_cwd() {
  local attempt
  for ((attempt=0; attempt<50; attempt++)); do
    if [[ $(readlink "/proc/$case_holder/cwd" 2>/dev/null) == "$case_mount" ]]; then return 0; fi
    sleep 0.1
  done
  case_fail 'setup: holder never entered the mount'
}
case_U_a() {
  trap case_cleanup EXIT
  case_begin
  case_mount_tmpfs
  bash -c 'cd "$1" && exec sleep 1.5' _ "$case_mount" &
  case_holder=$!
  case_wait_holder_cwd
  unmount_wait "$case_mount" 2>"$case_dir/stderr" || case_fail 'bounded unmount did not wait for a brief cwd holder'
  ! mountpoint -q "$case_mount" || case_fail 'point remained mounted'
  grep -q 'try 1 failed' "$case_dir/stderr" || case_fail 'first failed try was not printed'
  grep -q "holder pid=$case_holder .*via=cwd" "$case_dir/stderr" || case_fail 'cwd holder was not named'
}
case_U_b() {
  trap case_cleanup EXIT
  case_begin
  case_mount_tmpfs
  bash -c 'cd "$1" && exec sleep 600' _ "$case_mount" &
  case_holder=$!
  case_wait_holder_cwd
  local start=$SECONDS
  if unmount_wait "$case_mount" 2>"$case_dir/stderr"; then case_fail 'unmount succeeded with a persistent holder'; fi
  (( SECONDS - start < 30 )) || case_fail 'holder report exceeded the time bound'
  mountpoint -q "$case_mount" || case_fail 'point was unmounted despite a persistent holder'
  grep -q 'try 50 failed' "$case_dir/stderr" || case_fail 'last failed try was not printed'
  grep -q 'still mounted after 50 tries' "$case_dir/stderr" || case_fail 'final failure was not printed'
  grep -q "holder pid=$case_holder comm=sleep via=cwd" "$case_dir/stderr" || case_fail 'persistent cwd holder was not named'
  (( SECONDS - start >= 9 )) || case_fail 'unmount did not wait between tries'
}
case_U_c() {
  trap case_cleanup EXIT
  case_begin
  case_mount_tmpfs
  unmount_wait "$case_mount" 2>"$case_dir/stderr" || case_fail 'unheld mount did not unmount'
  ! mountpoint -q "$case_mount" || case_fail 'point remained mounted'
  [[ ! -s "$case_dir/stderr" ]] || case_fail 'first-try success printed an error'
}
case_U_d() {
  trap case_cleanup EXIT
  case_begin
  case_mount_tmpfs
  case_submount="$case_mount/sub"
  case_setup mkdir "$case_submount"
  case_setup mount -t tmpfs tmpfs "$case_submount"
  if unmount_wait "$case_mount" 2>"$case_dir/stderr"; then case_fail 'parent unmounted with a submount'; fi
  grep -Fq "$case_submount" "$case_dir/stderr" || case_fail 'holder report omitted the submount'
}
case_U_e() {
  trap case_cleanup EXIT
  case_begin
  case_mount_tmpfs
  case_setup touch "$case_mount/file"
  bash -c 'exec 3<"$1/file"; cd /; exec sleep 1.5' _ "$case_mount" &
  case_holder=$!
  local attempt
  for ((attempt=0; attempt<50; attempt++)); do
    if [[ $(readlink "/proc/$case_holder/fd/3" 2>/dev/null) == "$case_mount/file" ]]; then break; fi
    sleep 0.1
  done
  (( attempt < 50 )) || case_fail 'setup: fd holder never opened the file'
  unmount_wait "$case_mount" 2>"$case_dir/stderr" || case_fail 'bounded unmount did not wait for a brief fd holder'
  ! mountpoint -q "$case_mount" || case_fail 'point remained mounted'
  grep -q "holder pid=$case_holder .*via=fd" "$case_dir/stderr" || case_fail 'fd holder was not named'
}

failures=0
for case_name in J_a J_b J_c1 J_c2 J_c3 J_d U_a U_b U_c U_d U_e; do
  case_label=$(tr _ - <<<"$case_name")
  set +e
  ( set -e; "case_$case_name" )
  rc=$?
  set -e
  kill -CONT "$journald_pid" 2>/dev/null || true
  if (( rc == 0 )); then
    printf 'PASS %s\n' "$case_label"
  else
    failures=$((failures + 1))
  fi
done
if (( failures == 0 )); then
  printf 'lib_waits driver: all cases passed\n'
else
  printf 'lib_waits driver: %d cases failed\n' "$failures" >&2
  exit 1
fi
