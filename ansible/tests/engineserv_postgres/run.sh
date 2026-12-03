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
python3 - "$vars_file" "$pass_dir/.pgpass" <<'PY'
import base64
import hashlib
import hmac
import json
import pathlib
import secrets
import sys

def verifier(password, salt):
    salted = hashlib.pbkdf2_hmac('sha256', password.encode(), salt, 4096)
    client = hmac.new(salted, b'Client Key', 'sha256').digest()
    stored = hashlib.sha256(client).digest()
    server = hmac.new(salted, b'Server Key', 'sha256').digest()
    enc = lambda value: base64.b64encode(value).decode()
    return f'SCRAM-SHA-256$4096:{enc(salt)}${enc(stored)}:{enc(server)}'

names = ('engine_migrate', 'engine_runtime', 'engine_inbox', 'engine_backup')
passwords = {name: secrets.token_urlsafe(24) for name in names}
passwords['engine_runtime'] = 'engineserv-golden-vector-2026'
values = {name: verifier(passwords[name], secrets.token_bytes(16)) for name in names}
values['engine_runtime'] = 'SCRAM-SHA-256$4096:9sQF7GUrv6Ab5t5/byJlZg==$W6LKiO5KrkehVEiBEy8nfFmcycQvsmn4AOrZYXbpUIE=:Nqd3cJNIKRalIW8KFbHD92piwCdOm7P2/o9bv0orVNs='
pathlib.Path(sys.argv[1]).write_text(json.dumps({'engineserv_database_verifiers': values}))
pathlib.Path(sys.argv[2]).write_text(''.join(f'127.0.0.1:5432:engine:{name}:{passwords[name]}\n' for name in names))
PY
chmod 0600 "$vars_file" "$pass_dir/.pgpass"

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
psql_tcp() {
  local account=$1 password_file=${2:-.pgpass}
  as_user podman run --rm --network host \
    --volume "$pass_dir:/pass:ro,Z" --env "PGPASSFILE=/pass/$password_file" \
    "$image" psql -X -A -t -w -h 127.0.0.1 -p 5432 -U "$account" -d engine -c 'select 1'
}
expect_failure() {
  local log=$1 expected=$2
  if [[ ! -f $log ]] || ! grep -Fq -- "$expected" "$log"; then fail "missing failure: $expected"; fi
}
expect_full_failure() {
  local log=$1 expected=$2
  if [[ ! -f $log ]] || ! grep -Fxq -- "$expected" "$log"; then fail "missing failure: $expected"; fi
}
expect_recap() {
  grep -Eq "localhost[[:space:]]+:.*$2" "$1" || fail "$3"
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
    *[f'Would create login {name}' for name in ('engine_migrate', 'engine_runtime', 'engine_inbox', 'engine_backup')],
    'Would create the database engine owned by engine_migrate',
    'Would grant CONNECT on engine to the four logins only',
    'Would create the vector extension in engine',
    'Would forward tailnet TCP 5432 to 127.0.0.1:5432',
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

play role "$work/initial.log" pgtest || fail 'first PostgreSQL role run failed'
[[ $(cat /srv/pgtest-data/postgres/18/docker/PG_VERSION) == 18 ]] || fail 'PostgreSQL version marker differs'
[[ $(stat -c %a /srv/pgtest-data/postgres) == 700 ]] || fail 'data folder mode differs'
[[ -z $(find /srv/pgtest-data/postgres ! -user pgtest -print -quit) ]] || fail 'cluster owner differs'
[[ $(stat -c '%U:%G:%a' /home/pgtest/.config/engineserv/pg_hba.conf) == pgtest:pgtest:600 ]] || fail 'pg_hba.conf ownership or mode differs'
[[ $(stat -c %a /home/pgtest/.config/engineserv) == 700 ]] || fail 'private config folder mode differs'
[[ $(as_user systemctl --user is-active engineserv-pod.service) == active ]] || fail 'pod is not active'
[[ $(printf "SELECT extversion FROM pg_extension WHERE extname='vector';\n" | psql_local -d engine) == 0.8.7 ]] || fail 'vector version differs'
[[ $(cat "$FAKE_TAILSCALE_CALLS") == 'serve --bg --yes --tcp=5432 tcp://127.0.0.1:5432' ]] || fail 'Tailscale call differs'
printf 'PASS 14 first PostgreSQL run\n'

for account in engine_migrate engine_runtime engine_inbox engine_backup; do
  [[ $(psql_tcp "$account") == 1 ]] || fail "$account cannot log in"
done
printf "SELECT rolname || '|' || rolpassword FROM pg_authid WHERE rolname LIKE 'engine_%%' ORDER BY rolname;\n" | psql_local >"$work/stored-roles.txt"
python3 - "$vars_file" "$work/stored-roles.txt" <<'PY' || fail 'stored verifiers differ'
import json, pathlib, sys
expected = json.loads(pathlib.Path(sys.argv[1]).read_text())['engineserv_database_verifiers']
actual = dict(line.split('|', 1) for line in pathlib.Path(sys.argv[2]).read_text().splitlines())
assert actual == expected
PY
printf '127.0.0.1:5432:engine:engine_runtime:wrong-password\n' >"$pass_dir/wrong.pgpass"
chown pgtest:pgtest "$pass_dir/wrong.pgpass"
chmod 0600 "$pass_dir/wrong.pgpass"
if psql_tcp engine_runtime wrong.pgpass >"$work/wrong-refused.log" 2>&1; then fail 'wrong password was accepted'; fi
expect_full_failure "$work/wrong-refused.log" 'psql: error: connection to server at "127.0.0.1", port 5432 failed: FATAL:  password authentication failed for user "engine_runtime"'
for account in nobody postgres; do
  if psql_tcp "$account" >"$work/$account-refused.log" 2>&1; then fail "$account logged in over TCP"; fi
  expect_full_failure "$work/$account-refused.log" "psql: error: connection to server at \"127.0.0.1\", port 5432 failed: FATAL:  no pg_hba.conf entry for host \"127.0.0.1\", user \"$account\", database \"engine\", no encryption"
done
printf "CREATE ROLE intruder LOGIN PASSWORD 'throwaway-intruder';\n" | psql_local >"$work/intruder-create.log"
if psql_tcp intruder >"$work/intruder-refused.log" 2>&1; then fail 'intruder logged in over TCP'; fi
expect_full_failure "$work/intruder-refused.log" 'psql: error: connection to server at "127.0.0.1", port 5432 failed: FATAL:  no pg_hba.conf entry for host "127.0.0.1", user "intruder", database "engine", no encryption'
printf 'PASS 15 four logins and TCP refusals\n'

[[ $(as_user podman run --rm --pod engineserv "$image" pg_isready -h 127.0.0.1 -p 5432) == '127.0.0.1:5432 - accepting connections' ]] || fail 'pod readiness differs'
printf 'PASS 16 engine pod slot\n'

play role "$work/check-existing.log" pgtest --check || fail 'existing check-mode run failed'
if grep -Fq '"msg": "Would ' "$work/check-existing.log"; then fail 'existing check mode predicted change'; fi
expect_recap "$work/check-existing.log" 'changed=0.*failed=0' 'existing check mode changed'
printf 'PASS 17 existing account rehearsal\n'

printf 'CREATE TABLE driver_row (id integer); INSERT INTO driver_row VALUES (7);\n' | psql_local -d engine >"$work/table.log"
marker_before=$(stat -c %Y /srv/pgtest-data/postgres/18/docker/PG_VERSION)
stop_start=$(date +%s)
as_user systemctl --user stop engineserv-pod.service
(( $(date +%s) - stop_start <= 60 )) || fail 'PostgreSQL exceeded its stop timeout'
as_user journalctl --user -u engineserv-postgres.service --no-pager -n 30 >"$work/shutdown.log"
grep -Fq 'database system is shut down' "$work/shutdown.log" || fail 'PostgreSQL did not shut down cleanly'
as_user podman create --name engineserv-postgres "$image" >"$work/stale-id"
play role "$work/stale.log" pgtest || fail 'stale container replacement failed'
expect_recap "$work/stale.log" 'changed=[1-9][0-9]*.*failed=0' 'stale container replacement reported no change'
[[ $(printf 'SELECT id FROM driver_row;\n' | psql_local -d engine) == 7 ]] || fail 'row did not survive restart'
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

cp "$pass_dir/.pgpass" "$pass_dir/old.pgpass"
chown pgtest:pgtest "$pass_dir/old.pgpass"
declare -A verifier_before
for account in engine_migrate engine_runtime engine_inbox engine_backup; do
  verifier_before[$account]=$(printf "SELECT rolpassword FROM pg_authid WHERE rolname = '$account';\n" | psql_local)
done
cp "$vars_file" "$work/pre-rotation-vars.json"
python3 - "$vars_file" "$pass_dir/.pgpass" <<'PY' || fail 'could not rotate test verifier'
import base64, hashlib, hmac, json, pathlib, secrets, sys
path = pathlib.Path(sys.argv[1])
data = json.loads(path.read_text())
password = secrets.token_urlsafe(24)
salt = secrets.token_bytes(16)
salted = hashlib.pbkdf2_hmac('sha256', password.encode(), salt, 4096)
enc = lambda value: base64.b64encode(value).decode()
stored = hashlib.sha256(hmac.new(salted, b'Client Key', 'sha256').digest()).digest()
server = hmac.new(salted, b'Server Key', 'sha256').digest()
data['engineserv_database_verifiers']['engine_inbox'] = f'SCRAM-SHA-256$4096:{enc(salt)}${enc(stored)}:{enc(server)}'
path.write_text(json.dumps(data))
pgpass = pathlib.Path(sys.argv[2])
pgpass.write_text(''.join(line if ':engine_inbox:' not in line else '127.0.0.1:5432:engine:engine_inbox:' + password + '\n' for line in pgpass.read_text().splitlines(keepends=True)))
PY
chmod 0600 "$vars_file" "$pass_dir/.pgpass"
play role "$work/rotate.log" pgtest || fail 'verifier rotation failed'
expect_recap "$work/rotate.log" 'changed=[1-9][0-9]*.*failed=0' 'verifier rotation reported no change'
[[ $(psql_tcp engine_inbox) == 1 ]] || fail 'rotated login refused new password'
if psql_tcp engine_inbox old.pgpass >"$work/old-refused.log" 2>&1; then fail 'rotated login accepted its old password'; fi
expect_failure "$work/old-refused.log" 'FATAL:  password authentication failed for user "engine_inbox"'
for account in engine_migrate engine_runtime engine_backup; do
  [[ $(printf "SELECT rolpassword FROM pg_authid WHERE rolname = '$account';\n" | psql_local) == "${verifier_before[$account]}" ]] || fail "$account verifier changed during inbox rotation"
done
[[ $(printf "SELECT rolpassword FROM pg_authid WHERE rolname = 'engine_inbox';\n" | psql_local) != "${verifier_before[engine_inbox]}" ]] || fail 'inbox verifier did not rotate'
printf 'PASS 20 one login rotated\n'

as_user podman logs engineserv-postgres >"$work/container.log" 2>&1
as_user journalctl --user -u engineserv-postgres.service --no-pager >"$work/journal.log" 2>&1
python3 - "$vars_file" "$work/pre-rotation-vars.json" "${play_logs[@]}" "$work/container.log" "$work/journal.log" <<'PY' || fail 'database verifier or test password leaked'
import json, pathlib, sys
values = list(json.loads(pathlib.Path(sys.argv[1]).read_text())['engineserv_database_verifiers'].values())
values += list(json.loads(pathlib.Path(sys.argv[2]).read_text())['engineserv_database_verifiers'].values())
values.append('engineserv-golden-vector-2026')
for name in sys.argv[3:]:
    text = pathlib.Path(name).read_text()
    assert not any(value in text for value in values), name
PY
printf 'PASS 21 no verifier or test password in logs\n'

pod_address=$(as_user podman exec engineserv-postgres cat /proc/net/fib_trie | python3 -c 'import re,sys; text=sys.stdin.read(); addresses=re.findall(r"\|-- (\d+\.\d+\.\d+\.\d+)\n\s*/32 host LOCAL",text); print(next(a for a in addresses if not a.startswith("127.")))')
if as_user podman run --rm --pod engineserv "$image" psql -X -A -t -w -h "$pod_address" -p 5432 -U engine_runtime -d engine -c 'select 1' >"$work/nonloopback.log" 2>&1; then fail 'pod non-loopback address accepted PostgreSQL'; fi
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

printf 'ALTER ROLE engine_backup CREATEDB;\n' | psql_local >"$work/alter.log"
if play postgres-verify "$work/createdb.log" pgtest; then fail 'CREATEDB drift was accepted'; fi
expect_failure "$work/createdb.log" 'engineserv: login engine_backup has rolcreatedb'
printf 'ALTER ROLE engine_backup NOCREATEDB;\nDROP EXTENSION vector;\n' | psql_local -d engine >"$work/drift-reset.log"
if play postgres-verify "$work/no-vector.log" pgtest; then fail 'missing vector was accepted'; fi
expect_failure "$work/no-vector.log" 'engineserv: the vector extension in engine is not version 0.8.7'
printf 'PASS 24 PostgreSQL verify catches drift\n'

play role "$work/repaired.log" pgtest || fail 'vector repair failed'
[[ $(printf "SELECT extversion FROM pg_extension WHERE extname='vector';\n" | psql_local -d engine) == 0.8.7 ]] || fail 'vector repair did not restore 0.8.7'
printf 'PASS 25 vector repair\n'
printf 'engineserv-postgres driver: all cases passed\n'
