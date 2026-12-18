PART_NAME=firmware
REQUIRE_IMAGE_METADATA=1

RAMFS_COPY_BIN='fw_printenv fw_setenv head cmp sha256sum tr mktemp fritz_fit jsonfilter'
RAMFS_COPY_DATA='/etc/fw_env.config /var/lock/fw_printenv.lock'

# procd runs the full FIT and overlay preflight again before handoff.
case "$(board_name)" in
avm,fritzbox-5690-pro-hw5) SYSUPGRADE_UBUS_TIMEOUT=180 ;;
esac

platform_check_image() {
	case "$(board_name)" in
	avm,fritzbox-5690-pro-hw5)
		fritzbox_5690_upgrade "$1" check || return 74
		[ -e /proc/device-tree/chosen/openwrt,hardware-slot ] ||
			notify_firmware_no_backup
		;;
	linksys,ln6001)
		ln6001_preflight "$1" || {
			echo "LN6001 A/B preflight failed" >&2
			return 1
		}
		return 0
		;;
	*)
		return 0
		;;
	esac
}

platform_do_upgrade() {
	case "$(board_name)" in
	avm,fritzbox-5690-pro-hw5)
		fritzbox_5690_upgrade "$1" write || exit 1
		;;
	8devices,kiwi-dvk)
		CI_KERNPART="0:HLOS"
		CI_ROOTPART="rootfs"
		emmc_do_upgrade "$1"
		;;
	askey,sbe1v1k)
		CI_KERNPART="0:HLOS"
		CI_ROOTPART="rootfs"
		CI_DATAPART="rootfs_data"
		emmc_do_upgrade "$1"
		;;
	linksys,ln6001)
		ln6001_do_upgrade "$1" || return 1
		;;
	*)
		default_do_upgrade "$1"
		;;
	esac
}

platform_copy_config() {
	case "$(board_name)" in
	8devices,kiwi-dvk|\
	askey,sbe1v1k)
		emmc_copy_config
		;;
	esac
}
