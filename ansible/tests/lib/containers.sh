#!/usr/bin/env bash
# Checks that a run unit leaves no container behind. Each function takes <as>, the name of the
# driver's function that runs a command as the unit's account, such as as_bs.

# Prints the id of every container the account has, running or not.
container_ids() { "$1" podman ps -a --no-trunc -q | sort; }

# container_orphan <as> <service> <run unit> [<held file>]
# Starts <service>, waits for its run unit's container, and kills the unit's podman and the
# container's conmon. Podman removes a --rm container from one of those two, so afterwards only
# the unit's own ExecStopPost= can remove it. With a held file, which the driver has created once
# the run is held, it first waits for that, so a unit with two podman lines is caught
# in the one that hangs. Returns 0 once the service has failed and the run unit reports the kill.
container_orphan() {
  local as=$1 service=$2 run_unit=$3 held=${4:-} before start id='' main='' conmon='' attempt result
  before=$(container_ids "$as") || return
  if [[ -n $held ]]; then rm -f -- "$held"; fi
  systemctl start "$service" &
  start=$!
  for ((attempt = 0; attempt < 240; attempt++)); do
    if [[ -z $held || -e $held ]]; then
      id=$(comm -13 <(printf '%s\n' "$before") <(container_ids "$as"))
      main=$("$as" systemctl --user show "$run_unit" -p MainPID --value)
      conmon=$("$as" podman inspect --format '{{.State.ConmonPid}}' "${id:-none}" 2>/dev/null) || conmon=
      if [[ $id =~ ^[0-9a-f]{64}$ && $main =~ ^[1-9][0-9]*$ && $conmon =~ ^[1-9][0-9]*$ ]]; then break; fi
    fi
    sleep 0.25
  done
  if ((attempt == 240)); then
    printf '%s: no running container found: id=[%s] main=[%s] conmon=[%s]\n' "$run_unit" "$id" "$main" "$conmon" >&2
    return 1
  fi
  kill -KILL "$main" "$conmon" || return
  if wait "$start"; then
    printf '%s: succeeded although its podman was killed\n' "$service" >&2
    return 1
  fi
  result=$("$as" systemctl --user show "$run_unit" -p Result --value) || return
  if [[ $result != signal ]]; then
    printf '%s: result is %s, not signal\n' "$run_unit" "$result" >&2
    return 1
  fi
}
