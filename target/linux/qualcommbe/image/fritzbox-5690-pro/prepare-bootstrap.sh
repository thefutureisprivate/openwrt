#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
set -eu

root=$1
kernel=$2
dest=$3
source_dir=$(dirname "$0")

mkdir -p "$dest"/bin "$dest"/sbin "$dest"/usr/bin "$dest"/usr/sbin \
	"$dest"/lib "$dest"/usr/lib "$dest"/etc "$dest"/dev "$dest"/proc \
	"$dest"/sys "$dest"/lower "$dest"/upper "$dest"/newroot
install -m 0755 "$source_dir/init" "$dest/init"
install -m 0644 "$source_dir/layout.conf" "$dest/etc/hw5-fit1-layout"

for path in bin/busybox sbin/kmodloader usr/bin/fritz_fit usr/sbin/losetup; do
	install -m 0755 "$root/$path" "$dest/$path"
done
for path in lib/libc.so lib/libgcc_s.so.1 usr/lib/libfdt.so.1 \
	    usr/lib/libz.so.1 usr/lib/libsmartcols.so.1; do
	install -m 0755 "$root/$path" "$dest/$path"
done
set -- "$root"/lib/libubox.so.*
[ "$#" -eq 1 ]
install -m 0755 "$1" "$dest/lib/"
ln -s libc.so "$dest/lib/ld-musl-aarch64.so.1"
ln -s /sbin/kmodloader "$dest/sbin/insmod"
for app in ash cat grep mkdir mknod mount sed sleep switch_root tr umount uname; do
	ln -s busybox "$dest/bin/$app"
done

if grep -qx 'CONFIG_EXT4_FS=m' "$kernel/.config"; then
	release=$(cat "$kernel/include/config/kernel.release")
	mkdir -p "$dest/lib/modules/$release"
	for module in mbcache jbd2 ext4; do
		install -m 0644 "$root/lib/modules/$release/$module.ko" "$dest/lib/modules/$release/"
	done
else
	grep -qx 'CONFIG_EXT4_FS=y' "$kernel/.config"
fi

# Use fixed directory modes in the bootstrap archive.
find "$dest" -type d -exec chmod 0755 {} +
