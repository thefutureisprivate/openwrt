# SPDX-License-Identifier: GPL-2.0-only

fritzbox_5690_check_slot() {
	local chosen=/proc/device-tree/chosen
	local part=/sys/class/block/mmcblk0p24
	local slot selected

	[ "$(board_name)" = avm,fritzbox-5690-pro-hw5 ] || return 1
	[ ! -e "$chosen/linux_fs_status" ] || return 1
	selected="$(tr -d '\000' < "$chosen/linux_fs_start")" || return 1
	if [ -e "$chosen/openwrt,hardware-slot" ]; then
		slot="$(tr -d '\000' < "$chosen/openwrt,hardware-slot")" || return 1
		[ "$slot:$selected" = fit1:1 ] || return 1
	else
		# The installation initramfs must have been started with stock selected.
		[ "$selected" = 0 ] || return 1
		case "$(rootfs_type)" in
			''|tmpfs|ramfs) ;;
			*) return 1 ;;
		esac
	fi

	[ -b /dev/mmcblk0p24 ] &&
		grep -qx 'PARTNAME=fit1' "$part/uevent" &&
		[ "$(cat "$part/start")" = 284672 ] &&
		[ "$(cat "$part/size")" = 163840 ] &&
		[ "$(cat /sys/class/block/mmcblk0/queue/logical_block_size)" = 512 ]
}

fritzbox_5690_check_fit() {
	local image="$1" fit_area="$2" list

	[ "$(hexdump -n 4 -e '4/1 "%02x"' "$image")" = 0d00edfe ] || return 1
	list="$(fritz_fit -c alder_HW279_config_5 "$image")" || return 1
	printf '%s\n' "$list" | awk -F '\t' -v limit="$fit_area" '
		$1 == "configuration" { next }
		$4 < 72 || $5 <= 0 || $4 + $5 > limit { exit 1 }
		$1 == "kernel-1" && $2 == "kernel" && $3 == "lzma" { k++ }
		$1 == "fdt-1" && $2 == "flat_dt" && $3 == "lzma" { d++ }
		$1 == "filesystem-1" && $2 == "filesystem" && $3 == "none" { r++ }
		{ n++ }
		END { if (n != 3 || k != 1 || d != 1 || r != 1) exit 1 }
	'
}

fritzbox_5690_slot_busy() {
	local backing slot_device

	read -r slot_device < /sys/class/block/mmcblk0p24/dev || return 0
	awk -v dev="$slot_device" '$3 == dev { found = 1 } END { exit !found }' \
		/proc/self/mountinfo && return 0

	# Stage2 detaches all loop devices. Reject any remaining backing file,
	# including one whose original device node is hidden by the ramfs pivot.
	for backing in /sys/block/loop*/loop/backing_file; do
		[ -r "$backing" ] || continue
		return 0
	done
	return 1
}

fritzbox_5690_image_size() {
	ls -ln "$1" | awk 'NR == 1 { print $5 }'
}

fritzbox_5690_upgrade() (
	local image="$1" mode="$2" slot=/dev/mmcblk0p24
	local fit_area=33554432 overlay_size=50331648
	local work loop mounted backup dir

	fritzbox_5690_check_slot || {
		echo "The FRITZ!Box 5690 Pro HW5 requires idle EVA selectors and the expected fit1 partition" >&2
		return 1
	}

	# Remove the fwtool trailers into RAM and check the exact slot size.
	[ -f "$image" ] && [ "$(fritzbox_5690_image_size "$image")" -le "$((fit_area + overlay_size + 65536))" ] ||
		return 1
	work="$(mktemp -d /tmp/fritzbox-5690-upgrade.XXXXXX)" || return 1
	trap '
		if [ -n "$mounted" ]; then umount "$work/overlay" || exit 1; fi
		if [ -n "$loop" ]; then losetup -d "$loop" || exit 1; fi
		rm -rf "$work"
	' EXIT
	trap 'exit 1' HUP INT TERM
	mkdir "$work/overlay" || return 1
	fwtool -q -T -i "$work/metadata" "$image" > "$work/slot" &&
		[ "$(fritzbox_5690_image_size "$work/slot")" = "$((fit_area + overlay_size))" ] &&
		[ "$(jsonfilter -i "$work/metadata" -e '@.supported_devices[*]')" = avm,fritzbox-5690-pro-hw5 ] &&
		[ "$(jsonfilter -i "$work/metadata" -e '@.hw5_fit1')" = 1 ] &&
		fritzbox_5690_check_fit "$work/slot" "$fit_area" || {
		echo "Invalid FRITZ!Box 5690 Pro HW5 sysupgrade image" >&2
		return 1
	}

	# Stage configuration in the new overlay in RAM before touching eMMC.
	# Only a clean, correctly formatted overlay is accepted.
	loop="$(losetup --find --show -r -o "$fit_area" --sizelimit "$overlay_size" "$work/slot")" || return 1
	mount -t ext4 -o ro,noload,nodev,nosuid,noexec "$loop" "$work/overlay" || return 1
	mounted=1
	[ "$(cat "$work/overlay/.hw5-overlay")" = hw5-fit1-overlay-v2 ] || return 1
	for dir in "$work/overlay/upper" "$work/overlay/work"; do
		[ -d "$dir" ] && [ ! -L "$dir" ] &&
			[ -z "$(ls -A "$dir")" ] || return 1
	done
	[ "$mode" = write ] || return 0

	backup="${UPGRADE_BACKUP:-}"
	if [ -n "$backup" ]; then
		umount "$work/overlay" || return 1
		mounted=
		losetup -d "$loop" || return 1
		loop=
		loop="$(losetup --find --show -o "$fit_area" --sizelimit "$overlay_size" "$work/slot")" || return 1
		mount -t ext4 -o rw,nodev,nosuid,noexec "$loop" "$work/overlay" || return 1
		mounted=1
		tar -xzf "$backup" -C "$work/overlay/upper" || {
			echo "Could not restore the configuration into the new fit1 overlay" >&2
			return 1
		}
	fi
	umount "$work/overlay" || return 1
	mounted=
	losetup -d "$loop" || return 1
	loop=

	# Stage2 must have detached the live root and overlay. EVA's selectors
	# and the stock fit0 slot are left alone.
	fritzbox_5690_check_slot &&
		[ "$(cat /sys/class/block/mmcblk0p24/ro)" = 0 ] &&
		! fritzbox_5690_slot_busy || {
		echo "Cannot replace fit1 while the slot is still in use or read-only" >&2
		return 1
	}
	# Publish the boot header only after the rest of the slot is durable.
	dd if=/dev/zero of="$slot" bs=512 count=1 conv=notrunc,fsync &&
		dd if="$work/slot" of="$slot" bs=1048576 skip=1 seek=1 conv=notrunc,fsync &&
		dd if="$work/slot" of="$slot" bs=512 skip=1 seek=1 count=2047 conv=notrunc,fsync &&
		dd if="$work/slot" of="$slot" bs=512 count=1 conv=notrunc,fsync &&
		cmp -s "$work/slot" "$slot" || {
		echo "fit1 write or verification failed; use EVA to boot stock fit0" >&2
		return 1
	}
)
