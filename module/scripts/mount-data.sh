#!/bin/bash
set -euo pipefail
volume=$1
mount_dir=$2
device="/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${volume//-/}"
for ((i=0; i<120; i++)); do [[ -b "$device" ]] && break; sleep 2; done
[[ -b "$device" ]] || { echo "Waiting for EBS data volume $volume"; exit 1; }
fstype=$(lsblk -dnro FSTYPE "$device")
if [[ -z "$fstype" ]]; then
  signatures=$(wipefs --noheadings --output TYPE "$device")
  [[ -z "$signatures" ]] || { echo "Unrecognized data disk"; exit 1; }
  mkfs.ext4 -m 1 "$device"
elif [[ "$fstype" != ext4 ]]; then
  echo "Unexpected data filesystem $fstype"; exit 1
fi
uuid=$(blkid -s UUID -o value "$device")
mkdir -p "$mount_dir"
if ! grep -q "^UUID=$uuid " /etc/fstab; then
  echo "UUID=$uuid $mount_dir ext4 defaults,nofail,x-systemd.device-timeout=60 0 2" >> /etc/fstab
fi
systemctl daemon-reload
mountpoint -q "$mount_dir" || mount "$mount_dir"
[[ "$(findmnt -n -o UUID -T "$mount_dir")" == "$uuid" ]]
resize2fs "$device"
