#!/usr/bin/env bash
set -euo pipefail

# Run as root on a disposable CI runner.
if id -u esdtest >/dev/null 2>&1; then
  echo 'ASSERTION FAILED: esdtest already exists' >&2
  exit 1
fi

work=$(mktemp -d -t engineserv-host.XXXXXXXXXX)
images=()
mounts=()
cleanup() {
  local point image device output
  for point in "${mounts[@]}"; do
    if mountpoint -q "$point"; then umount "$point"; fi
    python3 - "$point" <<'PY'
import pathlib
import sys
path = pathlib.Path('/etc/fstab')
point = sys.argv[1]
path.write_text(''.join(line for line in path.read_text().splitlines(keepends=True)
                        if len(line.split()) < 2 or line.split()[1] != point))
PY
  done
  for image in "${images[@]}"; do
    while IFS= read -r device; do
      if [[ -n $device ]]; then losetup -d "$device"; fi
    done < <(losetup -l -n -O NAME -j "$image")
  done
  if id -u esdtest >/dev/null 2>&1; then
    output=$(userdel -r esdtest 2>&1) || { echo "$output" >&2; return 1; }
    if [[ -n $output && $output != 'userdel: esdtest mail spool (/var/mail/esdtest) not found' ]]; then
      echo "$output" >&2
      return 1
    fi
  fi
  rm -r "$work"
}
trap cleanup EXIT

fail() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
hash_fstab() { sha256sum /etc/fstab | cut -d' ' -f1; }
fstab_count() { awk -v point="$1" '$2 == point { n++ } END { print n+0 }' /etc/fstab; }
uuid_of() { blkid --cache-file /dev/null --match-tag UUID --output value "$1"; }
type_of() { blkid --cache-file /dev/null --match-tag TYPE --output value "$1"; }
register_image() { images+=("$1"); }
attach() { attach_result=$(losetup --find --show "$1"); }
new_disk() {
  local name=$1 filesystem=$2
  disk_image="$work/$name.img"
  disk_point="$work/$name"
  truncate -s 512M "$disk_image"
  register_image "$disk_image"
  mkdir "$disk_point"
  mounts+=("$disk_point")
  case $filesystem in
    xfs) mkfs.xfs -f "$disk_image" >"$work/$name-mkfs.log" ;;
    ext4) mkfs.ext4 -q -F "$disk_image" >"$work/$name-mkfs.log" 2>&1 ;;
    blank) ;;
  esac
  attach "$disk_image"
  disk_device=$attach_result
  if [[ $filesystem != blank ]]; then disk_uuid=$(uuid_of "$disk_image"); fi
}
play() {
  local file=$1 uuid=$2 point=$3 log=$4
  shift 4
  ansible-playbook -i localhost, "tests/engineserv_host/$file.yml" \
    -e "engineserv_data_uuid=$uuid" -e "engineserv_data_mount_point=$point" "$@" >"$log" 2>&1
}
recap() { grep -Eq "localhost[[:space:]]+:.*$2" "$1" || fail "$3"; }
task_result() {
  python3 - "$1" "$2" "$3" <<'PY'
import pathlib
import sys
text = pathlib.Path(sys.argv[1]).read_text()
start = text.index("TASK [engineserv : " + sys.argv[2] + "]")
end = text.find("\nTASK [", start + 1)
section = text[start:end if end >= 0 else None]
assert sys.argv[3] + ": [localhost]" in section.splitlines(), section
PY
}
check_failure() {
  local file=$1 uuid=$2 point=$3 expected=$4 log=$5 actual
  if play "$file" "$uuid" "$point" "$log"; then fail "$file unexpectedly passed"; fi
  actual=$(python3 - "$log" <<'PY'
import json
import pathlib
import sys
for line in pathlib.Path(sys.argv[1]).read_text().splitlines():
    if line.startswith('fatal: [localhost]: FAILED! => '):
        print(json.loads(line.split(' => ', 1)[1]).get('msg', ''))
        break
PY
)
  [[ $actual == "$expected" ]] || fail "expected <$expected>, got <$actual>"
}
set_fstab_options_without_nofail() {
  python3 - "$1" <<'PY'
import pathlib
import sys
path = pathlib.Path('/etc/fstab')
point = sys.argv[1]
lines = []
for line in path.read_text().splitlines(keepends=True):
    fields = line.split()
    if len(fields) >= 4 and fields[1] == point:
        fields[3] = ','.join(option for option in fields[3].split(',') if option != 'nofail')
        line = '\t'.join(fields) + '\n'
    lines.append(line)
path.write_text(''.join(lines))
PY
}

ansible-playbook -i localhost, tests/engineserv_host/account.yml -e engineserv_container_user=esdtest >"$work/account-first.log" 2>&1 || fail 'account setup failed'
id esdtest >/dev/null
for file in /etc/subuid /etc/subgid; do
  [[ $(grep -c '^esdtest:' "$file") == 1 ]] || fail "$file needs one esdtest entry"
done
ansible-playbook -i localhost, tests/engineserv_host/account.yml -e engineserv_container_user=esdtest >"$work/account-second.log" 2>&1 || fail 'account second run failed'
recap "$work/account-second.log" 'changed=0.*failed=0' 'account second run changed'
echo 'PASS account and subordinate IDs converge'

new_disk data xfs
data_image=$disk_image data_point=$disk_point data_device=$disk_device data_uuid=$disk_uuid
mount "$data_device" "$data_point"
printf 'original data\n' >"$data_point/proof"
umount "$data_point"
play data-disk "$data_uuid" "$data_point" "$work/data-first.log" || { tail -30 "$work/data-first.log"; fail 'data disk setup failed'; }
[[ $(cat "$data_point/proof") == 'original data' ]] || fail 'data disk proof changed'
[[ $(fstab_count "$data_point") == 1 ]] || fail 'data disk fstab count'
awk -v point="$data_point" -v source="UUID=$data_uuid" '$1 == source && $2 == point && $3 == "xfs" && $4 == "defaults,nofail" && $5 == 0 && $6 == 0 { ok++ } END { exit ok != 1 }' /etc/fstab || fail 'data disk fstab fields'
play data-disk "$data_uuid" "$data_point" "$work/data-second.log" || fail 'data disk second run failed'
recap "$work/data-second.log" 'changed=0.*failed=0' 'data disk second run changed'
echo 'PASS XFS proof, UUID fstab and second run'

before=$(hash_fstab)
for file in data-disk verify; do
  play "$file" "$data_uuid" "$data_point" "$work/data-check-$file.log" --check || fail "mounted check $file failed"
  recap "$work/data-check-$file.log" 'changed=0.*failed=0' "mounted check $file changed"
done
task_result "$work/data-check-data-disk.log" 'data-disk | Mount the data disk by its filesystem UUID without blocking boot if it is absent' ok
[[ $(cat "$data_point/proof") == 'original data' && $(hash_fstab) == "$before" ]] || fail 'mounted check changed stored state'
echo 'PASS mounted disk check mode is unchanged'

new_disk blank blank
before=$(hash_fstab)
missing=$(uuidgen)
check_failure data-disk "$missing" "$disk_point" "engineserv: no filesystem has UUID $missing; attach EngineServ's data disk before running this role" "$work/missing.log"
[[ -z $(type_of "$disk_device" || :) ]] || fail 'blank disk was formatted'
if mountpoint -q "$disk_point"; then fail 'blank disk was mounted'; fi
[[ $(hash_fstab) == "$before" ]] || fail 'missing UUID changed fstab'
echo 'PASS missing UUID is refused without formatting'

new_disk ext4 ext4
ext4_device=$disk_device ext4_point=$disk_point ext4_uuid=$disk_uuid
mount "$ext4_device" "$ext4_point"
printf 'original data\n' >"$ext4_point/proof"
umount "$ext4_point"
before=$(hash_fstab)
check_failure data-disk "$ext4_uuid" "$ext4_point" "engineserv: the filesystem with UUID $ext4_uuid is ext4, not xfs" "$work/ext4.log"
[[ $(type_of "$ext4_device") == ext4 && $(hash_fstab) == "$before" ]] || fail 'ext4 disk or fstab changed'
mount "$ext4_device" "$ext4_point"
[[ $(cat "$ext4_point/proof") == 'original data' ]] || fail 'ext4 proof changed'
umount "$ext4_point"
echo 'PASS ext4 disk and proof are preserved'

duplicate_a_image=$work/duplicate-a.img
duplicate_a_point=$work/duplicate-a
truncate -s 512M "$duplicate_a_image"
mkfs.xfs -f "$duplicate_a_image" >"$work/duplicate-a-mkfs.log"
duplicate_uuid=$(uuid_of "$duplicate_a_image")
register_image "$duplicate_a_image"
mkdir "$duplicate_a_point"
mounts+=("$duplicate_a_point")
cp "$duplicate_a_image" "$work/duplicate-b.img"
register_image "$work/duplicate-b.img"
mkdir "$work/duplicate-b"
mounts+=("$work/duplicate-b")
attach "$duplicate_a_image"
new_disk unrelated xfs
attach "$work/duplicate-b.img"
before=$(hash_fstab)
expected="engineserv: 2 filesystems have UUID $duplicate_uuid; detach every copy but EngineServ's data disk"
check_failure data-disk "$duplicate_uuid" "$duplicate_a_point" "$expected" "$work/duplicate-setup.log"
check_failure verify "$duplicate_uuid" "$duplicate_a_point" "$expected" "$work/duplicate-verify.log"
if mountpoint -q "$duplicate_a_point" || mountpoint -q "$work/duplicate-b"; then fail 'duplicate disk mounted'; fi
[[ $(hash_fstab) == "$before" ]] || fail 'duplicate UUID changed fstab'
echo 'PASS duplicate UUID is refused by setup and verify'

new_disk check-mode xfs
check_device=$disk_device check_point=$disk_point check_uuid=$disk_uuid
before=$(hash_fstab)
for file in data-disk verify; do
  play "$file" "$check_uuid" "$check_point" "$work/fresh-check-$file.log" --check || fail "fresh check $file failed"
  recap "$work/fresh-check-$file.log" 'failed=0' "fresh check $file failed recap"
done
task_result "$work/fresh-check-data-disk.log" 'data-disk | Mount the data disk by its filesystem UUID without blocking boot if it is absent' changed
if mountpoint -q "$check_point"; then fail 'fresh check mounted disk'; fi
[[ $(hash_fstab) == "$before" ]] || fail 'fresh check changed fstab'
echo 'PASS fresh disk check mode predicts a mount'

new_disk verify xfs
verify_point=$disk_point verify_uuid=$disk_uuid
play data-disk "$verify_uuid" "$verify_point" "$work/verify-setup.log" || fail 'verify setup failed'
umount "$verify_point"
check_failure verify "$verify_uuid" "$verify_point" "Nothing is mounted at $verify_point." "$work/verify-unmounted.log"
play data-disk "$verify_uuid" "$verify_point" "$work/verify-remount.log" || fail 'verify remount failed'
set_fstab_options_without_nofail "$verify_point"
check_failure verify "$verify_uuid" "$verify_point" "The /etc/fstab entry for $verify_point is missing nofail." "$work/verify-nofail.log"
missing=$(uuidgen)
check_failure verify "$missing" "$verify_point" "engineserv: no filesystem has UUID $missing; attach EngineServ's data disk before running this role" "$work/verify-missing.log"
echo 'PASS verify catches unmounted, missing nofail and missing UUID'

new_disk wrong-source xfs
wrong_point=$disk_point wrong_uuid=$disk_uuid wrong_device=$disk_device
play data-disk "$wrong_uuid" "$wrong_point" "$work/wrong-setup.log" || fail 'wrong-source setup failed'
umount "$wrong_point"
new_disk other-source xfs
other_device=$disk_device
mount "$other_device" "$wrong_point"
check_failure verify "$wrong_uuid" "$wrong_point" "$wrong_point has $other_device mounted, not the data disk $wrong_device." "$work/wrong-verify.log"
echo 'PASS verify refuses another mounted source'

new_disk renamed xfs
renamed_image=$disk_image renamed_point=$disk_point renamed_uuid=$disk_uuid
old_device=$disk_device
mount "$old_device" "$renamed_point"
printf 'original data\n' >"$renamed_point/proof"
umount "$renamed_point"
play data-disk "$renamed_uuid" "$renamed_point" "$work/renamed-first.log" || fail 'renamed setup failed'
umount "$renamed_point"
losetup -d "$old_device"
udevadm settle
truncate -s 512M "$work/replacement.img"
mkfs.xfs -f "$work/replacement.img" >"$work/replacement-mkfs.log"
register_image "$work/replacement.img"
losetup "$old_device" "$work/replacement.img"
attach "$renamed_image"
new_device=$attach_result
udevadm settle
[[ $new_device != "$old_device" ]] || fail 'data disk did not change kernel name'
play data-disk "$renamed_uuid" "$renamed_point" "$work/renamed-second.log" || { tail -30 "$work/renamed-second.log"; fail 'renamed disk setup failed'; }
[[ $(findmnt -n -o SOURCE --mountpoint "$renamed_point") == "$new_device" ]] || fail 'renamed disk not mounted'
[[ $(cat "$renamed_point/proof") == 'original data' ]] || fail 'renamed disk proof changed'
if findmnt -n -o TARGET --source "$old_device" | grep -q .; then fail 'replacement disk mounted'; fi
[[ $(fstab_count "$renamed_point") == 1 ]] || fail 'renamed fstab count'
awk -v point="$renamed_point" -v source="UUID=$renamed_uuid" '$1 == source && $2 == point { ok++ } END { exit ok != 1 }' /etc/fstab || fail 'renamed fstab source'
echo 'PASS disk kernel-name change preserves UUID mount and proof'

echo 'engineserv-host driver: all cases passed'
