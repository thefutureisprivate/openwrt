#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
set -eu
umask 022

out=$1
work=$2
root=$3
original_rootfs=$4
kernel=$5
dtb=$6
host=$7
dtc=$8
epoch=$9
source_dir=$(dirname "$0")
export LC_ALL=C
. "$source_dir/layout.conf"

# Tie the writable slot to its build without embedding host-specific paths.
digest=$(sha256sum "$kernel" "$dtb" "$original_rootfs" \
	"$source_dir/layout.conf" "$source_dir/fit1.its" | cut -d " " -f1 | sha256sum)
digest=${digest%% *}
marker=$(printf '%s\n' "$digest" | sed 's/^\(..........\)/\1-/')
uuid=$(printf '%s\n' "$digest" | sed 's/^\(........\)\(....\)\(....\)\(....\)\(............\).*/\1-\2-\3-\4-\5/')

cp -pR "$root" "$work/root"
printf '%s\n' "$marker" > "$work/root/etc/hw5-slot-build-id"
# The bootstrap owns the slot-local overlay for this image.
mount_root="$work/root/lib/preinit/80_mount_root"
done_script="$work/root/etc/init.d/done"
grep -Fxq '[ "$INITRAMFS" = "1" ] || boot_hook_add preinit_main do_mount_root' "$mount_root"
sed -i '/^\[ "\$INITRAMFS" = "1" \] || boot_hook_add preinit_main do_mount_root/s/^/[ -f \/rom\/etc\/hw5-slot-build-id ] || /' "$mount_root"
grep -q '^[[:space:]]mount_root done$' "$done_script"
sed -i 's/^\([[:space:]]\)mount_root done$/\1[ -f \/rom\/etc\/hw5-slot-build-id ] || mount_root done/' "$done_script"
env -u SOURCE_DATE_EPOCH "$host/mksquashfs4" "$work/root" "$work/root.squashfs" -noappend -root-owned \
	-no-xattrs -comp xz -mkfs-time "$epoch" -all-time "$epoch"

# EVA loads the resident FIT rootfs at 0x44000000, below the 0x48000000 limit.
[ "$(wc -c < "$work/root.squashfs")" -lt "$((0x48000000 - 0x44000000))" ]
cat > "$work/chosen.dts" <<DTS
/dts-v1/;
/plugin/;

&{/} {
	chosen {
		openwrt,hardware-slot = "fit1";
		openwrt,slot-build-id = "$marker";
	};
};
DTS

"$dtc/dtc" -@ -I dts -O dtb -o "$work/chosen.dtbo" "$work/chosen.dts"
"$dtc/fdtoverlay" -i "$dtb" -o "$work/fit1.dtb" "$work/chosen.dtbo"
"$host/python3" "$source_dir/../../../../../scripts/avm-arm64-shim.py" \
	"$kernel" "$work/shim.Image" --load 0x42008000 --limit 0x436f9000
"$host/lzma" e "$work/shim.Image" "$work/kernel.lzma" -lc3 -lp0 -pb2
"$host/lzma" e "$work/fit1.dtb" "$work/fit1.dtb.lzma" -lc3 -lp0 -pb2
cp "$source_dir/fit1.its" "$work/fit1.its"
(cd "$work"; PATH="$dtc:$PATH" SOURCE_DATE_EPOCH="$epoch" \
	"$host/mkimage" -D '-p 1024' -f fit1.its fit1.fit)
"$source_dir/../../../../../scripts/fit-add-avm-header.sh" "$work/fit1.fit" > "$work/slot"
[ "$(wc -c < "$work/slot")" -le "$fit_area" ]

mkdir -p "$work/overlay/upper" "$work/overlay/work"
chmod 0755 "$work/overlay"
chmod 0755 "$work/overlay/upper"
chmod 0700 "$work/overlay/work"
printf '%s\n' "$overlay_marker" > "$work/overlay/.hw5-overlay"
truncate -s "$overlay_size" "$work/overlay.ext4"
E2FSPROGS_FAKE_TIME="$epoch" "$host/mke2fs" -q -t ext4 -F -b 4096 -i 16384 -m 1 \
	-U "$uuid" -L hw5-fit1-overlay -d "$work/overlay" \
	-E "root_owner=0:0,lazy_itable_init=0,lazy_journal_init=0,hash_seed=$uuid" "$work/overlay.ext4"
# mke2fs -d imports the source IDs and timestamps for new entries.
{
	for entry in /upper /work /.hw5-overlay; do
		printf 'set_inode_field %s uid 0\nset_inode_field %s gid 0\n' "$entry" "$entry"
		for field in atime ctime mtime crtime; do
			printf 'set_inode_field %s %s @%s\n' "$entry" "$field" "$epoch"
		done
	done
} > "$work/overlay.debugfs"
E2FSPROGS_FAKE_TIME="$epoch" "$host/debugfs" -w -f "$work/overlay.debugfs" "$work/overlay.ext4"
"$host/e2fsck" -fn "$work/overlay.ext4"
truncate -s "$fit_area" "$work/slot"
cat "$work/overlay.ext4" >> "$work/slot"
mv "$work/slot" "$out"
