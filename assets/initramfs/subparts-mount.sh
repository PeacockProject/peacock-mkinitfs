#!/bin/sh
# Generic discovery helpers for the Peacock nested GPT container.
#
# The Peacock installer places the OS in a GPT container that can live inside
# any block partition. The outer partition name is not part of the layout
# contract (Android calls one of them "userdata", but PeacockOS must not depend
# on that), so containers are found by probing for a GPT header instead.
#
# The outer container is mapped with `losetup -P`. Its subpartitions are then
# matched by filesystem label, not by GPT partition name or partition index.

BB=${BB:-/bin/busybox}
if [ ! -x "$BB" ]; then
  BB=busybox
fi

if ! command -v log >/dev/null 2>&1; then
  log() {
    printf '%s\n' "$*" >&2
  }
fi

peacock_discovery_log() {
  log "$*"
}

ensure_block_node() {
  local node_name="$1"
  local devspec=""
  local maj=""
  local min=""
  [ -n "$node_name" ] || return 1
  [ -b "/dev/$node_name" ] && {
    echo "/dev/$node_name"
    return 0
  }
  devspec="$($BB cat "/sys/class/block/$node_name/dev" 2>/dev/null || true)"
  case "$devspec" in
    *:*)
      maj="${devspec%:*}"
      min="${devspec#*:}"
      $BB mknod "/dev/$node_name" b "$maj" "$min" 2>/dev/null || true
      ;;
  esac
  [ -b "/dev/$node_name" ] && {
    echo "/dev/$node_name"
    return 0
  }
  return 1
}

# Emit the names of block partitions, largest first. Whole disks are excluded:
# the nested container is a partition inside a disk, never the disk itself.
# Loop/dm/ram devices are excluded because they are derived or volatile.
list_candidate_partitions() {
  local sys=""
  local name=""
  local size=""

  {
    for sys in /sys/class/block/*; do
      [ -e "$sys/partition" ] || continue
      name="${sys##*/}"
      case "$name" in
        loop*|dm-*|ram*|zram*|fd*|sr*) continue ;;
      esac
      size="$($BB cat "$sys/size" 2>/dev/null || true)"
      case "$size" in
        ''|*[!0-9]*) continue ;;
      esac
      [ "$size" -ge 8192 ] || continue
      printf '%s %s\n' "$size" "$name"
    done
  } | $BB sort -rn | $BB awk '{print $2}'
}

gpt_signature() {
  local dev="$1"
  # Emit hex so arbitrary disk bytes never enter a shell variable as NULs.
  $BB dd if="$dev" bs=1 skip=512 count=8 2>/dev/null | \
    $BB hexdump -v -e '1/1 "%02x"' 2>/dev/null || true
}

# Some kernels ignore the scan requested by `losetup -P`; force a re-read on
# the loop device itself. Both tools are optional, so a failure is harmless.
refresh_loop_partitions() {
  local loop="$1"
  local cmd=""

  for cmd in partprobe blockdev; do
    command -v "$cmd" >/dev/null 2>&1 || continue
    case "$cmd" in
      partprobe) "$cmd" "$loop" >/dev/null 2>&1 || true ;;
      blockdev) "$cmd" --rereadpt "$loop" >/dev/null 2>&1 || true ;;
    esac
  done
}

# Attach a GPT container with partition scanning and echo the loop device.
attach_partitioned_loop() {
  local src="$1"
  local loop=""
  local node=""

  $BB --list 2>/dev/null | $BB grep -qx losetup || return 1
  loop="$($BB losetup -f 2>/dev/null || true)"
  [ -n "$loop" ] || return 1
  node="${loop##*/}"
  [ -b "$loop" ] || loop="$(ensure_block_node "$node" 2>/dev/null || true)"
  [ -n "$loop" ] && [ -b "$loop" ] || return 1

  $BB losetup -d "$loop" >/dev/null 2>&1 || true
  if ! $BB losetup -P "$loop" "$src" >/dev/null 2>&1; then
    $BB losetup -d "$loop" >/dev/null 2>&1 || true
    return 1
  fi
  refresh_loop_partitions "$loop"
  echo "$loop"
  return 0
}

filesystem_matches_label() {
  local dev="$1"
  local want="$2"
  local out=""

  out="$($BB blkid "$dev" 2>/dev/null || true)"
  case "$out" in
    *LABEL=\"$want\"*)
      case "$out" in
        *TYPE=\"ext4\"*|*TYPE=\"ext3\"*|*TYPE=\"ext2\"*) return 0 ;;
      esac
      ;;
  esac

  if [ -x /sbin/blkid ]; then
    out="$(/sbin/blkid -p -o value -s LABEL "$dev" 2>/dev/null | $BB head -n1 || true)"
    [ "$out" = "$want" ] || return 1
    out="$(/sbin/blkid -p -o value -s TYPE "$dev" 2>/dev/null | $BB head -n1 || true)"
    case "$out" in
      ext4|ext3|ext2) return 0 ;;
    esac
  fi
  return 1
}

# Echo the first partition of a mapped loop whose filesystem matches `label`.
find_loop_partition_by_label() {
  local loop="$1"
  local label="$2"
  local node="${loop##*/}"
  local dir="/sys/class/block/$node"
  local psys=""
  local pname=""
  local pdev=""
  local tries=0

  while [ "$tries" -lt 5 ]; do
    for psys in "$dir"p*; do
      [ -e "$psys/partition" ] || continue
      pname="${psys##*/}"
      pdev="$(ensure_block_node "$pname" 2>/dev/null || true)"
      [ -n "$pdev" ] && [ -b "$pdev" ] || continue
      if filesystem_matches_label "$pdev" "$label"; then
        echo "$pdev"
        return 0
      fi
    done
    tries=$((tries + 1))
    [ "$tries" -lt 5 ] || break
    $BB mdev -s >/dev/null 2>&1 || true
    $BB usleep 100000 2>/dev/null || true
  done
  return 1
}

# Find the filesystem carrying `label` inside any nested GPT container.
# The returned loop mapping is intentionally left attached for the caller.
find_root_partition() {
  local label="${1:-ROOT}"
  local name=""
  local src=""
  local loop=""
  local root=""

  for name in $(list_candidate_partitions); do
    src="/dev/$name"
    [ -b "$src" ] || src="$(ensure_block_node "$name" 2>/dev/null || true)"
    [ -n "$src" ] && [ -b "$src" ] || continue

    # "EFI PART" at byte 512, encoded by gpt_signature as hex.
    [ "$(gpt_signature "$src")" = "4546492050415254" ] || continue
    peacock_discovery_log "nested GPT container: $src"

    loop="$(attach_partitioned_loop "$src" 2>/dev/null || true)"
    if [ -z "$loop" ]; then
      peacock_discovery_log "could not attach nested GPT container: $src"
      continue
    fi
    peacock_discovery_log "nested GPT container mapped: $loop -> $src"

    root="$(find_loop_partition_by_label "$loop" "$label" 2>/dev/null || true)"
    if [ -n "$root" ] && [ -b "$root" ]; then
      peacock_discovery_log "root filesystem label=$label: $root"
      printf '%s\n' "$root"
      return 0
    fi

    peacock_discovery_log "no $label filesystem in container $src; detaching $loop"
    $BB losetup -d "$loop" >/dev/null 2>&1 || true
  done

  peacock_discovery_log "no nested GPT container with filesystem label $label"
  return 1
}
