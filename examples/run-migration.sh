#!/usr/bin/env bash
# Drive migrate-vm.sh over an inventory file, one VM at a time.
# Cold migration: each VM is down only while its disk converts.
set -euo pipefail
cd "$(dirname "$0")/.."

export KVM_HOST=kvmhost.example.lan
export KVM_USER=ubuntu
export SSH_KEY="$HOME/.ssh/hyperv-migrate"
# export ZPW='your-sudo-password'   # only if sudo on the KVM host needs a password

INVENTORY="${1:-examples/vms.tsv}"

grep -vE '^\s*#|^\s*$' "$INVENTORY" | while read -r name src mac mem cpus ip; do
  echo "=== $name ==="
  ./migrate-vm.sh "$name" "$src" "$mac" "$mem" "$cpus" "$ip" \
    || echo "  !! $name failed — continuing with the rest"
done
