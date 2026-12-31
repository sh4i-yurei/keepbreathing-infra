#!/usr/bin/env bash
set -euo pipefail

source tests/lib/undo.sh
source tests/lib/runner.sh

fail() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
if id -u pgtest >/dev/null 2>&1; then fail 'pgtest already exists'; fi
if id -u pgcheck >/dev/null 2>&1; then fail 'pgcheck already exists'; fi
if [[ -e /srv/pgtest-data || -L /srv/pgtest-data ]]; then fail '/srv/pgtest-data already exists'; fi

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
printf 'engineserv-postgres driver: all cases passed\n'
