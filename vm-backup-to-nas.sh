#!/usr/bin/env bash
# vm-backup-to-nas.sh — nightly libvirt/KVM VM backup to an SMB/CIFS share.
#
# The companion to migrate-vm.sh: once your VMs live on KVM, this replaces
# whatever scheduled export ran on the old hypervisor.
#
#   * Live snapshot + blockcommit, so running VMs are NOT stopped — they stay up
#     throughout (unlike a Hyper-V Export-VM, which checkpoints them).
#   * Images are written compressed (qcow2 + zstd) to fit more copies in less space.
#   * Backups are CRASH-consistent, not application-consistent: without
#     qemu-guest-agent in the guest the filesystem can't be quiesced (fsfreeze).
#     Install qemu-guest-agent in each guest to upgrade to filesystem-consistent.
#
# Run as root (it mounts CIFS and drives virsh). Wire it to a systemd timer.
set -uo pipefail

# ── EDIT THIS BLOCK ──────────────────────────────────────────────
NAS_HOST="${NAS_HOST:-//nas.example.lan/Data}"        # //server/share
NAS_MNT="${NAS_MNT:-/mnt/nas}"
NAS_SUBDIR="${NAS_SUBDIR:-Backups/KVM/$(hostname)}"   # under the share
CREDS="${CREDS:-/root/.nas-creds}"                    # CIFS creds file: user=/password=
RETAIN_DAYS="${RETAIN_DAYS:-7}"                       # delete daily folders older than this
# ─────────────────────────────────────────────────────────────────

NAS_DIR="$NAS_MNT/$NAS_SUBDIR"
DATE=$(date +%Y-%m-%d)
DEST="$NAS_DIR/$DATE"
LOGDIR=/var/log/vm-backup
LOG="$LOGDIR/backup-$(date +%Y-%m-%d-%H%M).log"

mkdir -p "$LOGDIR"
exec > >(tee -a "$LOG") 2>&1
echo "=== VM backup started $(date '+%F %T') ==="
trap 'echo "=== aborted $(date "+%F %T") ==="' INT TERM

mountpoint -q "$NAS_MNT" || {
  mkdir -p "$NAS_MNT"
  mount -t cifs "$NAS_HOST" "$NAS_MNT" -o credentials=$CREDS,vers=3.0 || {
    echo "FATAL: cannot mount NAS"; exit 1; }
}
mkdir -p "$DEST" || { echo "FATAL: cannot create $DEST"; exit 1; }

ok=0; failed=0
for vm in $(virsh list --all --name | grep .); do
  echo "--- $vm ---"
  virsh dumpxml "$vm" > "$DEST/$vm.xml" 2>/dev/null

  src=$(virsh domblklist "$vm" --details | awk '$2=="disk"{print $4}' | head -1)
  tgt=$(virsh domblklist "$vm" --details | awk '$2=="disk"{print $3}' | head -1)
  state=$(virsh domstate "$vm" 2>/dev/null)
  [ -n "$src" ] || { echo "  no disk, skipping"; continue; }

  overlay="$(dirname "$src")/.${vm}.backup-overlay.qcow2"
  snapped=0
  if [ "$state" = "running" ]; then
    if virsh snapshot-create-as --domain "$vm" backup-tmp --disk-only --atomic \
         --no-metadata --diskspec "$tgt,file=$overlay" >/dev/null 2>&1; then
      snapped=1
    else
      echo "  WARNING: snapshot failed, backing up live image (may be inconsistent)"
    fi
  fi

  start=$(date +%s)
  if qemu-img convert -O qcow2 -o compression_type=zstd -c "$src" "$DEST/${vm}.qcow2" 2>&1; then
    sz=$(du -h "$DEST/${vm}.qcow2" | cut -f1)
    echo "  backed up: $sz in $(( $(date +%s) - start ))s"
    ok=$((ok+1))
  else
    echo "  ERROR: backup of $vm FAILED"
    failed=$((failed+1))
  fi

  # Merge the overlay back so the VM returns to writing its original image.
  if [ "$snapped" = "1" ]; then
    if virsh blockcommit "$vm" "$tgt" --active --pivot --wait >/dev/null 2>&1; then
      rm -f "$overlay"
    else
      echo "  ERROR: blockcommit failed for $vm — VM still running on overlay $overlay"
      failed=$((failed+1))
    fi
  fi
done

echo "=== retention: removing backups older than $RETAIN_DAYS day(s) ==="
cutoff=$(date -d "-$RETAIN_DAYS days" +%s)
for d in "$NAS_DIR"/*/; do
  n=$(basename "$d")
  ts=$(date -d "$n" +%s 2>/dev/null) || { echo "  skip unparseable: $n"; continue; }
  if [ "$ts" -lt "$cutoff" ]; then echo "  removing $n"; rm -rf "$d"; fi
done

echo "=== finished $(date '+%F %T'): $ok ok, $failed failed ==="
df -h "$NAS_MNT" | tail -1
[ "$failed" -eq 0 ]
