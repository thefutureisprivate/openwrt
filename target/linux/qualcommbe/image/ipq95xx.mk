DTS_DIR := $(DTS_DIR)/qcom

define Build/avm-arm64-shim
	$(STAGING_DIR_HOST)/bin/python3 $(TOPDIR)/scripts/avm-arm64-shim.py \
		$@ $@.new --load $(KERNEL_LOADADDR) --limit $(DEVICE_DTS_LOADADDR)
	mv $@.new $@
endef

define Build/fit-avm-arm32
	$(call Build/fit-its,$(1))
	$(SED) 's/arch = "arm64";/arch = "arm";/g' \
		-e '/algo = "crc32";/a\value = <0>;' \
		-e '/hash-2/,+2d' \
		-e 's/compression = "none";/compression = "lzma";/g' $@.its
	$(STAGING_DIR_HOST)/bin/lzma e $(basename $(word 2,$(1))) \
		-lc3 -lp0 -pb2 $(word 2,$(1))
	$(call Build/fit-image,$(1))
	$(TOPDIR)/scripts/fit-add-avm-header.sh $@ > $@.new
	mv $@.new $@
endef

FRITZBOX_5690_HW5_KERNEL := $(STAGING_DIR_IMAGE)/fritzbox-5690-pro-hw5-bootstrap.Image

define Build/fritzbox-5690-pro-bootstrap
	sh $(CURDIR)/fritzbox-5690-pro/prepare-bootstrap.sh \
		$(call mkfs_target_dir,$(subst +, ,$(notdir $(IMAGE_ROOTFS)))) $(LINUX_DIR) \
		$@.work/bootstrap $(TARGET_CROSS)readelf
	mkdir -p $(STAGING_DIR_IMAGE)
	+$(_SINGLE)$(call locked,{ \
		set -e; \
		cp $(LINUX_DIR)/.config $@.work/kernel.config; \
		trap 'mv $@.work/kernel.config $(LINUX_DIR)/.config; touch $(LINUX_DIR)/.config' EXIT; \
		$(LINUX_DIR)/scripts/config --file $(LINUX_DIR)/.config \
			-e BLK_DEV_INITRD -e INITRAMFS_COMPRESSION_NONE \
			-d INITRAMFS_FORCE -d INITRAMFS_PRESERVE_MTIME \
			--set-str INITRAMFS_SOURCE "$@.work/bootstrap $(GENERIC_PLATFORM_DIR)/image/initramfs-base-files.txt" \
			--set-val INITRAMFS_ROOT_UID $(shell id -u) --set-val INITRAMFS_ROOT_GID $(shell id -g); \
		$(KERNEL_MAKE) $(MAKE_JOBSERVER) $(KERNEL_MAKEOPTS_IMAGE) Image; \
		cp $(LINUX_DIR)/arch/arm64/boot/Image $(FRITZBOX_5690_HW5_KERNEL); \
	},gen-initramfs)
endef

define Build/fritzbox-5690-pro-fit1
	rm -rf $@.work
	mkdir -p $@.work
	$(if $(IB),,$(call Build/fritzbox-5690-pro-bootstrap))
	sh $(CURDIR)/fritzbox-5690-pro/make-fit1.sh $@ $@.work \
		$(call mkfs_target_dir,$(subst +, ,$(notdir $(IMAGE_ROOTFS)))) $(IMAGE_ROOTFS) \
		$(FRITZBOX_5690_HW5_KERNEL) $(KDIR)/image-$(DEVICE_DTS).dtb \
		$(STAGING_DIR_HOST)/bin $(LINUX_DIR)/scripts/dtc $(SOURCE_DATE_EPOCH)
	rm -rf $@.work
endef

define Device/8devices_kiwi-dvk
	$(call Device/FitImage)
	$(call Device/EmmcImage)
	DEVICE_VENDOR := 8devices
	DEVICE_MODEL := Kiwi-DVK
	DEVICE_DTS_CONFIG := config@8dev-kiwi
	SOC := ipq9570
	DEVICE_PACKAGES := kmod-ath12k ath12k-firmware-qcn9274 \
		ipq-wifi-8devices_kiwi f2fsck mkf2fs kmod-sfp \
		kmod-phy-maxlinear kmod-phy-realtek rtl826x-firmware
	IMAGE/factory.bin := qsdk-ipq-factory-nor
endef
TARGET_DEVICES += 8devices_kiwi-dvk

define Device/askey_sbe1v1k
	$(call Device/FitImage)
	$(call Device/EmmcImage)
	DEVICE_VENDOR := Askey
	DEVICE_MODEL := SBE1V1K
	DEVICE_ALT0_VENDOR := Askey
	DEVICE_ALT0_MODEL := RTQ7300T
	DEVICE_ALT1_VENDOR := Spectrum
	DEVICE_ALT1_MODEL := SBE1V1K
	DEVICE_ALT2_VENDOR := Askey
	DEVICE_ALT2_MODEL := EBE1V1K
	DEVICE_ALT3_VENDOR := Spectrum
	DEVICE_ALT3_MODEL := EBE1V1K
	DEVICE_DTS_CONFIG := config@rtq7300t-rev0
	KERNEL_LOADADDR := 0x42200000
	SOC := ipq9570
	DEVICE_PACKAGES := ath12k-firmware-qcn9274 f2fsck ipq-wifi-askey_sbe1v1k kmod-ath12k \
		kmod-hwmon-pwmfan kmod-leds-pwm kmod-phy-realtek mkf2fs rtl826x-firmware
endef
TARGET_DEVICES += askey_sbe1v1k

define Device/avm_fritzbox-5690-pro-hw5
	$(call Device/FitImage)
	DEVICE_VENDOR := AVM
	DEVICE_MODEL := FRITZ!Box 5690 Pro
	DEVICE_VARIANT := HWSubRevision 5
	SOC := ipq9574
	KERNEL_LOADADDR := 0x42008000
	DEVICE_DTS_LOADADDR := 0x48000000
	DEVICE_DTC_FLAGS := -@
	DEVICE_DTS_CONFIG := alder_HW279_config_5
	DEVICE_DTS := ipq9574-avm-fritzbox-5690-pro-hw5
	KERNEL = kernel-bin | avm-arm64-shim | lzma | \
		fit-avm-arm32 lzma $$(KDIR)/image-$$(DEVICE_DTS).dtb.lzma
	DEVICE_PACKAGES := fritz-fit losetup kmod-fs-ext4 kmod-leds-pwm \
		vrx619-dsl fritzbox-5690-pro-firmware \
		kmod-ath11k-ahb kmod-ath12k
	IMAGES := $(if $(IB),,factory.bin) sysupgrade.bin
	FILESYSTEMS/factory.bin := squashfs
	FILESYSTEMS/sysupgrade.bin := squashfs
	IMAGE_METADATA := "hw5_fit1": 1
	IMAGE/factory.bin := fritzbox-5690-pro-fit1
	IMAGE/sysupgrade.bin := $(if $(IB),fritzbox-5690-pro-fit1,append-image squashfs-factory.bin) | append-metadata
endef
TARGET_DEVICES += avm_fritzbox-5690-pro-hw5

ifndef IB
$(KDIR)/tmp/$(IMG_PREFIX)-avm_fritzbox-5690-pro-hw5-squashfs-sysupgrade.bin: \
	$(BIN_DIR)/$(IMG_PREFIX)-avm_fritzbox-5690-pro-hw5-squashfs-factory.bin
endif

define Device/linksys_ln6001
	$(call Device/FitImage)
	DEVICE_VENDOR := Linksys
	DEVICE_MODEL := LN6001
	DEVICE_DTS := ipq9554-linksys-ln6001
	SOC := ipq9554
	DEVICE_PACKAGES += bluetooth-uart kmod-leds-pwm kmod-fs-f2fs mkf2fs f2fsck
	IMAGE/sysupgrade.bin/squashfs := append-rootfs | pad-to 64k | \
		check-size 128m | sysupgrade-tar rootfs=$$$$@ | append-metadata
endef
TARGET_DEVICES += linksys_ln6001

define Device/qcom_rdp433
	$(call Device/FitImageLzma)
	DEVICE_VENDOR := Qualcomm Technologies, Inc.
	DEVICE_MODEL := RDP433
	DEVICE_VARIANT := AP-AL02-C4
	BOARD_NAME := ap-al02.1-c4
	DEVICE_DTS_CONFIG := config@rdp433
	DEVICE_DTS_DIR := $(DTS_DIR)
	SOC := ipq9574
	KERNEL_INSTALL := 1
	KERNEL_SIZE := 6096k
	IMAGE_SIZE := 25344k
	IMAGE/sysupgrade.bin := append-kernel | pad-to 64k | append-rootfs | pad-rootfs | check-size | append-metadata
endef
TARGET_DEVICES += qcom_rdp433
