#!/usr/bin/env bash
unmount_holders() (
  local point=$1 device inode found path pid kind comm backing
  local -a other_mountinfos=()
  local -A comms=()
  shopt -s nullglob
  device=$(stat -c %d -- "$point" 2>/dev/null) || device=
  if [[ -n $device ]]; then
    while read -r found path; do
      [[ $found == "$device" ]] || continue
      pid=${path#/proc/}
      pid=${pid%%/*}
      kind=${path#"/proc/$pid/"}
      kind=${kind%%/*}
      if [[ -z ${comms[$pid]+x} ]]; then
        read -r comm 2>/dev/null <"/proc/$pid/comm" || continue
        comms[$pid]=$comm
      fi
      printf 'holder pid=%s comm=%s via=%s\n' "$pid" "${comms[$pid]}" "$kind"
    done < <(stat -L -c '%d %n' /proc/[0-9]*/cwd /proc/[0-9]*/root /proc/[0-9]*/exe /proc/[0-9]*/fd/* 2>/dev/null || true)
  fi
  while read -r path; do
    pid=${path#/proc/}
    pid=${pid%%/*}
    if [[ -z ${comms[$pid]+x} ]]; then
      read -r comm 2>/dev/null <"/proc/$pid/comm" || continue
      comms[$pid]=$comm
    fi
    printf 'holder pid=%s comm=%s via=map\n' "$pid" "${comms[$pid]}"
  done < <(grep -lF -- "$point/" /proc/[0-9]*/maps 2>/dev/null || true)
  findmnt -R -- "$point" 2>/dev/null || true
  inode=$(stat -L -c %i /proc/self/ns/mnt 2>/dev/null) || inode=
  if [[ -n $inode ]]; then
    while read -r found path; do
      [[ $found == "$inode" ]] && continue
      pid=${path#/proc/}
      pid=${pid%%/*}
      other_mountinfos+=("/proc/$pid/mountinfo")
    done < <(stat -L -c '%i %n' /proc/[0-9]*/ns/mnt 2>/dev/null || true)
    if (( ${#other_mountinfos[@]} )); then
      while read -r path; do
        pid=${path#/proc/}
        pid=${pid%%/*}
        read -r comm 2>/dev/null <"/proc/$pid/comm" || continue
        printf 'namespace pid=%s comm=%s\n' "$pid" "$comm"
      done < <(grep -lF -- "$point" "${other_mountinfos[@]}" 2>/dev/null || true)
    fi
  fi
  while read -r path backing; do
    [[ $backing == "$point/"* ]] || continue
    printf 'loop device=%s backing=%s\n' "$path" "$backing"
  done < <(losetup --list --noheadings -o NAME,BACK-FILE 2>/dev/null || true)
)

unmount_wait() {
  local point=$1 try err
  err=$(mktemp)
  for ((try = 1; try <= 50; try++)); do
    if umount "$point" 2>"$err"; then rm -f "$err"; return 0; fi
    printf 'unmount %s: try %d failed: %s\n' "$point" "$try" "$(cat "$err")" >&2
    unmount_holders "$point" >&2 || true
    sleep 0.2
  done
  rm -f "$err"
  printf 'unmount %s: still mounted after 50 tries\n' "$point" >&2
  return 1
}
