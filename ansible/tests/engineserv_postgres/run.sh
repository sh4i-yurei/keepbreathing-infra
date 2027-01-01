#!/usr/bin/env bash
set -euo pipefail

source tests/lib/undo.sh
source tests/lib/runner.sh

fail() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
if id -u pgtest >/dev/null 2>&1; then fail 'pgtest already exists'; fi
if id -u pgcheck >/dev/null 2>&1; then fail 'pgcheck already exists'; fi
if [[ -e /srv/pgtest-data || -L /srv/pgtest-data ]]; then fail '/srv/pgtest-data already exists'; fi
if [[ -e /run/openbao-files || -L /run/openbao-files ]]; then fail '/run/openbao-files already exists'; fi
if [[ -n $(ss -ltnH 'sport = :8470') ]]; then fail 'port 8470 already has a listener'; fi
writer=/usr/local/libexec/backup-success
for path in /etc/systemd/system/jev-purge.service /etc/systemd/system/jev-purge.timer "$writer"; do
  if [[ -e $path || -L $path ]]; then fail "$path already exists"; fi
done

work=$(mktemp -d -t engineserv-postgres.XXXXXXXX)
chmod 0755 "$work"
created_account=false
created_data=false
mounted_data=false
listener_pid=
held_pid=
undo_add 'remove EngineServ PostgreSQL work' undo_work
undo_work() { rm -rf -- "$work"; }
undo_add 'remove EngineServ PostgreSQL data mount folder' undo_data
undo_data() { if $created_data; then rmdir /srv/pgtest-data; fi; }
undo_add 'unmount EngineServ PostgreSQL tmpfs' undo_mount
undo_mount() { if $mounted_data && mountpoint -q /srv/pgtest-data; then umount /srv/pgtest-data; fi; }
undo_add 'remove driver-created EngineServ account' undo_account
undo_account() {
  if $created_account && id -u pgtest >/dev/null 2>&1; then
    runner_undo_account pgtest >"$work/account-cleanup.log" 2>&1 || {
      cat "$work/account-cleanup.log" >&2; return 1;
    }
  fi
}
undo_add 'stop driver-created listener' undo_listener
undo_listener() { if [[ -n $listener_pid ]]; then kill "$listener_pid" 2>/dev/null || true; wait "$listener_pid" 2>/dev/null || true; fi; }
undo_add 'stop driver-created held connection' undo_held
undo_held() { if [[ -n $held_pid ]]; then kill "$held_pid" 2>/dev/null || true; wait "$held_pid" 2>/dev/null || true; fi; }
undo_add 'remove driver-created Jev secret files' undo_jev_files
undo_jev_files() { if [[ -d /run/openbao-files ]]; then rm -rf /run/openbao-files; fi; }
created_libexec=false
undo_add 'remove driver-created purge units and success writer' undo_purge
undo_purge() {
  local unit=/etc/systemd/system/jev-purge
  if [[ -e $unit.timer ]]; then systemctl disable --now jev-purge.timer >/dev/null 2>&1; fi
  if [[ -e $unit.service ]]; then systemctl stop jev-purge.service; fi
  rm -rf -- "$unit.service" "$unit.timer" "$unit.service.d" /var/lib/systemd/timers/stamp-jev-purge.timer
  rm -f -- "$writer"
  if $created_libexec; then rmdir /usr/local/libexec; fi
  systemctl daemon-reload
  systemctl reset-failed jev-purge.service >/dev/null 2>&1 || true
}
undo_install
runner_save_environment

image=docker.io/pgvector/pgvector@sha256:4bdc16048580b56345bca441bffe8d9b45dd2f5d76963808c853df1661df6e00
mkdir "$work/bin"
ln -s "$(pwd)/tests/lib/fake-tailscale" "$work/bin/tailscale"
export FAKE_TAILSCALE_BIN="$work/bin" FAKE_TAILSCALE_STATUS="$work/status.json" FAKE_TAILSCALE_CALLS="$work/calls" FAKE_TAILSCALE_STATIC=0
printf '{}\n' >"$FAKE_TAILSCALE_STATUS"
vars_file=$work/vars.json
pass_dir=$work/pass
mkdir "$pass_dir"
chmod 0700 "$pass_dir"
printf '{}\n' >"$vars_file"
: >"$pass_dir/.pgpass"
chmod 0600 "$vars_file" "$pass_dir/.pgpass"
engine_logins=(engine_migrate engine_runtime engine_inbox engine_backup)
retired_engine='{"engineserv_retired_databases":["engine"],"engineserv_retired_logins":["engine_migrate","engine_runtime","engine_inbox","engine_backup"]}'
retired_logins_only='{"engineserv_retired_logins":["engine_migrate","engine_runtime","engine_inbox","engine_backup"]}'
retired_keepme='{"engineserv_retired_databases":["keepme"],"engineserv_retired_logins":["keepme_owner"]}'
drop_databases='engineserv_drop_retired_databases=true'

play() {
  local file=$1 log=$2 account
  shift 2
  account=${1:-pgtest}
  if (( $# > 0 )); then shift; fi
  play_logs+=("$log")
  ansible-playbook -v -i localhost, "tests/engineserv_postgres/$file.yml" \
    -e "@$vars_file" -e "engineserv_container_user=$account" \
    -e engineserv_data_mount_point=/srv/pgtest-data "$@" >"$log" 2>&1
}
play_logs=()
as_user() {
  (
    cd /home/pgtest
    HOME=/home/pgtest USER=pgtest LOGNAME=pgtest \
      XDG_RUNTIME_DIR="/run/user/$(id -u pgtest)" \
      XDG_CONFIG_HOME=/home/pgtest/.config runuser -u pgtest -- "$@"
  )
}
psql_local() {
  as_user podman exec -i -u postgres engineserv-postgres psql -X -A -t -v ON_ERROR_STOP=1 "$@"
}
# Run one SQL text as the container's superuser; extra arguments go to psql.
sql() {
  local text=$1
  shift
  printf '%s\n' "$text" | psql_local "$@"
}
psql_tcp() {
  local account=$1 database=$2 password_file=${3:-.pgpass}
  as_user podman run --rm --pod engineserv \
    --volume "$pass_dir:/pass:ro,Z" --env "PGPASSFILE=/pass/$password_file" \
    "$image" psql -X -A -t -w -h 127.0.0.1 -p 5432 -U "$account" -d "$database" -c 'select 1'
}
# Show the end of the log when the expected text is missing, so a CI failure says what was printed.
missing_failure() {
  local log=$1 expected=$2
  printf 'missing failure: %s\n--- last 40 lines of %s ---\n' "$expected" "$log" >&2
  if [[ -f $log ]]; then tail -n 40 -- "$log" >&2; else printf '(no such file)\n' >&2; fi
  fail "missing failure: $expected"
}
# Ansible prints a task's stderr as JSON, so a double quote in it appears as \" in the log;
# expected text that spans a quote is matched without the quote.
expect_failure() {
  local log=$1 expected=$2
  if [[ ! -f $log ]] || ! grep -Fq -- "$expected" "$log"; then missing_failure "$log" "$expected"; fi
}
expect_full_failure() {
  local log=$1 expected=$2
  if [[ ! -f $log ]] || ! grep -Fxq -- "$expected" "$log"; then missing_failure "$log" "$expected"; fi
}
expect_recap() {
  grep -Eq "localhost[[:space:]]+:.*$2" "$1" || fail "$3"
}
database_exists() { [[ $(sql "SELECT count(*) FROM pg_database WHERE datname = '$1';") == 1 ]]; }
login_exists() { [[ $(sql "SELECT count(*) FROM pg_roles WHERE rolname = '$1';") == 1 ]]; }
engine_hba_rows() { sql "SELECT count(*) FROM pg_hba_file_rules WHERE database::text LIKE '%engine%';"; }
# The state the engine left behind: its database, its four logins, a row, the vector
# extension and the old access line, beside a decoy database that must survive.
build_old_state() {
  sql "CREATE ROLE engine_migrate LOGIN; CREATE ROLE engine_runtime LOGIN; CREATE ROLE engine_inbox LOGIN; CREATE ROLE engine_backup LOGIN;
CREATE DATABASE engine OWNER engine_migrate;
REVOKE CONNECT ON DATABASE engine FROM PUBLIC;
GRANT CONNECT ON DATABASE engine TO engine_runtime, engine_inbox, engine_backup;" >"$work/old-state.log"
  sql 'CREATE EXTENSION vector; CREATE TABLE driver_row (id integer); INSERT INTO driver_row VALUES (7);' -d engine >>"$work/old-state.log"
  printf 'host engine engine_migrate,engine_runtime,engine_inbox,engine_backup 127.0.0.1/32 scram-sha-256\n' \
    | as_user tee -a /home/pgtest/.config/engineserv/pg_hba.conf >/dev/null
}
build_decoy() {
  sql 'CREATE ROLE keepme_owner LOGIN; CREATE DATABASE keepme OWNER keepme_owner;' >"$work/decoy.log"
  sql 'CREATE TABLE keepme_row (id integer); INSERT INTO keepme_row VALUES (11);' -d keepme >>"$work/decoy.log"
}
expect_decoy() {
  database_exists keepme || fail "$1: the decoy database keepme was dropped"
  login_exists keepme_owner || fail "$1: the decoy login keepme_owner was dropped"
  [[ $(sql 'SELECT id FROM keepme_row;' -d keepme) == 11 ]] || fail "$1: the decoy row is gone"
}
expect_old_state() {
  database_exists engine || fail "$1: database engine is gone"
  for name in "${engine_logins[@]}"; do login_exists "$name" || fail "$1: login $name is gone"; done
  [[ $(sql 'SELECT id FROM driver_row;' -d engine) == 7 ]] || fail "$1: the row in engine is gone"
}

# The first refusal is before tmpfs exists. The role must not make a data folder on /srv.
created_account=true
play account "$work/account.log" pgtest || fail 'account setup failed'
chown pgtest:pgtest "$pass_dir" "$pass_dir/.pgpass"
mkdir /srv/pgtest-data
created_data=true
if play role "$work/unmounted.log" pgtest; then fail 'unmounted data folder was accepted'; fi
expect_failure "$work/unmounted.log" "engineserv: /srv/pgtest-data is not a mount; PostgreSQL's data stays on the data disk"
[[ ! -e /srv/pgtest-data/postgres ]] || fail 'data folder was made before mount'
printf 'PASS 12 unmounted data folder refused\n'

mount -t tmpfs -o size=768m tmpfs /srv/pgtest-data
mounted_data=true
play role "$work/check-fresh.log" pgcheck --check || fail 'fresh check-mode rehearsal failed'
python3 - "$work/check-fresh.log" <<'PY' || fail 'fresh check-mode messages differ'
import pathlib, re, sys
output = pathlib.Path(sys.argv[1]).read_text()
actual = re.findall(r'"msg": "(Would [^"\n]+)"', output)
expected = [
    'Would make /srv/pgtest-data/postgres',
    *[f'Would make /home/pgcheck/{folder}' for folder in ('.config', '.config/containers', '.config/containers/systemd', '.config/engineserv')],
    'Would write /home/pgcheck/.config/engineserv/pg_hba.conf',
    "Would create pgcheck's Podman secret engineserv-postgres-superuser",
    'Would write /home/pgcheck/.config/containers/systemd/engineserv.pod',
    'Would write /home/pgcheck/.config/containers/systemd/engineserv-postgres.container',
    "Would download docker.io/pgvector/pgvector@sha256:4bdc16048580b56345bca441bffe8d9b45dd2f5d76963808c853df1661df6e00 into pgcheck's storage",
    'Would start engineserv-pod.service',
]
assert actual == expected, (actual, expected)
assert re.search(r'localhost\s+:.*failed=0', output)
PY
if id pgcheck >/dev/null 2>&1 || [[ -e /home/pgcheck || -e /srv/pgtest-data/postgres || -e $FAKE_TAILSCALE_CALLS ]]; then fail 'fresh check mode changed the runner'; fi
printf 'PASS 11 fresh account rehearsal\n'

mkdir /srv/pgtest-data/postgres
printf stray >/srv/pgtest-data/postgres/stray
if play role "$work/stray.log" pgtest; then fail 'stray folder was accepted'; fi
expect_failure "$work/stray.log" 'holds files but no PostgreSQL cluster; PostgreSQL initialises only an empty folder'
[[ -f /srv/pgtest-data/postgres/stray ]] || fail 'stray file was changed'
[[ ! -e /home/pgtest/.config/containers/systemd/engineserv-postgres.container ]] || fail 'Quadlet was made before stray refusal'
[[ ! -e /home/pgtest/.config/containers/systemd/engineserv.pod ]] || fail 'Quadlet was made before stray refusal'
if as_user podman container exists engineserv-postgres; then
  fail 'container was made before stray refusal'
else
  [[ $? == 1 ]] || fail 'container existence check failed'
fi
rm /srv/pgtest-data/postgres/stray
printf 'PASS 13 stray data folder refused\n'

# A fresh cluster with empty retired lists holds no engine database, no engine login and one access rule.
play role "$work/initial.log" pgtest || fail 'first PostgreSQL role run failed'
[[ $(cat /srv/pgtest-data/postgres/18/docker/PG_VERSION) == 18 ]] || fail 'PostgreSQL version marker differs'
[[ $(stat -c %a /srv/pgtest-data/postgres) == 700 ]] || fail 'data folder mode differs'
[[ -z $(find /srv/pgtest-data/postgres ! -user pgtest -print -quit) ]] || fail 'cluster owner differs'
[[ $(stat -c '%U:%G:%a' /home/pgtest/.config/engineserv/pg_hba.conf) == pgtest:pgtest:600 ]] || fail 'pg_hba.conf ownership or mode differs'
[[ $(stat -c %a /home/pgtest/.config/engineserv) == 700 ]] || fail 'private config folder mode differs'
[[ $(as_user systemctl --user is-active engineserv-pod.service) == active ]] || fail 'pod is not active'
[[ $(sql "SELECT string_agg(datname, ',' ORDER BY datname) FROM pg_database;") == postgres,template0,template1 ]] || fail 'a fresh cluster holds an extra database'
[[ $(sql "SELECT string_agg(rolname, ',' ORDER BY rolname) FROM pg_roles WHERE rolname !~ '^pg_';") == postgres ]] || fail 'a fresh cluster holds an extra login'
[[ $(cat /home/pgtest/.config/engineserv/pg_hba.conf) == $'# Managed by Ansible (roles/engineserv). Edits here are overwritten.\nlocal all postgres peer' ]] || fail 'pg_hba.conf is not the header and the local postgres rule'
[[ $(sql "SELECT count(*) FROM pg_hba_file_rules;") == 1 ]] || fail 'pg_hba_file_rules does not hold exactly one row'
[[ $(sql "SELECT type || '|' || array_to_string(database, ',') || '|' || array_to_string(user_name, ',') FROM pg_hba_file_rules;") == 'local|all|postgres' ]] || fail 'the one access rule is not local, all, postgres'
[[ ! -e $FAKE_TAILSCALE_CALLS ]] || fail 'the role called Tailscale with no forward to turn off'
printf 'PASS 14 first PostgreSQL run\n'

for account in nobody postgres; do
  if psql_tcp "$account" postgres >"$work/$account-refused.log" 2>&1; then fail "$account logged in over TCP"; fi
  expect_full_failure "$work/$account-refused.log" "psql: error: connection to server at \"127.0.0.1\", port 5432 failed: FATAL:  no pg_hba.conf entry for host \"127.0.0.1\", user \"$account\", database \"postgres\", no encryption"
done
sql "CREATE ROLE intruder LOGIN PASSWORD 'throwaway-intruder';" >"$work/intruder-create.log"
if psql_tcp intruder postgres >"$work/intruder-refused.log" 2>&1; then fail 'intruder logged in over TCP'; fi
expect_full_failure "$work/intruder-refused.log" 'psql: error: connection to server at "127.0.0.1", port 5432 failed: FATAL:  no pg_hba.conf entry for host "127.0.0.1", user "intruder", database "postgres", no encryption'
sql 'DROP ROLE intruder;' >"$work/intruder-drop.log"
printf 'PASS 15 TCP logins refused\n'

play role "$work/check-existing.log" pgtest --check || fail 'existing check-mode run failed'
if grep -Fq '"msg": "Would ' "$work/check-existing.log"; then fail 'existing check mode predicted change'; fi
expect_recap "$work/check-existing.log" 'changed=0.*failed=0' 'existing check mode changed'
printf 'PASS 17 existing account rehearsal\n'

sql 'CREATE TABLE driver_row (id integer); INSERT INTO driver_row VALUES (7);' -d postgres >"$work/table.log"
marker_before=$(stat -c %Y /srv/pgtest-data/postgres/18/docker/PG_VERSION)
stop_start=$(date +%s)
as_user systemctl --user stop engineserv-pod.service
(( $(date +%s) - stop_start <= 60 )) || fail 'PostgreSQL exceeded its stop timeout'
as_user journalctl --user -u engineserv-postgres.service --no-pager -n 30 >"$work/shutdown.log"
grep -Fq 'database system is shut down' "$work/shutdown.log" || fail 'PostgreSQL did not shut down cleanly'
as_user podman create --name engineserv-postgres "$image" >"$work/stale-id"
play role "$work/stale.log" pgtest || fail 'stale container replacement failed'
expect_recap "$work/stale.log" 'changed=[1-9][0-9]*.*failed=0' 'stale container replacement reported no change'
[[ $(sql 'SELECT id FROM driver_row;' -d postgres) == 7 ]] || fail 'row did not survive restart'
[[ $(stat -c %Y /srv/pgtest-data/postgres/18/docker/PG_VERSION) == "$marker_before" ]] || fail 'cluster was reinitialised'
container_pod_id=$(as_user podman container inspect -f '{{.Pod}}' engineserv-postgres) || fail 'replacement container left the pod'
pod_id=$(as_user podman pod inspect -f '{{.ID}}' engineserv) || fail 'replacement container left the pod'
[[ -n $container_pod_id && -n $pod_id && $container_pod_id == "$pod_id" ]] || fail 'replacement container left the pod'
printf 'PASS 18 stale container replacement\n'

active_before=$(as_user systemctl --user show -p ActiveEnterTimestamp --value engineserv-pod.service)
play role "$work/third.log" pgtest || fail 'third role run failed'
expect_recap "$work/third.log" 'changed=0.*failed=0' 'third role run changed'
[[ $(as_user systemctl --user show -p ActiveEnterTimestamp --value engineserv-pod.service) == "$active_before" ]] || fail 'pod restarted on third run'
printf 'PASS 19 idempotent third run\n'

pod_address=$(as_user podman exec engineserv-postgres cat /proc/net/fib_trie | python3 -c 'import re,sys; text=sys.stdin.read(); addresses=re.findall(r"\|-- (\d+\.\d+\.\d+\.\d+)\n\s*/32 host LOCAL",text); print(next(a for a in addresses if not a.startswith("127.")))')
if as_user podman run --rm --pod engineserv "$image" psql -X -A -t -w -h "$pod_address" -p 5432 -U postgres -d postgres -c 'select 1' >"$work/nonloopback.log" 2>&1; then fail 'pod non-loopback address accepted PostgreSQL'; fi
expect_failure "$work/nonloopback.log" "connection to server at \"$pod_address\", port 5432 failed: Connection refused"
printf 'PASS 22 pod non-loopback address refused\n'

primary_ip=$(ip -4 -o route get 192.0.2.1 | sed -n 's/.* src \([^ ]*\).*/\1/p')
python3 -m http.server 5432 --bind "$primary_ip" >"$work/listener.log" 2>&1 &
listener_pid=$!
sleep 1
if play listeners-verify "$work/bad-listener.log" pgtest; then fail 'unexpected listener was accepted'; fi
expect_failure "$work/bad-listener.log" "engineserv: these listeners on port 5432 are not allowed: $primary_ip:5432 python3"
undo_listener
listener_pid=
play listeners-verify "$work/good-listener.log" pgtest || fail 'allowed listeners were refused'
printf 'PASS 23 foreign listener refused\n'

# A machine that still has the old forward: the port published on the machine and the serve entry.
# The driver has only the new role, so it makes that state by hand.
as_user sed -i '/^PodName=engineserv$/a PublishPort=127.0.0.1:5432:5432' /home/pgtest/.config/containers/systemd/engineserv.pod
as_user systemctl --user daemon-reload
as_user systemctl --user restart engineserv-pod.service
published() { as_user podman run --rm --network host "$image" pg_isready -t 1 -h 127.0.0.1 -p 5432 >"$work/published.log" 2>&1; }
for _ in $(seq 1 30); do
  if published; then break; fi
  sleep 1
done
published || fail 'the old published port does not answer'
printf '{"TCP":{"5432":{"TCPForward":"127.0.0.1:5432"}}}\n' >"$FAKE_TAILSCALE_STATUS"
sql 'CREATE TABLE forward_row (id integer); INSERT INTO forward_row VALUES (34);' >"$work/forward-row.log"
play role "$work/close.log" pgtest || fail 'closing the port failed'
python3 - "$FAKE_TAILSCALE_STATUS" <<'PY' || fail 'the tailnet forward is still there'
import json, pathlib, sys
assert '5432' not in json.loads(pathlib.Path(sys.argv[1]).read_text()).get('TCP', {})
PY
listening=$(ss -ltnH 'sport = :5432') || fail 'ss failed'
[[ -z $listening ]] || fail "port 5432 still has a listener: $listening"
[[ $(as_user systemctl --user is-active engineserv-pod.service) == active ]] || fail 'pod is not active after closing the port'
[[ $(sql 'SELECT id FROM forward_row;') == 34 ]] || fail 'the row did not survive closing the port'
active_before=$(as_user systemctl --user show -p ActiveEnterTimestamp --value engineserv-pod.service)
play role "$work/close-again.log" pgtest || fail 'second run after closing the port failed'
expect_recap "$work/close-again.log" 'changed=0.*failed=0' 'second run after closing the port changed'
[[ $(as_user systemctl --user show -p ActiveEnterTimestamp --value engineserv-pod.service) == "$active_before" ]] || fail 'pod restarted on the second run after closing the port'
printf 'PASS 34 old forward and published port removed\n'

# From here the cluster holds what the engine left: its database, four logins, the
# vector extension and the old access line, beside a decoy that must survive every run.
build_old_state
build_decoy
[[ $(engine_hba_rows) == 1 ]] || fail 'the old access line is not in place'

# C5: without the variable the role refuses, names the database and the dump step, and changes nothing.
if play role "$work/retired-refused.log" pgtest -e "$retired_engine"; then fail 'retired database was dropped without the variable'; fi
expect_failure "$work/retired-refused.log" 'engineserv: retired databases still exist: engine; take the final dump first, then rerun with -e engineserv_drop_retired_databases=true'
expect_old_state 'refusal'
expect_decoy 'refusal'
printf 'PASS 26 retired database refused without the variable\n'

# C13: a held connection stops the drop, and the logins stay because the database did.
as_user podman exec -u postgres engineserv-postgres psql -X -A -t -d engine -c 'SELECT pg_sleep(600)' >"$work/held.log" 2>&1 &
held_pid=$!
for _ in $(seq 1 30); do
  [[ $(sql "SELECT count(*) FROM pg_stat_activity WHERE datname = 'engine' AND query LIKE '%pg_sleep%';") == 1 ]] && break
  sleep 1
done
[[ $(sql "SELECT count(*) FROM pg_stat_activity WHERE datname = 'engine' AND query LIKE '%pg_sleep%';") == 1 ]] || fail 'the held connection did not start'
if play role "$work/held-refused.log" pgtest -e "$retired_engine" -e "$drop_databases"; then fail 'a database with a held connection was dropped'; fi
expect_failure "$work/held-refused.log" 'is being accessed by other users'
sql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'engine' AND query LIKE '%pg_sleep%';" >"$work/held-end.log"
wait "$held_pid" || true
held_pid=
expect_old_state 'held connection'
expect_decoy 'held connection'
printf 'PASS 27 held connection stops the drop\n'

# C8: check mode reports each drop and makes none.
play role "$work/check-retired.log" pgtest -e "$retired_engine" -e "$drop_databases" --check || fail 'retired check-mode run failed'
python3 - "$work/check-retired.log" <<'PY' || fail 'retired check-mode messages differ'
import pathlib, re, sys
output = pathlib.Path(sys.argv[1]).read_text()
actual = re.findall(r'"msg": "(Would drop [^"\n]+)"', output)
expected = ['Would drop database engine'] + [f'Would drop login {name}' for name in ('engine_migrate', 'engine_runtime', 'engine_inbox', 'engine_backup')]
assert actual == expected, (actual, expected)
assert re.search(r'localhost\s+:.*changed=[1-9]', output)
PY
expect_old_state 'check mode'
expect_decoy 'check mode'
printf 'PASS 28 check mode reports the drops and makes none\n'

# C6: with the variable the database and the four logins go, the decoy stays and the access line is gone.
play role "$work/retire.log" pgtest -e "$retired_engine" -e "$drop_databases" || fail 'retirement run failed'
expect_recap "$work/retire.log" 'changed=[1-9][0-9]*.*failed=0' 'retirement reported no change'
database_exists engine && fail 'database engine survived the drop'
for name in "${engine_logins[@]}"; do if login_exists "$name"; then fail "login $name survived the drop"; fi; done
expect_decoy 'retirement'
[[ $(engine_hba_rows) == 0 ]] || fail 'pg_hba_file_rules still names engine'
play postgres-verify "$work/verify-retired.log" pgtest -e "$retired_engine" || fail 'verify failed after the retirement'
play role "$work/retire-again.log" pgtest -e "$retired_engine" -e "$drop_databases" || fail 'second retirement run failed'
expect_recap "$work/retire-again.log" 'changed=0.*failed=0' 'second retirement run changed'
# A routine run after the retirement keeps the names on the list, gives no variable and finds nothing to drop.
play role "$work/retire-routine.log" pgtest -e "$retired_engine" || fail 'routine run after the retirement failed'
expect_recap "$work/retire-routine.log" 'changed=0.*failed=0' 'routine run after the retirement changed'
printf 'PASS 29 retirement drops the engine and keeps the decoy\n'

# C9: names that could touch anything else fail before the role changes anything.
hba_before=$(sha256sum /home/pgtest/.config/engineserv/pg_hba.conf)
active_before=$(as_user systemctl --user show -p ActiveEnterTimestamp --value engineserv-pod.service)
for bad in '{"engineserv_retired_databases":["postgres"]}|retired database postgres is not allowed' \
  '{"engineserv_retired_databases":["template1"]}|retired database template1 is not allowed' \
  '{"engineserv_retired_databases":["Bad-Name"]}|retired database Bad-Name is not allowed' \
  '{"engineserv_retired_logins":["postgres"]}|retired login postgres is not allowed'; do
  if play role "$work/bad-name.log" pgtest -e "${bad%%|*}" -e "$drop_databases"; then fail "${bad%%|*} was accepted"; fi
  expect_failure "$work/bad-name.log" "engineserv: ${bad##*|}"
  [[ $(sha256sum /home/pgtest/.config/engineserv/pg_hba.conf) == "$hba_before" ]] || fail 'a refused name changed pg_hba.conf'
  [[ $(as_user systemctl --user show -p ActiveEnterTimestamp --value engineserv-pod.service) == "$active_before" ]] || fail 'a refused name restarted the pod'
done
database_exists postgres || fail 'database postgres is gone'
login_exists postgres || fail 'login postgres is gone'
expect_decoy 'bad names'
printf 'PASS 30 unsafe retired names refused before any change\n'

# C11: a retired login that exists makes the verify play fail, naming it. Then, with that login
# dropped, a retired database that exists does the same, so each check is shown to fail on its own.
sql 'CREATE ROLE engine_runtime LOGIN;' >"$work/stray-login.log"
if play postgres-verify "$work/verify-stray.log" pgtest -e "$retired_engine"; then fail 'verify accepted a retired login'; fi
expect_failure "$work/verify-stray.log" 'engineserv: retired login engine_runtime still exists'
sql 'DROP ROLE engine_runtime;' >"$work/stray-login-drop.log"
sql 'CREATE DATABASE engine;' >"$work/stray-database.log"
if play postgres-verify "$work/verify-stray-database.log" pgtest -e "$retired_engine"; then fail 'verify accepted a retired database'; fi
expect_failure "$work/verify-stray-database.log" 'engineserv: retired database engine still exists'
sql 'DROP DATABASE engine;' >"$work/stray-database-drop.log"
database_exists engine && fail 'the stray database engine survived its drop'
printf 'PASS 31 verify refuses a retired login and a retired database\n'

# C12: old logins without the database are dropped with no variable.
sql 'CREATE ROLE engine_migrate LOGIN; CREATE ROLE engine_inbox LOGIN; CREATE ROLE engine_backup LOGIN;' >"$work/old-logins.log"
play role "$work/logins-only.log" pgtest -e "$retired_logins_only" || fail 'dropping leftover logins failed'
expect_recap "$work/logins-only.log" 'changed=[1-9][0-9]*.*failed=0' 'leftover logins reported no change'
for name in "${engine_logins[@]}"; do if login_exists "$name"; then fail "leftover login $name survived"; fi; done
play postgres-verify "$work/verify-logins.log" pgtest -e "$retired_engine" || fail 'verify failed after the leftover logins went'
printf 'PASS 32 leftover logins dropped without the variable\n'

# C14: the decoy is dropped when it is named, and only then.
play role "$work/retire-keepme.log" pgtest -e "$retired_keepme" -e "$drop_databases" || fail 'dropping the named decoy failed'
if database_exists keepme; then fail 'database keepme survived when named'; fi
if login_exists keepme_owner; then fail 'login keepme_owner survived when named'; fi
database_exists postgres || fail 'database postgres is gone'
printf 'PASS 33 only the named databases and logins are dropped\n'
# From here Jev's database: the switch and the verifiers are given as JSON, because
# `-e name=true` would make a text. Every case above keeps the switch off.
jev_secrets=$work/jev-secrets
jev_on=$work/jev.json
jev_new=$work/jev-new.json
python3 - "$jev_on" "$jev_new" "$pass_dir" "$jev_secrets" <<'PY'
import base64
import hashlib
import hmac
import json
import pathlib
import secrets
import sys

def verifier(password):
    salt = secrets.token_bytes(16)
    salted = hashlib.pbkdf2_hmac('sha256', password.encode(), salt, 4096)
    client = hmac.new(salted, b'Client Key', 'sha256').digest()
    stored = hashlib.sha256(client).digest()
    server = hmac.new(salted, b'Server Key', 'sha256').digest()
    enc = lambda value: base64.b64encode(value).decode()
    return f'SCRAM-SHA-256$4096:{enc(salt)}${enc(stored)}:{enc(server)}'

on, new, pass_dir, secret_list = map(pathlib.Path, sys.argv[1:])
names = ('jev_migrate', 'jev_runtime', 'jev_read')
passwords = {name: secrets.token_urlsafe(24) for name in names}
values = {name: verifier(passwords[name]) for name in names}
new_password = secrets.token_urlsafe(24)
new_value = verifier(new_password)
on.write_text(json.dumps({'engineserv_jev_enabled': True, 'engineserv_jev_verifiers': values}))
new.write_text(json.dumps({'engineserv_jev_enabled': True,
                           'engineserv_jev_verifiers': {**values, 'jev_runtime': new_value}}))
def pgpass(name, entries):
    (pass_dir / name).write_text(''.join(f'127.0.0.1:5432:*:{user}:{word}\n' for user, word in entries.items()))
pgpass('jev.pgpass', passwords)
pgpass('jev-new.pgpass', {'jev_runtime': new_password})
pgpass('jev-wrong.pgpass', {name: 'wrong-password' for name in names})
# Each secret on its own line, to search logs for.
secret_list.write_text(''.join(f'{item}\n' for item in
                               [*values.values(), new_value, *passwords.values(), new_password]))
PY
chmod 0600 "$jev_on" "$jev_new" "$jev_secrets" "$pass_dir"/jev*.pgpass
chown pgtest:pgtest "$pass_dir"/jev*.pgpass

jev_names=(jev_migrate jev_runtime jev_read jev_backup)
jev_changes=(
  'Would create login jev_migrate'
  'Would create login jev_runtime'
  'Would create login jev_read'
  'Would create login jev_backup'
  'Would create the database jev owned by jev_migrate'
  'Would grant CONNECT on jev to the four logins only'
  'Would let jev_backup read jev'
)
# The log's "Would ..." messages must be exactly the given ones, in order.
expect_would() {
  local log=$1
  shift
  python3 - "$log" "$@" <<'PY' || fail "check-mode messages differ in $log"
import pathlib, re, sys
output = pathlib.Path(sys.argv[1]).read_text()
actual = re.findall(r'"msg": "(Would [^"\n]+)"', output)
assert actual == sys.argv[2:], (actual, sys.argv[2:])
assert re.search(r'localhost\s+:.*failed=0', output)
PY
}
pod_started() { as_user systemctl --user show -p ActiveEnterTimestamp --value engineserv-pod.service; }
jev_hba() { cat /home/pgtest/.config/engineserv/pg_hba.conf; }
jev_sql() { sql "$1" -d jev; }
stored() { sql "SELECT coalesce(rolpassword, '') FROM pg_authid WHERE rolname = '$1';"; }
expect_login() {
  psql_tcp "$1" jev "$2" >"$work/jev-login.log" 2>&1 || { cat "$work/jev-login.log" >&2; fail "$1 could not log in to jev"; }
}
expect_refused() {
  local account=$1 database=$2 password_file=$3 message=$4
  if psql_tcp "$account" "$database" "$password_file" >"$work/jev-refused.log" 2>&1; then fail "$account got into $database"; fi
  expect_failure "$work/jev-refused.log" "$message"
}
jev_state() {
  sql "SELECT string_agg(rolname || ':' || rolcanlogin || ':' || coalesce(rolpassword, ''), ',' ORDER BY rolname) FROM pg_authid WHERE rolname LIKE 'jev%' OR rolname = 'fifth';
SELECT datacl::text FROM pg_database WHERE datname = 'jev';"
  jev_sql "SELECT nspacl::text FROM pg_namespace WHERE nspname = 'public';
SELECT defaclobjtype::text || defaclacl::text FROM pg_default_acl ORDER BY 1;"
}

# D1: with the switch off the verifiers are never evaluated, and nothing changes.
printf '%s\n' '{"engineserv_jev_verifiers":"{{ lookup('"'"'ansible.builtin.file'"'"', '"'"'/nonexistent'"'"') }}"}' >"$work/jev-off.json"
active_before=$(pod_started)
play role "$work/jev-off.log" pgtest -e "@$work/jev-off.json" || fail 'a run with the switch off failed'
expect_recap "$work/jev-off.log" 'changed=0.*failed=0' 'a run with the switch off changed'
[[ $(pod_started) == "$active_before" ]] || fail 'a run with the switch off restarted the pod'
[[ -z $(ss -ltnH 'sport = :8470') ]] || fail 'Jev port is open with the switch off'
if as_user podman image exists ghcr.io/sh4i-yurei/jev-decision-layer@sha256:02e253b2c28607251e1406a3069622d0aa7ebafd36867ce5c1aff206c648a6d9; then fail 'Jev image was pulled with the switch off'; fi
printf 'PASS 35 the switch off changes nothing\n'

# The purge's records go into a scratch folder through the real writer.
records=$work/records
record=$records/backup-purge-jev.prom
mkdir -m 0755 "$records"
if [[ ! -d /usr/local/libexec ]]; then
  mkdir /usr/local/libexec
  created_libexec=true
fi
purge_play() {
  local log=$1 account=$2
  shift 2
  play jev-purge-role "$log" "$account" -e "node_exporter_textfile_directory=$records" "$@"
}
no_purge() {
  [[ ! -e /etc/systemd/system/jev-purge.service && ! -e /etc/systemd/system/jev-purge.timer ]] || fail "$1: a system unit of the purge is there"
  [[ ! -e /home/pgtest/.config/systemd/user/jev-purge-run.service ]] || fail "$1: the purge's user unit is there"
  [[ ! -e $record ]] || fail "$1: a purge is recorded"
}

# Purge D8: with the switch off nothing of the purge is made.
purge_play "$work/purge-off.log" pgtest -e "@$work/jev-off.json" || fail 'a purge run with the switch off failed'
no_purge 'switch off'
printf 'PASS 64 the switch off makes no purge\n'

# D6a: a dry run with the switch on, for an account that does not exist yet.
play role "$work/jev-check-fresh.log" pgcheck --check -e "@$jev_on" || fail 'fresh check-mode rehearsal with Jev failed'
expect_would "$work/jev-check-fresh.log" \
  'Would make /srv/pgtest-data/postgres' \
  'Would make /home/pgcheck/.config' \
  'Would make /home/pgcheck/.config/containers' \
  'Would make /home/pgcheck/.config/containers/systemd' \
  'Would make /home/pgcheck/.config/engineserv' \
  'Would write /home/pgcheck/.config/engineserv/pg_hba.conf' \
  'Would write /home/pgcheck/.config/engineserv/pg_ident.conf' \
  "Would create pgcheck's Podman secret engineserv-postgres-superuser" \
  'Would write /home/pgcheck/.config/containers/systemd/engineserv.pod' \
  'Would write /home/pgcheck/.config/containers/systemd/engineserv-postgres.container' \
  "Would download $image into pgcheck's storage" \
  'Would start engineserv-pod.service' \
  "${jev_changes[@]}"
if id pgcheck >/dev/null 2>&1; then fail 'a dry run made the account'; fi
printf 'PASS 36 fresh account rehearsal with Jev\n'

# D6b: a dry run on a running cluster that has no jev yet, the real switch-on's first meeting.
hba_before=$(jev_hba)
active_before=$(pod_started)
play role "$work/jev-check-before.log" pgtest --check -e "@$jev_on" || fail 'dry run before the switch-on failed'
expect_would "$work/jev-check-before.log" 'Would restart engineserv-pod.service' "${jev_changes[@]}"
[[ $(jev_hba) == "$hba_before" && ! -e /home/pgtest/.config/engineserv/pg_ident.conf ]] || fail 'the dry run wrote a file'
[[ $(pod_started) == "$active_before" ]] || fail 'the dry run restarted the pod'
database_exists jev && fail 'the dry run made jev'
for name in "${jev_names[@]}"; do if login_exists "$name"; then fail "the dry run made $name"; fi; done
printf 'PASS 37 dry run before the switch-on\n'
play jev-role "$work/jev-server-check-before.log" pgtest --check -e "@$jev_on" || fail 'Jev dry run before switch-on failed'
expect_would "$work/jev-server-check-before.log" 'Would restart engineserv-pod.service' "${jev_changes[@]}" 'Would start jev.service'
[[ $(pod_started) == "$active_before" && ! -e /home/pgtest/.config/containers/systemd/jev.container ]] || fail 'Jev dry run changed the pod or server file'
printf 'PASS 50 Jev dry run before the pod has its port\n'

# D12 and D2: a stand-in for podman writes down its arguments and then calls the real one.
real_podman=$(command -v podman)
: >"$work/podman-args.log"
chmod 0666 "$work/podman-args.log"
stand_in_podman() {
  printf '#!/bin/sh\nprintf "%%s " "$@" >>%q\nprintf "\\n" >>%q\nexec %q "$@"\n' \
    "$work/podman-args.log" "$work/podman-args.log" "$real_podman" >"$work/bin/podman"
  chmod 0755 "$work/bin/podman"
}
forward_before=$(sql 'SELECT id FROM forward_row;')
active_before=$(pod_started)
stand_in_podman
play role "$work/jev-on.log" pgtest -e "@$jev_on" || { tail -n 60 "$work/jev-on.log" >&2; fail 'switching Jev on failed'; }
rm "$work/bin/podman"
expect_recap "$work/jev-on.log" 'changed=[1-9][0-9]*.*failed=0' 'switching Jev on reported no change'
[[ $(pod_started) != "$active_before" ]] || fail 'the pod was not restarted'
[[ $(sql 'SELECT id FROM forward_row;') == "$forward_before" ]] || fail 'the row written before is gone'
[[ $(sql "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = 'jev';") == jev_migrate ]] || fail 'jev is not owned by jev_migrate'
[[ $(sql "SELECT count(*) FROM pg_roles WHERE rolname LIKE 'jev%' AND rolcanlogin AND NOT (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls);") == 4 ]] || fail 'the four logins differ'
[[ -z $(stored jev_backup) ]] || fail 'jev_backup has a password'
[[ $(sql "SELECT string_agg(pg_get_userbyid(a.grantee), ',' ORDER BY pg_get_userbyid(a.grantee)) FROM pg_database d, LATERAL aclexplode(d.datacl) a WHERE d.datname = 'jev' AND a.privilege_type = 'CONNECT';") == jev_backup,jev_migrate,jev_read,jev_runtime ]] || fail 'CONNECT on jev differs'
[[ $(jev_sql "SELECT count(*) FROM pg_namespace n, LATERAL aclexplode(n.nspacl) a WHERE n.nspname = 'public' AND a.grantee = 'jev_backup'::regrole AND a.privilege_type = 'USAGE';") == 1 ]] || fail 'jev_backup has no USAGE of its own'
[[ $(jev_sql "SELECT string_agg(defaclobjtype::text, ',' ORDER BY defaclobjtype::text COLLATE \"C\") FROM pg_default_acl WHERE defaclrole = 'jev_migrate'::regrole;") == S,r ]] || fail 'the default privileges differ'
[[ $(sql 'SELECT count(*) FROM pg_hba_file_rules WHERE error IS NULL;') == 5 ]] || fail 'the access rules differ'
[[ $(sql "SELECT map_name || ' ' || sys_name || ' ' || pg_username FROM pg_ident_file_mappings WHERE error IS NULL;") == 'backup postgres jev_backup' ]] || fail 'the name map differs'
printf 'PASS 38 the switch makes the database and its logins\n'

active_before=$(pod_started)
play role "$work/jev-again.log" pgtest -e "@$jev_on" || fail 'second run with Jev failed'
expect_recap "$work/jev-again.log" 'changed=0.*failed=0' 'second run with Jev changed'
[[ $(pod_started) == "$active_before" ]] || fail 'the pod restarted on the second run with Jev'
printf 'PASS 39 idempotent run with Jev\n'

for name in jev_migrate jev_runtime jev_read; do
  expect_login "$name" jev.pgpass
  expect_refused "$name" jev jev-wrong.pgpass "password authentication failed for user \"$name\""
  expect_refused "$name" postgres jev.pgpass "no pg_hba.conf entry for host \"127.0.0.1\", user \"$name\", database \"postgres\""
done
printf 'PASS 40 each login gets into jev alone, with its own password\n'

# D5: what Jev's first migration does, then what the nightly dump needs.
jev_sql 'SET ROLE jev_migrate; REVOKE ALL ON SCHEMA public FROM PUBLIC; CREATE TABLE driver_jev (id integer GENERATED ALWAYS AS IDENTITY, note text); INSERT INTO driver_jev (note) VALUES ($$dumped-row$$);' >"$work/jev-table.log"
as_user podman exec -u postgres engineserv-postgres pg_dump -U jev_backup -d jev >"$work/jev-dump.sql" || fail 'pg_dump as jev_backup failed'
grep -Fq 'dumped-row' "$work/jev-dump.sql" || fail 'the dump lacks the row'
if as_user podman exec -u postgres engineserv-postgres psql -X -v ON_ERROR_STOP=1 -U jev_backup -d jev -c "INSERT INTO driver_jev (note) VALUES ('x')" >"$work/jev-insert.log" 2>&1; then fail 'jev_backup could write'; fi
expect_failure "$work/jev-insert.log" 'permission denied for table driver_jev'
expect_refused jev_backup jev jev.pgpass 'no pg_hba.conf entry for host "127.0.0.1", user "jev_backup", database "jev"'
if as_user podman exec -u nobody engineserv-postgres psql -X -w -h /var/run/postgresql -U jev_backup -d jev -c 'select 1' >"$work/jev-peer.log" 2>&1; then fail 'another system user got in as jev_backup'; fi
expect_failure "$work/jev-peer.log" 'Peer authentication failed for user "jev_backup"'
printf 'PASS 41 jev_backup dumps over the socket and can do nothing else\n'

# D6d: a dry run on a finished cluster whose pod is stopped.
as_user systemctl --user stop engineserv-pod.service
play role "$work/jev-check-stopped.log" pgtest --check -e "@$jev_on" || fail 'dry run with a stopped pod failed'
expect_would "$work/jev-check-stopped.log" 'Would start engineserv-pod.service' "${jev_changes[@]}"
[[ $(as_user systemctl --user is-active engineserv-pod.service || true) != active ]] || fail 'the dry run started the pod'
play role "$work/jev-restart.log" pgtest -e "@$jev_on" || fail 'starting the stopped pod failed'
printf 'PASS 42 dry run with the pod stopped\n'

play role "$work/jev-check-finished.log" pgtest --check -e "@$jev_on" || fail 'dry run on a finished setup failed'
expect_would "$work/jev-check-finished.log"
play role "$work/jev-check-new.log" pgtest --check -e "@$jev_new" || fail 'dry run with a new verifier failed'
expect_would "$work/jev-check-new.log" 'Would set the password of login jev_runtime'
printf 'PASS 43 dry run on a finished setup\n'

# D7: a new verifier changes that login only.
others_before=$(stored jev_migrate),$(stored jev_read)
stand_in_podman
play role "$work/jev-rotate.log" pgtest -e "@$jev_new" || fail 'rotating jev_runtime failed'
rm "$work/bin/podman"
[[ $(stored jev_migrate),$(stored jev_read) == "$others_before" ]] || fail 'another login was changed'
expect_login jev_runtime jev-new.pgpass
expect_refused jev_runtime jev jev.pgpass 'password authentication failed for user "jev_runtime"'
expect_login jev_migrate jev.pgpass
expect_login jev_read jev.pgpass
printf 'PASS 44 a new verifier changes one login\n'

grep -q 'psql' "$work/podman-args.log" || fail 'the stand-in recorded no psql call'
if grep -Fq -e 'SCRAM-SHA-256' "$work/podman-args.log" || grep -Fq -f "$jev_secrets" "$work/podman-args.log"; then
  fail 'a secret was passed as an argument'
fi
printf 'PASS 45 no verifier in the arguments\n'

# D8: each wrong state made by hand, one at a time; the check alone must name it.
# Each check keeps its own log, so that D9 searches all of them.
wrong_count=0
wrong() {
  local database=$1 make=$2 repair=$3 message=$4 log
  wrong_count=$((wrong_count + 1))
  log=$work/jev-wrong-$wrong_count.log
  sql "$make" -d "$database" >"$work/jev-make.log"
  if play jev-database-verify "$log" pgtest -e "@$jev_new"; then fail "the check accepted: $make"; fi
  expect_failure "$log" "\"msg\": \"engineserv: $message\""
  sql "$repair" -d "$database" >"$work/jev-repair.log"
}
wrong postgres 'ALTER DATABASE jev RENAME TO jev_gone;' 'ALTER DATABASE jev_gone RENAME TO jev;' 'database jev is missing'
wrong postgres 'ALTER DATABASE jev OWNER TO postgres;' 'ALTER DATABASE jev OWNER TO jev_migrate;' 'database jev is owned by postgres, not jev_migrate'
for name in jev_read jev_backup; do
  wrong jev "ALTER ROLE $name RENAME TO gone;" "ALTER ROLE gone RENAME TO $name;" "login $name is missing or cannot log in"
done
wrong jev 'ALTER ROLE jev_runtime NOLOGIN;' 'ALTER ROLE jev_runtime LOGIN;' 'login jev_runtime is missing or cannot log in'
for name in jev_migrate jev_runtime jev_read; do
  original=$(stored "$name")
  wrong jev "ALTER ROLE $name PASSWORD 'throwaway-other';" "ALTER ROLE $name PASSWORD '$original';" "login $name does not have the verifier from the vault"
done
wrong jev "ALTER ROLE jev_backup PASSWORD 'throwaway-backup';" 'ALTER ROLE jev_backup PASSWORD NULL;' 'login jev_backup has a password'
connect_message='CONNECT on jev is not held by exactly the four logins'
wrong jev 'GRANT CONNECT ON DATABASE jev TO PUBLIC;' 'REVOKE CONNECT ON DATABASE jev FROM PUBLIC;' "$connect_message"
wrong jev 'CREATE ROLE fifth LOGIN; GRANT CONNECT ON DATABASE jev TO fifth;' 'REVOKE CONNECT ON DATABASE jev FROM fifth; DROP ROLE fifth;' "$connect_message"
for name in jev_read jev_backup; do
  wrong jev "REVOKE CONNECT ON DATABASE jev FROM $name;" "GRANT CONNECT ON DATABASE jev TO $name;" "$connect_message"
done
wrong jev 'GRANT USAGE ON SCHEMA public TO PUBLIC; REVOKE USAGE ON SCHEMA public FROM jev_backup;' \
  'GRANT USAGE ON SCHEMA public TO jev_backup; REVOKE USAGE ON SCHEMA public FROM PUBLIC;' \
  'login jev_backup has no USAGE of its own on schema public in jev'
for kind in TABLES SEQUENCES; do
  wrong jev "ALTER DEFAULT PRIVILEGES FOR ROLE jev_migrate REVOKE SELECT ON $kind FROM jev_backup;" \
    "ALTER DEFAULT PRIVILEGES FOR ROLE jev_migrate GRANT SELECT ON $kind TO jev_backup;" \
    "login jev_backup will not be able to read new ${kind,,} of jev_migrate"
done
rights='has more rights than it needs:'
wrong jev 'ALTER ROLE jev_read SUPERUSER;' 'ALTER ROLE jev_read NOSUPERUSER;' "login jev_read $rights SUPERUSER"
wrong jev 'ALTER ROLE jev_migrate CREATEDB CREATEROLE;' 'ALTER ROLE jev_migrate NOCREATEDB NOCREATEROLE;' "login jev_migrate $rights CREATEDB, CREATEROLE"
wrong jev 'ALTER ROLE jev_backup REPLICATION;' 'ALTER ROLE jev_backup NOREPLICATION;' "login jev_backup $rights REPLICATION"
wrong jev 'ALTER ROLE jev_runtime BYPASSRLS;' 'ALTER ROLE jev_runtime NOBYPASSRLS;' "login jev_runtime $rights BYPASSRLS"
wrong jev 'GRANT pg_read_all_data TO jev_backup;' 'REVOKE pg_read_all_data FROM jev_backup;' "login jev_backup $rights member of pg_read_all_data"
# The two access files are edited in place, because the container holds the file's inode.
for file in pg_hba.conf pg_ident.conf; do
  cp "/home/pgtest/.config/engineserv/$file" "$work/$file.saved"
  printf 'unreadable\n' | as_user tee -a "/home/pgtest/.config/engineserv/$file" >/dev/null
  if play jev-database-verify "$work/jev-wrong-$file.log" pgtest -e "@$jev_new"; then fail "the check accepted an unreadable $file"; fi
  expect_failure "$work/jev-wrong-$file.log" "\"msg\": \"engineserv: PostgreSQL cannot read $file\""
  as_user tee "/home/pgtest/.config/engineserv/$file" <"$work/$file.saved" >/dev/null
done
play jev-database-verify "$work/jev-right.log" pgtest -e "@$jev_new" || fail 'the check failed once every state was put right'
printf 'PASS 46 the check names each wrong state\n'

# D11: everything a run puts right by itself, on a finished setup.
sql "REVOKE CONNECT ON DATABASE jev FROM jev_read; DROP ROLE jev_read;
ALTER ROLE jev_backup PASSWORD 'throwaway-backup';
CREATE ROLE fifth LOGIN; GRANT CONNECT ON DATABASE jev TO PUBLIC, fifth;" >"$work/jev-break.log"
jev_sql 'REVOKE USAGE ON SCHEMA public FROM jev_backup;
ALTER DEFAULT PRIVILEGES FOR ROLE jev_migrate REVOKE SELECT ON TABLES FROM jev_backup;
ALTER DEFAULT PRIVILEGES FOR ROLE jev_migrate REVOKE SELECT ON SEQUENCES FROM jev_backup;' >>"$work/jev-break.log"
broken=$(jev_state)
play role "$work/jev-check-broken.log" pgtest --check -e "@$jev_new" || fail 'dry run on a broken setup failed'
expect_would "$work/jev-check-broken.log" \
  'Would create login jev_read' \
  'Would remove the password of login jev_backup' \
  'Would grant CONNECT on jev to the four logins only' \
  'Would let jev_backup read jev'
[[ $(jev_state) == "$broken" ]] || fail 'the dry run changed something'
active_before=$(pod_started)
play role "$work/jev-mend.log" pgtest -e "@$jev_new" || fail 'the run that puts everything right failed'
[[ $(pod_started) == "$active_before" ]] || fail 'putting the database right restarted the pod'
play jev-database-verify "$work/jev-mended.log" pgtest -e "@$jev_new" || fail 'the check failed after the repair'
play role "$work/jev-mend-again.log" pgtest -e "@$jev_new" || fail 'the run after the repair failed'
expect_recap "$work/jev-mend-again.log" 'changed=0.*failed=0' 'the run after the repair changed'
sql 'DROP ROLE fifth;' >"$work/jev-fifth.log"
printf 'PASS 47 one run puts right what it names\n'

# D10: an edit of the map alone is restored, with one restart.
printf '# edited by hand\n' | as_user tee -a /home/pgtest/.config/engineserv/pg_ident.conf >/dev/null
active_before=$(pod_started)
play role "$work/jev-map.log" pgtest -e "@$jev_new" || fail 'restoring the map failed'
grep -Fq 'edited by hand' /home/pgtest/.config/engineserv/pg_ident.conf && fail 'the map was not restored'
active_after=$(pod_started)
[[ $active_after != "$active_before" ]] || fail 'a change to the map did not restart the pod'
play role "$work/jev-map-again.log" pgtest -e "@$jev_new" || fail 'the run after the map failed'
expect_recap "$work/jev-map-again.log" 'changed=0.*failed=0' 'the run after the map changed'
[[ $(pod_started) == "$active_after" ]] || fail 'the pod restarted a second time'
printf 'PASS 48 an edited map is restored\n'

# D9: no verifier and no password in Ansible's logs, the journal or the container's log.
journalctl --no-pager >"$work/journal.txt" || fail 'reading the journal failed'
[[ -s $work/journal.txt ]] || fail 'the journal is empty'
as_user podman logs engineserv-postgres >"$work/container.txt" 2>&1 || fail 'reading the container log failed'
[[ -s $work/container.txt ]] || fail 'the container log is empty'
for log in "${play_logs[@]}" "$work/journal.txt" "$work/container.txt"; do
  if grep -Fq -f "$jev_secrets" "$log"; then fail "a secret is in $log"; fi
done
printf 'PASS 49 no secret in any log\n'

# Server cases use made-up credentials, already held by the database driver's private work folder.
# The files have the uid of container user 10001 in the keep-id pod, and never enter Ansible.
jev_image=ghcr.io/sh4i-yurei/jev-decision-layer@sha256:02e253b2c28607251e1406a3069622d0aa7ebafd36867ce5c1aff206c648a6d9
subuid=$(awk -F: '$1 == "pgtest" {print $2; exit}' /etc/subuid)
[[ -n $subuid ]] || fail 'pgtest has no subuid range'
install -d -m 0755 /run/openbao-files /run/openbao-files/jev /run/openbao-files/jev-migrate
python3 - "$pass_dir/jev.pgpass" "$pass_dir/jev-new.pgpass" "$jev_secrets" <<'PY'
import pathlib, secrets, sys
source = pathlib.Path(sys.argv[1]).read_text().splitlines()
new = pathlib.Path(sys.argv[2]).read_text().splitlines()
for name, login in [('jev', 'jev_runtime'), ('jev-migrate', 'jev_migrate')]:
    lines = new if login == 'jev_runtime' else source
    line = next(row for row in lines if f':{login}:' in row)
    target = pathlib.Path('/run/openbao-files') / name / 'pgpass'
    target.write_text(line.replace('5432:*:', '5432:jev:') + '\n')
key = f'made-up-{secrets.token_hex(24)}'
pathlib.Path('/run/openbao-files/jev/typesafe-api-key').write_text(f'{key}\n')
with open(sys.argv[3], 'a') as secret_list:
    secret_list.write(f'{key}\n')
PY
chown "$((subuid + 10000))" /run/openbao-files/jev/* /run/openbao-files/jev-migrate/*
chmod 0400 /run/openbao-files/jev/* /run/openbao-files/jev-migrate/*
wait_jev() { local i; for ((i=0; i<90; i++)); do curl -fsS --max-time 2 http://127.0.0.1:8470/healthz >"$work/jev-health.json" 2>/dev/null && return 0; sleep 2; done; return 1; }
jev_unit_start() { as_user systemctl --user show -p ActiveEnterTimestamp --value jev.service; }
jev_label() { as_user podman inspect -f '{{index .Config.Labels "engineserv.jev.config"}}' jev; }
# How often systemd has reported this unit of the account's as started.
starts() { as_user journalctl --user -u "$1" --no-pager | grep -c "Started $1" || true; }
stopped_at() { as_user systemctl --user show -p InactiveEnterTimestampMonotonic --value "$1"; }

# D1: a real run migrates before the server, preserves PostgreSQL, and applies the container limits.
play jev-role "$work/jev-server-check-fresh.log" pgcheck --check -e "@$jev_new" || fail 'fresh Jev server dry run failed'
expect_would "$work/jev-server-check-fresh.log" \
  'Would make /srv/pgtest-data/postgres' \
  'Would make /home/pgcheck/.config' \
  'Would make /home/pgcheck/.config/containers' \
  'Would make /home/pgcheck/.config/containers/systemd' \
  'Would make /home/pgcheck/.config/engineserv' \
  'Would write /home/pgcheck/.config/engineserv/pg_hba.conf' \
  'Would write /home/pgcheck/.config/engineserv/pg_ident.conf' \
  "Would create pgcheck's Podman secret engineserv-postgres-superuser" \
  'Would write /home/pgcheck/.config/containers/systemd/engineserv.pod' \
  'Would write /home/pgcheck/.config/containers/systemd/engineserv-postgres.container' \
  "Would download $image into pgcheck's storage" \
  'Would start engineserv-pod.service' \
  'Would create login jev_migrate' 'Would create login jev_runtime' \
  'Would create login jev_read' 'Would create login jev_backup' \
  'Would create the database jev owned by jev_migrate' \
  'Would grant CONNECT on jev to the four logins only' \
  'Would let jev_backup read jev' \
  "Would download $jev_image into pgcheck's storage" \
  'Would write /home/pgcheck/.config/containers/systemd/jev.container' \
  'Would start jev.service'
if id pgcheck >/dev/null 2>&1 || [[ -e /home/pgcheck ]]; then fail 'fresh Jev dry run changed account'; fi
printf 'PASS 51 Jev fresh dry run predicts the server\n'
play jev-role "$work/jev-server-first.log" pgtest -e "@$jev_new" || fail 'first Jev server run failed'
wait_jev || fail 'Jev did not answer healthz'
[[ $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["status"])' "$work/jev-health.json") == ok ]] || fail 'Jev health status differs'
[[ $(sql 'SELECT count(*) FROM schema_migrations;' -d jev) == 3 ]] || fail 'Jev migrations differ'
[[ $(sql 'SELECT id FROM forward_row;') == 34 ]] || fail 'PostgreSQL row changed'
jev_inspect=$(as_user podman inspect -f '{{.HostConfig.ReadonlyRootfs}}|{{.HostConfig.Init}}|{{.EffectiveCaps}}|{{.BoundingCaps}}|{{.HostConfig.SecurityOpt}}' jev)
[[ $jev_inspect == 'true|true|[]|[]|'*'no-new-privileges'* ]] || fail 'Jev container limits differ'
printf 'PASS 52 Jev server starts after three migrations\n'

# D2: the second run changes neither unit nor pod.
pod_before=$(pod_started); jev_before=$(jev_unit_start)
play jev-role "$work/jev-server-second.log" pgtest -e "@$jev_new" || fail 'second Jev server run failed'
expect_recap "$work/jev-server-second.log" 'changed=0.*failed=0' 'second Jev server run changed'
[[ $(pod_started) == "$pod_before" && $(jev_unit_start) == "$jev_before" ]] || fail 'second run restarted a unit'
printf 'PASS 53 Jev server second run is idempotent\n'

# D3: missing files during the run are supplied after a delay; Ansible waits for health.
as_user systemctl --user stop jev.service
mv /run/openbao-files/jev "$work/jev-held"
mv /run/openbao-files/jev-migrate "$work/jev-migrate-held"
( sleep 20; mv "$work/jev-held" /run/openbao-files/jev; mv "$work/jev-migrate-held" /run/openbao-files/jev-migrate ) &
held_pid=$!
play jev-role "$work/jev-server-delayed.log" pgtest -e "@$jev_new" || fail 'Jev did not recover when secrets arrived'
wait "$held_pid"; held_pid=
wait_jev || fail 'Jev did not become healthy after secrets arrived'
printf 'PASS 54 Jev waits for late secret files\n'

# D4: a failed migration holds the service down; its restart policy recovers without Ansible.
as_user systemctl --user stop jev.service
cp /run/openbao-files/jev-migrate/pgpass "$work/jev-migrate-right"
printf '127.0.0.1:5432:jev:jev_migrate:wrong\n' >/run/openbao-files/jev-migrate/pgpass
chown "$((subuid + 10000))" /run/openbao-files/jev-migrate/pgpass
chmod 0400 /run/openbao-files/jev-migrate/pgpass
if play jev-role "$work/jev-server-bad-migration.log" pgtest -e "@$jev_new" -e engineserv_jev_health_seconds=20; then fail 'bad migration was accepted'; fi
expect_failure "$work/jev-server-bad-migration.log" 'engineserv: the Jev server did not become healthy; see journalctl _UID='
! as_user podman container exists jev || fail 'Jev ran despite failed migration'
cp "$work/jev-migrate-right" /run/openbao-files/jev-migrate/pgpass
chown "$((subuid + 10000))" /run/openbao-files/jev-migrate/pgpass
chmod 0400 /run/openbao-files/jev-migrate/pgpass
wait_jev || fail 'Jev did not recover after migration password repair'
printf 'PASS 55 Jev recovers after failed migration\n'

# D5 and D8: a hand edit and an old running label each trigger one server restart, never PostgreSQL.
jev_file=/home/pgtest/.config/containers/systemd/jev.container
cp "$jev_file" "$work/jev-right.container"
sed -i 's/JEV_PORT=8470/JEV_PORT=8471/' "$jev_file"
pod_before=$(pod_started); jev_before=$(jev_unit_start)
play jev-role "$work/jev-server-edit.log" pgtest -e "@$jev_new" || fail 'Jev file edit was not repaired'
cmp -s "$jev_file" "$work/jev-right.container" || fail 'Jev Quadlet was not restored'
[[ $(jev_unit_start) != "$jev_before" && $(pod_started) == "$pod_before" ]] || fail 'Jev edit restarted the wrong unit'
sed -i 's/JEV_PORT=8470/JEV_PORT=8471/' "$jev_file"
as_user systemctl --user daemon-reload
as_user systemctl --user restart jev.service
jev_before=$(jev_unit_start)
play jev-role "$work/jev-server-edit-running.log" pgtest -e "@$jev_new" || fail 'a Jev edit the server ran with was not repaired'
cmp -s "$jev_file" "$work/jev-right.container" || fail 'Jev Quadlet was not restored after the server ran it'
[[ $(jev_unit_start) != "$jev_before" && $(pod_started) == "$pod_before" ]] || fail 'the running Jev edit restarted the wrong unit'
printf 'PASS 56 edited Jev file is restored with one service restart\n'
for reload in yes no; do
  sed -i 's/JEV_HOST=jev.tail4cf2f3.ts.net/JEV_HOST=old.invalid/; s/^Label=engineserv.jev.config=.*/Label=engineserv.jev.config=old/' "$jev_file"
  as_user systemctl --user daemon-reload
  as_user systemctl --user restart jev.service
  cp "$work/jev-right.container" "$jev_file"
  if [[ $reload == yes ]]; then as_user systemctl --user daemon-reload; fi
  old=$(jev_unit_start)
  written=$(stat -c %y "$jev_file")
  play jev-role "$work/jev-server-old-$reload.log" pgtest -e "@$jev_new" || fail 'old Jev label was not repaired'
  [[ $(jev_unit_start) != "$old" && $(jev_label) != old ]] || fail 'old Jev container was not replaced'
  [[ $(stat -c %y "$jev_file") == "$written" ]] || fail 'the correct Jev file was written again'
done
printf 'PASS 57 old Jev settings are replaced after a broken-off run\n'

# D6: a stopped server is started without a pod restart.
pod_before=$(pod_started)
as_user systemctl --user stop jev.service
play jev-role "$work/jev-server-stopped.log" pgtest -e "@$jev_new" || fail 'stopped Jev was not started'
[[ $(pod_started) == "$pod_before" ]] || fail 'starting Jev restarted PostgreSQL'
wait_jev || fail 'stopped Jev did not become healthy'
printf 'PASS 58 stopped Jev is started\n'

# D7: a PostgreSQL configuration edit restarts the pod; Jev follows it once.
printf '# driver edit\n' | as_user tee -a /home/pgtest/.config/engineserv/pg_hba.conf >/dev/null
pod_starts=$(starts engineserv-pod.service); jev_starts=$(starts jev.service)
play jev-role "$work/jev-server-pod-restart.log" pgtest -e "@$jev_new" || fail 'pod restart with Jev failed'
wait_jev || fail 'Jev did not recover from pod restart'
(( $(starts engineserv-pod.service) == pod_starts + 1 )) || fail 'the pod did not restart exactly once'
(( $(starts jev.service) == jev_starts + 1 )) || fail 'Jev did not start exactly once'
printf 'PASS 59 pod restart brings Jev back once\n'

# D9: each verification check names its own failure.
as_user systemctl --user stop jev.service
if play jev-server-verify "$work/jev-verify-stopped.log" pgtest -e "@$jev_new" -e engineserv_jev_health_seconds=20; then fail 'verify accepted stopped Jev'; fi
expect_failure "$work/jev-verify-stopped.log" 'engineserv: the Jev server did not become healthy; see journalctl _UID='
as_user systemctl --user start --no-block jev.service; wait_jev || fail 'Jev did not restart'
if play jev-server-verify "$work/jev-verify-digest.log" pgtest -e "@$jev_new" -e engineserv_jev_image="$image"; then fail 'verify accepted another digest'; fi
expect_failure "$work/jev-verify-digest.log" 'engineserv: the Jev server runs another image than the pinned one'
jev_sql "INSERT INTO schema_migrations(version,name,sha256) VALUES (9999,'ahead','x');" >"$work/jev-extra-migration.log"
if play jev-server-verify "$work/jev-verify-schema.log" pgtest -e "@$jev_new"; then fail 'verify accepted another schema'; fi
expect_failure "$work/jev-verify-schema.log" "engineserv: the Jev database's schema is not the image's"
jev_sql 'DELETE FROM schema_migrations WHERE version = 9999;' >"$work/jev-remove-migration.log"
as_user systemctl --user stop jev.service
as_user podman run -d --replace --name jev --pod engineserv --read-only --read-only-tmpfs=false \
  --cap-drop all --security-opt no-new-privileges --volume /run/openbao-files/jev:/secrets:ro \
  --env PGHOST=127.0.0.1 --env PGDATABASE=jev --env PGUSER=jev_runtime \
  --env PGPASSFILE=/secrets/pgpass --env TYPESAFE_API_KEY_FILE=/secrets/typesafe-api-key \
  --env JEV_HOST=jev.tail4cf2f3.ts.net --env JEV_PORT=8470 "$jev_image" >"$work/jev-no-tmp-id"
wait_jev || fail 'manual Jev without /tmp was not healthy'
if play jev-server-verify "$work/jev-verify-tmp.log" pgtest -e "@$jev_new"; then fail 'verify accepted Jev without writable /tmp'; fi
expect_failure "$work/jev-verify-tmp.log" 'engineserv: the Jev server cannot write to /tmp, so every request would fail its scan'
as_user podman rm -f jev >"$work/jev-manual-remove.log"
as_user systemctl --user start --no-block jev.service; wait_jev || fail 'Jev did not restart after /tmp test'
python3 -m http.server 8470 --bind 127.0.0.2 >"$work/jev-extra-listener.log" 2>&1 & listener_pid=$!
if play jev-server-verify "$work/jev-verify-listener.log" pgtest -e "@$jev_new"; then fail 'verify accepted another listener'; fi
expect_failure "$work/jev-verify-listener.log" 'engineserv: port 8470 is open on 127.0.0.2'
undo_listener; listener_pid=
printf 'PASS 60 Jev verify names wrong states\n'

# D10: unit ordering stops Jev before PostgreSQL and starts it with the pod.
as_user systemctl --user stop engineserv-pod.service
as_user journalctl --user -u engineserv-postgres.service --no-pager -n 30 >"$work/jev-postgres-shutdown.log"
grep -Fq 'database system is shut down' "$work/jev-postgres-shutdown.log" || fail 'PostgreSQL shutdown was not clean'
! as_user podman container exists jev-migrate || fail 'migration container remained after stop'
(( $(stopped_at jev.service) > 0 && $(stopped_at jev.service) <= $(stopped_at engineserv-postgres.service) )) || fail 'Jev did not end before PostgreSQL'
as_user systemctl --user start --no-block engineserv-pod.service
wait_jev || fail 'Jev did not start with the pod'
printf 'PASS 61 Jev stops before PostgreSQL and starts with the pod\n'

# D11 and D12: a dry run on a finished setup predicts no change; switch-off remains inert.
play jev-role "$work/jev-server-check-finished.log" pgtest --check -e "@$jev_new" || fail 'finished Jev dry run failed'
expect_would "$work/jev-server-check-finished.log"
expect_recap "$work/jev-server-check-finished.log" 'changed=0.*failed=0' 'finished Jev dry run predicted a change'
as_user systemctl --user stop jev.service
mv "$jev_file" "$work/jev-missing.container"
play jev-role "$work/jev-server-check-missing.log" pgtest --check -e "@$jev_new" || fail 'missing Jev dry run failed'
expect_would "$work/jev-server-check-missing.log" 'Would start jev.service'
[[ ! -e $jev_file ]] || fail 'the dry run wrote the Jev file'
mv "$work/jev-missing.container" "$jev_file"
as_user systemctl --user daemon-reload
as_user systemctl --user start --no-block jev.service
wait_jev || fail 'Jev did not restart after dry run'
sed -i 's/JEV_PORT=8470/JEV_PORT=8471/' "$jev_file"
edited=$(sha256sum "$jev_file"); jev_before=$(jev_unit_start)
play jev-role "$work/jev-server-check-edited.log" pgtest --check -e "@$jev_new" || fail 'edited Jev dry run failed'
expect_would "$work/jev-server-check-edited.log" 'Would restart jev.service'
[[ $(sha256sum "$jev_file") == "$edited" && $(jev_unit_start) == "$jev_before" ]] || fail 'the dry run touched the edited Jev'
cp "$work/jev-right.container" "$jev_file"
as_user systemctl --user daemon-reload
printf 'PASS 62 Jev finished dry run changes nothing\n'

# D13: neither secret may reach logs or process inspection.
as_user podman inspect jev >"$work/jev-inspect.json"
as_user podman inspect engineserv-postgres >"$work/jev-postgres-inspect.json"
ps auxww >"$work/jev-processes.txt"
{ cat /proc/[0-9]*/environ 2>/dev/null || true; } | tr '\0' '\n' >"$work/jev-environments.txt"
[[ -s $work/jev-environments.txt ]] || fail 'no process environment was read'
journalctl --no-pager >"$work/jev-journal.txt" || fail 'reading the journal failed'
for log in "${play_logs[@]}" "$work/jev-inspect.json" "$work/jev-postgres-inspect.json" "$work/jev-processes.txt" "$work/jev-environments.txt" "$work/jev-journal.txt"; do
  if grep -Fq -f "$jev_secrets" "$log"; then fail "a Jev secret is in $log"; fi
done
printf 'PASS 63 Jev secrets absent from logs and process state\n'

# The daily purge. Each unit file is read back from where the role put it.
purge_service=/etc/systemd/system/jev-purge.service
run_unit=/home/pgtest/.config/systemd/user/jev-purge-run.service
recorded() { sed -n 's/^backup_last_success_timestamp_seconds{stage="purge",target="jev"} //p' "$record"; }
limit() { sed -n 's/^backup_max_age_seconds{stage="purge",target="jev"} //p' "$record"; }
purge_started() { systemctl show -p ExecMainStartTimestampMonotonic --value jev-purge.service; }
timer_is_on() {
  [[ $(systemctl is-enabled jev-purge.timer) == enabled && $(systemctl is-active jev-purge.timer) == active ]]
}
# End a purge that is waiting for its next try.
purge_quiet() { systemctl stop jev-purge.service; systemctl reset-failed jev-purge.service 2>/dev/null || true; }
purge_ran() {
  local log=$1
  purge_play "$log" pgtest -e "@$jev_new" || { tail -n 60 "$log" >&2; fail "the purge run failed: $log"; }
}
would_purge() { grep -Fq '"msg": "Would run jev-purge.service once"' "$1"; }

# Purge D7: a dry run without the account names the purge and changes nothing.
purge_play "$work/purge-check-fresh.log" pgcheck --check -e "@$jev_new" || fail 'fresh purge dry run failed'
would_purge "$work/purge-check-fresh.log" || fail 'the fresh dry run did not name the purge'
if id pgcheck >/dev/null 2>&1 || [[ -e /home/pgcheck ]]; then fail 'the fresh purge dry run made the account'; fi
no_purge 'dry run'

# Purge D1: the first run leaves a timer for 04:20 and a record made by a real purge.
first_start=$(date +%s)
purge_ran "$work/purge-first.log"
timer_is_on || fail 'the purge timer is not enabled and active'
[[ $(systemctl show -p NextElapseUSecRealtime --value jev-purge.timer) == *' 04:20:00 '* ]] || fail 'the next purge is not at 04:20'
(( $(recorded) >= first_start && $(recorded) <= $(date +%s) )) || fail 'the recorded time is not from this run'
[[ $(limit) == 259200 ]] || fail 'the recorded limit differs'
printf 'PASS 65 the first run purges and records it\n'

# Purge D2.
before=$(purge_started),$(recorded)
purge_ran "$work/purge-second.log"
expect_recap "$work/purge-second.log" 'changed=0.*failed=0' 'the second purge run changed'
[[ $(purge_started),$(recorded) == "$before" ]] || fail 'the second run purged'
printf 'PASS 66 a second run runs no purge\n'
purge_play "$work/purge-check-finished.log" pgtest --check -e "@$jev_new" || fail 'finished purge dry run failed'
if would_purge "$work/purge-check-finished.log"; then fail 'the dry run of a finished setup named the purge'; fi
expect_recap "$work/purge-check-finished.log" 'changed=0.*failed=0' 'the finished purge dry run predicted a change'
printf 'PASS 67 a dry run names the purge only when it is owed\n'

# Purge D3: only the record past 90 days loses its text.
jev_sql "INSERT INTO records (received_at, caller, outcome, body, raw_reply, error) VALUES
  (now() - interval '91 days', 'purge-old', 'error', 'old body', 'old reply', 'made up'),
  (now() - interval '89 days', 'purge-new', 'error', 'new body', 'new reply', 'made up');" >"$work/purge-rows.log"
before=$(recorded)
sleep 1
systemctl start jev-purge.service || fail 'the purge failed'
[[ $(jev_sql "SELECT string_agg(caller || ':' || coalesce(body, '-') || ':' || coalesce(raw_reply, '-'), ',' ORDER BY caller) FROM records WHERE caller LIKE 'purge-%';") == 'purge-new:new body:new reply,purge-old:-:-' ]] || fail 'the purge cleared the wrong records'
(( $(recorded) > before )) || fail 'the recorded time is not newer'
printf 'PASS 68 only the old record loses its text\n'

# Purge D4: a failed purge is not recorded.
right_pgpass=$(cat /run/openbao-files/jev-migrate/pgpass)
set_migrate_pgpass() {
  rm -f /run/openbao-files/jev-migrate/pgpass
  printf '%s\n' "$1" >/run/openbao-files/jev-migrate/pgpass
  chown "$((subuid + 10000))" /run/openbao-files/jev-migrate/pgpass
  chmod 0400 /run/openbao-files/jev-migrate/pgpass
}
wrong_pgpass='127.0.0.1:5432:jev:jev_migrate:wrong'
set_migrate_pgpass "$wrong_pgpass"
before=$(recorded)
sleep 1
if systemctl start jev-purge.service; then fail 'a purge with a wrong password succeeded'; fi
[[ $(recorded) == "$before" ]] || fail 'a failed purge was recorded'
purge_quiet
set_migrate_pgpass "$right_pgpass"
printf 'PASS 69 a failed purge is not recorded\n'

# Purge D5: changed files, from a copy of the project with other templates. Its purge runs podman
# through a stand-in that writes its arguments into the unit's journal.
printf '#!/bin/sh\nprintf "%%s " "$@"\nprintf "\\n"\nexec /usr/bin/podman "$@"\n' >"$work/bin/podman-stand-in"
chmod 0755 "$work/bin/podman-stand-in"
cp -a . "$work/copy"
copy_templates=$work/copy/roles/engineserv/templates
sed -i "s|/usr/bin/podman run |$work/bin/podman-stand-in run |; s/statement_timeout=5min/statement_timeout=4min/" "$copy_templates/jev-purge-run.service.j2"
copy_ran() {
  local status=0
  pushd "$work/copy" >/dev/null
  purge_play "$1" pgtest -e "@$jev_new" "${@:2}" || status=$?
  popd >/dev/null
  return "$status"
}
# Exactly one purge container since a time, and it had the given setting.
one_run_with() {
  local runs
  journalctl --sync
  runs=$(journalctl --no-pager -o cat "_UID=$(id -u pgtest)" _SYSTEMD_USER_UNIT=jev-purge-run.service --since "@$1" | grep -F -- '--name jev-purge ' || true)
  [[ -n $runs && $runs != *$'\n'* && $runs == *"statement_timeout=$2 "* ]] || fail "not one purge with statement_timeout=$2: $runs"
}
sleep 1
since=$(date +%s)
copy_ran "$work/purge-changed.log" || fail 'the changed purge run failed'
grep -Fq 'statement_timeout=4min' "$run_unit" || fail 'the changed file was not written'
one_run_with "$since" 4min
(( $(recorded) >= since )) || fail 'the changed purge was not recorded'

sed -i 's/statement_timeout=4min/statement_timeout=3min/' "$copy_templates/jev-purge-run.service.j2"
set_migrate_pgpass "$wrong_pgpass"
before=$(recorded)
message='engineserv: the purge did not succeed; see journalctl -u jev-purge.service'
sleep 1
for attempt in first second; do
  if copy_ran "$work/purge-wrong-$attempt.log" -e engineserv_jev_purge_seconds=20; then fail "the $attempt run with a wrong password succeeded"; fi
  expect_failure "$work/purge-wrong-$attempt.log" "$message"
done
grep -Fq 'statement_timeout=3min' "$run_unit" || fail 'the failing run did not write the file'
[[ $(recorded) == "$before" ]] || fail 'a failed purge was recorded after a change'
purge_quiet
set_migrate_pgpass "$right_pgpass"
copy_ran "$work/purge-owed.log" || fail 'the owed purge did not run'
(( $(recorded) > before )) || fail 'the owed purge was not recorded'

sed -i 's/ 259200$/ 345600/' "$copy_templates/jev-purge.service.j2"
sleep 1
copy_ran "$work/purge-limit.log" || fail 'the run with another limit failed'
[[ $(limit) == 345600 ]] || fail "the record does not show the new limit: $(limit)"

cp "$run_unit" "$work/right-run.service"
sed -i 's/statement_timeout=3min/statement_timeout=1min/' "$run_unit"
as_user systemctl --user daemon-reload
sleep 1
cp "$work/right-run.service" "$run_unit"
written=$(stat -c %y "$run_unit")
since=$(date +%s)
copy_ran "$work/purge-broken-off.log" || fail 'the run after a broken-off one failed'
[[ $(stat -c %y "$run_unit") == "$written" ]] || fail 'the right file was written again'
one_run_with "$since" 3min
printf 'PASS 70 a changed purge runs once with its new setting\n'
sleep 1
purge_ran "$work/purge-restored.log"
grep -Fq 'statement_timeout=5min' "$run_unit" || fail "the role's own file was not restored"

# Purge D6.
systemctl disable --now jev-purge.timer >"$work/timer-disable.log" 2>&1
purge_ran "$work/purge-disabled.log"
timer_is_on || fail 'the disabled timer was not enabled and started'
rm "$record"
before=$(purge_started)
sleep 1
purge_ran "$work/purge-no-record.log"
[[ -f $record && $(purge_started) != "$before" ]] || fail 'a missing record was not written by a new purge'
printf 'PASS 71 the timer and the record are put back\n'

# Purge D10: as after a boot, PostgreSQL is not there yet.
mkdir "$purge_service.d"
printf '[Service]\nRestartSec=2\n' >"$purge_service.d/driver.conf"
systemctl daemon-reload
as_user systemctl --user stop engineserv-postgres.service
before=$(recorded)
sleep 1
systemctl start --no-block jev-purge.service
sleep 15
[[ $(recorded) == "$before" ]] || fail 'a purge was recorded without PostgreSQL'
[[ $(systemctl show -p NRestarts --value jev-purge.service) != 0 ]] || fail 'the failed purge was not tried again'
as_user systemctl --user start engineserv-postgres.service
for ((i = 0; i < 90; i++)); do
  (( $(recorded) > before )) && break
  sleep 2
done
(( $(recorded) > before )) || fail 'no record arrived after PostgreSQL came back'
rm -r "$purge_service.d"
systemctl daemon-reload
printf 'PASS 72 a purge missed at boot is tried again\n'

# Purge D9.
as_user podman inspect jev engineserv-postgres >"$work/purge-inspect.json"
ps auxww >"$work/purge-processes.txt"
journalctl --no-pager >"$work/purge-journal.txt" || fail 'reading the journal failed'
for log in "${play_logs[@]}" "$work/purge-inspect.json" "$work/purge-processes.txt" "$work/purge-journal.txt"; do
  if grep -Fq -f "$jev_secrets" "$log"; then fail "a Jev secret is in $log"; fi
done
if as_user podman container exists jev-purge; then
  fail 'a purge container was left'
else
  [[ $? == 1 ]] || fail 'container existence check failed'
fi
printf 'PASS 73 no password shown and no purge container left\n'
printf 'engineserv-postgres driver: all cases passed\n'
