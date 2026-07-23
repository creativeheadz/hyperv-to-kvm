#!/usr/bin/env bash
# migrate-vm.sh — cold-migrate one Hyper-V VM to a KVM/libvirt host.
#
#   migrate-vm.sh <VMName> <source-label> <MAC> <MemMB> <vCPUs> <IP>
#
# What it does, per VM:
#   1. Ask the Hyper-V host (over SSH + PowerShell) where the VHDX lives, stop the VM.
#   2. qemu-img convert the VHDX to qcow2 into the libvirt pool on the KVM host.
#   3. Rewrite the guest's netplan OFFLINE so its NIC matches by MAC and stays eth0
#      (the interface-rename trap — see README).
#   4. virt-install the domain onto a bridge, preserving the MAC so DHCP hands it
#      the same IP, and set it to autostart.
#   5. Wait for it to answer on <IP>.
#
# Because the MAC is preserved end to end, a DHCP reservation keyed on MAC keeps
# the guest's original address — nothing downstream has to change.
#
# Requirements:
#   KVM host : libvirt, qemu-utils, libguestfs-tools (guestfish), virtinst; and the
#              Hyper-V VHDX stores mounted somewhere readable (e.g. via CIFS).
#   Hyper-V  : OpenSSH server + PowerShell; your key in the admin's authorized_keys.
#   Runner   : SSH access to both hosts, using the key configured below.
set -uo pipefail

# ── EDIT THIS BLOCK ─────────────────────────────────────────────────────────
KVM_HOST="${KVM_HOST:-kvmhost.example.lan}"    # Linux/KVM target host
KVM_USER="${KVM_USER:-ubuntu}"                 # SSH user on it (must have sudo)
BRIDGE="${BRIDGE:-br0}"                         # host bridge the guests attach to
OS_VARIANT="${OS_VARIANT:-ubuntu24.04}"         # see `osinfo-query os`
SSH_KEY="${SSH_KEY:-$HOME/.ssh/hyperv-migrate}" # key authorised on all hosts
POOL="${POOL:-/var/lib/libvirt/images}"         # libvirt image pool on the KVM host
WIN_USER="${WIN_USER:-Administrator}"           # admin user on the Hyper-V hosts

# source-label → "hyperv-host-or-ip:/path/where/its/VHDX/store/is/mounted/on/KVM_HOST"
declare -A SOURCES=(
  [hosta]="hyperv-a.example.lan:/mnt/hosta"
  [hostb]="hyperv-b.example.lan:/mnt/hostb"
)
# If KVM_USER needs a sudo password, `export ZPW=...`; otherwise passwordless
# (NOPASSWD) sudo on the KVM host is assumed.
# ─────────────────────────────────────────────────────────────────────────────

if [ $# -ne 6 ]; then
  echo "usage: $0 <VMName> <source> <MAC> <MemMB> <vCPUs> <IP>"
  echo "  sources: ${!SOURCES[*]}"
  exit 2
fi
VM="$1"; SRC="$2"; MAC="$3"; MEM="$4"; CPUS="$5"; IP="$6"
SLUG=$(echo "$VM" | tr 'A-Z ' 'a-z-' | tr -cd 'a-z0-9-')

entry="${SOURCES[$SRC]:-}"
[ -n "$entry" ] || { echo "unknown source '$SRC' (known: ${!SOURCES[*]})"; exit 1; }
WINHOST="${entry%%:*}"; MNT="${entry#*:}"

ssh_win() { ssh -i "$SSH_KEY" -o BatchMode=yes "$WIN_USER@$WINHOST" "$@"; }

# Run a script (read from stdin) as root on the KVM host.
run_kvm_root() {
  if [ -n "${ZPW:-}" ]; then
    { printf '%s\n' "$ZPW"; cat; } | ssh -i "$SSH_KEY" -o BatchMode=yes \
      "$KVM_USER@$KVM_HOST" "sudo -S -p '' bash -s"
  else
    cat | ssh -i "$SSH_KEY" -o BatchMode=yes "$KVM_USER@$KVM_HOST" "sudo -n bash -s"
  fi
}

DISK=$(ssh_win "(Get-VMHardDiskDrive -VMName '$VM').Path" 2>/dev/null | tr -d '\r' | head -1)
[ -n "$DISK" ] || { echo "  FAILED: no disk found for '$VM' on $WINHOST"; exit 1; }
RELPATH=$(echo "$DISK" | sed 's/^[A-Za-z]://' | tr '\\' '/')

date '+  stop: %H:%M:%S'
ssh_win "Stop-VM -Name '$VM' -ErrorAction Continue; Start-Sleep 3; (Get-VM -Name '$VM').State" \
  2>&1 | tr -d '\r' | tail -1 | sed 's/^/  hyperv: /'

{
cat <<HEADER
SLUG="$SLUG"; MAC="$MAC"; MEM="$MEM"; CPUS="$CPUS"; POOL="$POOL"
BRIDGE="$BRIDGE"; OS_VARIANT="$OS_VARIANT"
SRCFILE="$MNT$RELPATH"
HEADER
cat <<'BODY'
set -e
export LIBGUESTFS_BACKEND=direct
cd "$POOL"

qemu-img convert -f vhdx -O qcow2 "$SRCFILE" "${SLUG}.qcow2"
echo "  converted: $(qemu-img info "${SLUG}.qcow2" | grep 'disk size' | tr -s ' ')"

# The eth0 trap: under Hyper-V the guest NIC comes up as eth0; under KVM's
# virtio-net it would rename to enp1s0 and a name-matched netplan would bind
# nothing — the VM boots with no network. Match on MAC so the interface NAME can
# never matter. Guests vary between 50-cloud-init.yaml and 00-installer-config.yaml,
# so discover the files rather than assume, and move every existing one aside.
NPFILES=$(guestfish --ro -a "${SLUG}.qcow2" -i ls /etc/netplan 2>/dev/null | grep '\.yaml$' || true)
echo "  guest netplan files: ${NPFILES:-NONE}"

cat > /tmp/np-${SLUG}.yaml <<YAML
network:
  version: 2
  ethernets:
    primary:
      match:
        macaddress: "$MAC"
      set-name: eth0
      dhcp4: true
YAML
printf 'network: {config: disabled}\n' > /tmp/ci-${SLUG}.cfg

{
  for f in $NPFILES; do echo "mv /etc/netplan/$f /etc/netplan/${f}.hyperv-backup"; done
  echo "upload /tmp/np-${SLUG}.yaml /etc/netplan/01-migration.yaml"
  echo "chmod 0600 /etc/netplan/01-migration.yaml"
  echo "mkdir-p /etc/cloud/cloud.cfg.d"
  echo "upload /tmp/ci-${SLUG}.cfg /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg"
} > /tmp/gf-${SLUG}.fish
guestfish --rw -a "${SLUG}.qcow2" -i < /tmp/gf-${SLUG}.fish

virt-install --name "${SLUG}" --memory "$MEM" --vcpus "$CPUS" --cpu host-passthrough \
  --machine q35 \
  --disk "${POOL}/${SLUG}.qcow2",bus=virtio,format=qcow2,discard=unmap \
  --network bridge="$BRIDGE",model=virtio,mac="$MAC" \
  --os-variant "$OS_VARIANT" --graphics vnc,listen=127.0.0.1 \
  --console pty,target_type=serial --import --noautoconsole 2>&1 \
  | grep -viE '^$|^Starting install|^Creating domain|WARNING' || true
virsh autostart "${SLUG}" >/dev/null 2>&1
echo "  domain ${SLUG} defined"
BODY
} | run_kvm_root 2>&1 | sed 's/^/  /'

for i in $(seq 1 60); do
  if ping -c1 -W2 "$IP" >/dev/null 2>&1; then
    date "+  up:   %H:%M:%S  ($IP, attempt $i)"; exit 0
  fi
done
echo "  *** FAILED: $IP not responding. Check: ssh $KVM_USER@$KVM_HOST sudo virsh console $SLUG ***"
exit 1
