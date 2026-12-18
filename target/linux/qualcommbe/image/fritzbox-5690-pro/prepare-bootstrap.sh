#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
set -eu

root=$1
kernel=$2
dest=$3
readelf=$4
source_dir=$(dirname "$0")

elf_paths() {
	local info

	info=$(LC_ALL=C "$readelf" -W -l -d "$1") || return 1
	printf '%s\n' "$info" | sed -n \
		-e 's/.*Requesting program interpreter: \([^]]*\)\].*/\1/p' \
		-e 's/.*(NEEDED).*\[\([^]]*\)\].*/\1/p'
}

# Follow the interpreter and DT_NEEDED of each bootstrap executable and
# library. Install each file under the name the loader uses in the target.
install_elf() {
	local path="$1" deps dep directory found

	[ ! -e "$dest/$path" ] || return 0
	mkdir -p "$dest/${path%/*}" || return 1
	install -m 0755 "$root/$path" "$dest/$path" || return 1
	deps=$(elf_paths "$root/$path") || return 1
	for dep in $deps; do
		case "$dep" in
			/lib/*|/lib64/*|/usr/lib/*|/usr/lib64/*)
				install_elf "${dep#/}" || return 1
				;;
			*/*) return 1 ;;
			*)
				found=
				for directory in lib usr/lib lib64 usr/lib64; do
					[ -f "$root/$directory/$dep" ] || continue
					install_elf "$directory/$dep" || return 1
					found=1
					break
				done
				[ -n "$found" ] || return 1
				;;
		esac
	done
}

mkdir -p "$dest"/bin "$dest"/sbin "$dest"/usr/bin "$dest"/usr/sbin \
	"$dest"/lib "$dest"/usr/lib "$dest"/etc "$dest"/dev "$dest"/proc \
	"$dest"/sys "$dest"/lower "$dest"/upper "$dest"/newroot
install -m 0755 "$source_dir/init" "$dest/init"
install -m 0644 "$source_dir/layout.conf" "$dest/etc/hw5-fit1-layout"

for path in bin/busybox sbin/kmodloader usr/bin/fritz_fit usr/sbin/losetup; do
	install_elf "$path"
done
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
