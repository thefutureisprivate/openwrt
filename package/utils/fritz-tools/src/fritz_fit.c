// SPDX-License-Identifier: GPL-2.0-only
/* Inspect AVM FIT images and expose their unaligned rootfs read-only. */

#define _FILE_OFFSET_BITS 64
#include <endian.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <libfdt.h>
#include <linux/fs.h>
#include <linux/loop.h>
#include <lzma.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#define AVM_HEADER_SIZE 72
#define AVM_MAGIC 0xfeed000d
#define MAX_FIT_SIZE (256U * 1024 * 1024)
#define HW5_FIT_SIZE (32U * 1024 * 1024)
#define HW5_CONFIG "alder_HW279_config_5"
#define HW5_BOARD "avm,fritzbox-5690-pro-hw5"
#define HW5_KERNEL_LOAD 0x42008000
#define HW5_FDT_LOAD 0x436f9000
#define HW5_ROOTFS_LOAD 0x44000000
#define HW5_DTB_MAX (256U * 1024)
#define ARM64_HEADER_SIZE 64
#define ARM64_MAGIC_OFFSET 56
#define SHIM_ENTRY_OFFSET 0xc8
#define BUILD_ID_LEN 65

struct fit_image {
	uint64_t offset, length;
	const char *name, *type, *compression;
	uint32_t crc;
};

static int read_at(int fd, void *buffer, size_t length, uint64_t offset)
{
	unsigned char *p = buffer;
	ssize_t n;

	while (length) {
		n = pread(fd, p, length, offset);
		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			return -1;
		length -= n;
		p += n;
		offset += n;
	}
	return 0;
}

static const char *string_prop(const void *fit, int node, const char *key)
{
	int length;
	const char *p = fdt_getprop(fit, node, key, &length);

	if (!p || length < 2 || p[length - 1] || memchr(p, 0, length - 1))
		return NULL;
	return p;
}

static bool safe_name(const char *name)
{
	static const char allowed[] =
		"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_,.+-@";

	return name && *name &&
	       strspn(name, allowed) == strlen(name);
}

static int number_prop(const void *fit, int node, const char *key, uint32_t *value)
{
	int length;
	const fdt32_t *p = fdt_getprop(fit, node, key, &length);

	if (!p || length != sizeof(*p))
		return -1;
	*value = fdt32_to_cpu(*p);
	return 0;
}

static int image_info(const void *fit, int node, uint64_t base, uint64_t size,
		      struct fit_image *image)
{
	const unsigned char *data;
	const char *algo;
	uint32_t position, length, crc;
	int len, hash;
	bool have_crc = false;

	image->name = fdt_get_name(fit, node, NULL);
	image->type = string_prop(fit, node, "type");
	image->compression = string_prop(fit, node, "compression");
	if (!safe_name(image->name) || !safe_name(image->type) ||
	    !safe_name(image->compression))
		return -1;
	data = fdt_getprop(fit, node, "data", &len);
	if (data) {
		image->offset = base + (data - (const unsigned char *)fit);
		image->length = len;
		if (fdt_getprop(fit, node, "data-position", NULL) ||
		    fdt_getprop(fit, node, "data-offset", NULL) ||
		    fdt_getprop(fit, node, "data-size", NULL))
			return -1;
	} else {
		if (number_prop(fit, node, "data-size", &length))
			return -1;
		if (!number_prop(fit, node, "data-position", &position)) {
			if (fdt_getprop(fit, node, "data-offset", NULL))
				return -1;
			image->offset = base + position;
		} else if (!number_prop(fit, node, "data-offset", &position)) {
			image->offset = base + fdt_totalsize(fit) + position;
		} else {
			return -1;
		}
		image->length = length;
		if (image->offset < base + fdt_totalsize(fit))
			return -1;
	}
	if (!image->length || image->offset > size || image->length > size - image->offset)
		return -1;
	fdt_for_each_subnode(hash, fit, node) {
		algo = string_prop(fit, hash, "algo");
		if (!algo || strcmp(algo, "crc32"))
			continue;
		if (number_prop(fit, hash, "value", &crc) || (have_crc && crc != image->crc))
			return -1;
		image->crc = crc;
		have_crc = true;
	}
	/* CRC checks corruption only; this is not signature authentication. */
	return have_crc ? 0 : -1;
}

static int check_image(int fd, const struct fit_image *image)
{
	unsigned char buffer[65536];
	uint64_t offset = image->offset, remaining = image->length;
	uint32_t crc = crc32(0, NULL, 0);
	size_t n;

	while (remaining) {
		n = remaining < sizeof(buffer) ? remaining : sizeof(buffer);
		if (read_at(fd, buffer, n, offset))
			return -1;
		crc = crc32(crc, buffer, n);
		offset += n;
		remaining -= n;
	}
	if (crc != image->crc) {
		fprintf(stderr, "CRC mismatch for %s\n", image->name);
		return -1;
	}
	return 0;
}

static int copy_image(int fd, const struct fit_image *image)
{
	unsigned char buffer[65536];
	uint64_t offset = image->offset, remaining = image->length;
	size_t n;

	while (remaining) {
		n = remaining < sizeof(buffer) ? remaining : sizeof(buffer);
		if (read_at(fd, buffer, n, offset) || fwrite(buffer, 1, n, stdout) != n)
			return -1;
		offset += n;
		remaining -= n;
	}
	return fflush(stdout) ? -1 : 0;
}

static bool prop_equals(const void *fit, int node, const char *key,
			const char *expected)
{
	const char *value = string_prop(fit, node, key);

	return value && !strcmp(value, expected);
}

static bool address_equals(const void *fit, int node, const char *key,
			   uint32_t expected)
{
	uint32_t value;

	return !number_prop(fit, node, key, &value) && value == expected;
}

/* EVA loads HW5 kernel and DT payloads as LZMA-alone streams. */
static int decode_lzma(int fd, const struct fit_image *image, unsigned char *output,
		       size_t capacity, size_t *decoded)
{
	unsigned char in[8192];
	uint64_t offset = image->offset, remaining = image->length;
	lzma_stream stream = LZMA_STREAM_INIT;
	lzma_ret result;
	size_t n;
	int ret = -1;

	if (lzma_alone_decoder(&stream, 16U * 1024 * 1024) != LZMA_OK)
		return -1;
	stream.next_out = output;
	stream.avail_out = capacity;
	for (;;) {
		if (!stream.avail_in && remaining) {
			n = remaining < sizeof(in) ? remaining : sizeof(in);
			if (read_at(fd, in, n, offset))
				break;
			stream.next_in = in;
			stream.avail_in = n;
			offset += n;
			remaining -= n;
		}
		result = lzma_code(&stream, remaining ? LZMA_RUN : LZMA_FINISH);
		if (result == LZMA_STREAM_END && !remaining && !stream.avail_in) {
			*decoded = stream.total_out;
			ret = 0;
		}
		if (result != LZMA_OK || !stream.avail_out)
			break;
	}
	lzma_end(&stream);
	return ret;
}

static int hw5_check_kernel(int fd, const struct fit_image *kernel)
{
	const size_t limit = HW5_FDT_LOAD - HW5_KERNEL_LOAD;
	unsigned char *image;
	uint64_t entry, image_size, flags;
	size_t len, offset;
	int ret = -1;

	image = malloc(limit + 1);
	if (!image)
		return -1;
	if (decode_lzma(fd, kernel, image, limit + 1, &len) || len > limit ||
	    len < SHIM_ENTRY_OFFSET + sizeof(entry) ||
	    memcmp(image, "\xc0\x00\x0c\xf1", 4))
		goto out;
	memcpy(&entry, image + SHIM_ENTRY_OFFSET, sizeof(entry));
	entry = le64toh(entry);
	if (entry < HW5_KERNEL_LOAD + SHIM_ENTRY_OFFSET + sizeof(entry) ||
	    entry > HW5_FDT_LOAD || entry + ARM64_HEADER_SIZE > HW5_KERNEL_LOAD + len)
		goto out;
	offset = entry - HW5_KERNEL_LOAD;
	memcpy(&image_size, image + offset + 16, sizeof(image_size));
	memcpy(&flags, image + offset + 24, sizeof(flags));
	image_size = le64toh(image_size);
	if (!memcmp(image + offset + ARM64_MAGIC_OFFSET, "ARM\x64", 4) &&
	    !(le64toh(flags) & 1) && image_size >= len - offset &&
	    image_size <= HW5_FDT_LOAD - entry)
		ret = 0;
out:
	free(image);
	return ret;
}

static int hw5_build_id(int fd, const struct fit_image *dtb, char build_id[BUILD_ID_LEN + 1])
{
	const char *id;
	unsigned char *fdt;
	size_t len, i;
	int chosen, ret = -1;

	fdt = malloc(HW5_DTB_MAX + 1);
	if (!fdt)
		return -1;
	if (decode_lzma(fd, dtb, fdt, HW5_DTB_MAX + 1, &len) || len > HW5_DTB_MAX ||
	    fdt_check_full(fdt, len) || fdt_totalsize(fdt) != len ||
	    fdt_node_check_compatible(fdt, 0, HW5_BOARD))
		goto out;
	chosen = fdt_path_offset(fdt, "/chosen");
	if (chosen < 0 || !prop_equals(fdt, chosen, "openwrt,hardware-slot", "fit1"))
		goto out;
	id = string_prop(fdt, chosen, "openwrt,slot-build-id");
	if (!id || strlen(id) != BUILD_ID_LEN)
		goto out;
	for (i = 0; i < BUILD_ID_LEN; i++) {
		if (i == 10 ? id[i] != '-' : !strchr("0123456789abcdef", id[i]))
			goto out;
	}
	memcpy(build_id, id, BUILD_ID_LEN + 1);
	ret = 0;
out:
	free(fdt);
	return ret;
}

static int hw5_fit(int fd, const void *fit, int configs, int config, int images,
		    char build_id[BUILD_ID_LEN + 1], struct fit_image *rootfs)
{
	static const struct {
		const char *property, *name, *type, *compression;
		uint32_t load;
	} expected[] = {
		{ "kernel", "kernel-1", "kernel", "lzma", HW5_KERNEL_LOAD },
		{ "fdt", "fdt-1", "flat_dt", "lzma", HW5_FDT_LOAD },
		{ "squashFS", "filesystem-1", "filesystem", "none", HW5_ROOTFS_LOAD },
	};
	struct fit_image parts[3];
	int node, count = 0;
	size_t i;

	if (!prop_equals(fit, configs, "default", HW5_CONFIG) ||
	    fdt_first_subnode(fit, configs) != config ||
	    fdt_next_subnode(fit, config) != -FDT_ERR_NOTFOUND ||
	    fdt_getprop(fit, config, "loadables", NULL) ||
	    fdt_getprop(fit, config, "filesystem", NULL) ||
	    fdt_getprop(fit, config, "ramdisk", NULL))
		return -1;
	fdt_for_each_subnode(node, fit, images)
		count++;
	if (count != 3)
		return -1;

	for (i = 0; i < sizeof(expected) / sizeof(expected[0]); i++) {
		if (!prop_equals(fit, config, expected[i].property, expected[i].name))
			return -1;
		node = fdt_subnode_offset(fit, images, expected[i].name);
		if (node < 0 || !fdt_getprop(fit, node, "data", NULL) ||
		    image_info(fit, node, AVM_HEADER_SIZE, HW5_FIT_SIZE, &parts[i]) ||
		    strcmp(parts[i].name, expected[i].name) ||
		    strcmp(parts[i].type, expected[i].type) ||
		    strcmp(parts[i].compression, expected[i].compression) ||
		    !address_equals(fit, node, "load", expected[i].load) ||
		    check_image(fd, &parts[i]))
			return -1;
		if (i < 2 && !prop_equals(fit, node, "arch", "arm"))
			return -1;
		if (!i && (!prop_equals(fit, node, "os", "linux") ||
			   !address_equals(fit, node, "entry", HW5_KERNEL_LOAD)))
			return -1;
	}
	*rootfs = parts[2];
	return hw5_check_kernel(fd, &parts[0]) || hw5_build_id(fd, &parts[1], build_id);
}

static int rootfs_node(const void *fit, int images, int config)
{
	static const char * const keys[] = { "squashFS", "filesystem", "loadables" };
	const char *name, *type;
	int n, count, node, selected = -1;
	size_t i;

	for (i = 0; i < sizeof(keys) / sizeof(keys[0]); i++) {
		count = fdt_stringlist_count(fit, config, keys[i]);
		if (count == -FDT_ERR_NOTFOUND)
			continue;
		if (count < 0)
			return -1;
		for (n = 0; n < count; n++) {
			name = fdt_stringlist_get(fit, config, keys[i], n, NULL);
			if (!safe_name(name))
				return -1;
			node = fdt_subnode_offset(fit, images, name);
			if (node < 0)
				return -1;
			type = string_prop(fit, node, "type");
			if (!type || strcmp(type, "filesystem"))
				continue;
			if (selected >= 0 && selected != node)
				return -1;
			selected = node;
		}
	}
	return selected;
}

static int check_rootfs(int fd, const struct fit_image *image)
{
	unsigned char super[96];
	uint32_t magic;
	uint64_t used;

	if (strcmp(image->type, "filesystem") || strcmp(image->compression, "none") ||
	    image->length < sizeof(super) || image->length % 512 ||
	    read_at(fd, super, sizeof(super), image->offset)) {
		fprintf(stderr, "Rootfs must be an uncompressed, sector-sized SquashFS image\n");
		return -1;
	}
	memcpy(&magic, super, sizeof(magic));
	memcpy(&used, super + 40, sizeof(used));
	if (le32toh(magic) != 0x73717368 || le64toh(used) < sizeof(super) ||
	    le64toh(used) > image->length) {
		fprintf(stderr, "Invalid SquashFS superblock\n");
		return -1;
	}
	return 0;
}

static int map_rootfs(int fd, const char *device, const struct fit_image *image)
{
	struct loop_config config = { 0 };
	int loop, ret;

	loop = open(device, O_RDWR | O_CLOEXEC);
	if (loop < 0) {
		perror(device);
		return -1;
	}
	config.fd = fd;
	config.block_size = 512;
	config.info.lo_offset = image->offset;
	config.info.lo_sizelimit = image->length;
	config.info.lo_flags = LO_FLAGS_READ_ONLY;
	ret = ioctl(loop, LOOP_CONFIGURE, &config);
	if (ret)
		perror("LOOP_CONFIGURE");
	close(loop);
	return ret;
}

static void usage(const char *name)
{
	fprintf(stderr, "Usage: %s [-c configuration] [-x image|-r|-L loop-device] input\n"
		"       %s -V [-L loop-device] input\n"
		"  Verify CRC32 and list FIT images (AVM headers are detected automatically).\n"
		"  -x extracts an image; -r extracts the selected rootfs, both to stdout.\n"
		"  -L maps the selected SquashFS read-only on an unused loop device.\n"
		"  -V validates the HW5 slot FIT and prints the device tree build ID.\n"
		"  Detach the loop device with losetup -d after unmounting.\n", name, name);
}

int main(int argc, char **argv)
{
	unsigned char header[AVM_HEADER_SIZE + sizeof(struct fdt_header)]
		__attribute__((aligned(8)));
	uint32_t magic, outer_size, fit_size;
	uint64_t size, base = 0;
	struct fit_image image = { 0 }, selected = { 0 };
	char build_id[BUILD_ID_LEN + 1];
	struct stat st;
	void *fit = NULL;
	const char *config_name = NULL, *extract = NULL, *loop = NULL;
	int fd = -1, config, configs, images, node, select_node = -1, opt;
	int action = 0, ret = EXIT_FAILURE;
	bool hw5 = false;

	while ((opt = getopt(argc, argv, "c:x:rL:V")) != -1) {
		switch (opt) {
		case 'V':
			hw5 = true;
			break;
		case 'c':
			config_name = optarg;
			break;
		case 'x':
			extract = optarg;
			/* fall through */
		case 'r':
		case 'L':
			if (action)
				goto invalid;
			action = opt;
			if (opt == 'L')
				loop = optarg;
			break;
		default:
			goto invalid;
		}
	}
	if (argc - optind != 1 || (extract && !safe_name(extract)))
		goto invalid;
	if (hw5 && (config_name || (action && action != 'L')))
		goto invalid;
	fd = open(argv[optind], O_RDONLY | O_CLOEXEC);
	if (fd < 0 || fstat(fd, &st)) {
		perror(argv[optind]);
		goto out;
	}
	if (S_ISBLK(st.st_mode)) {
		if (ioctl(fd, BLKGETSIZE64, &size))
			goto out;
	} else if (S_ISREG(st.st_mode)) {
		size = st.st_size;
	} else {
		fprintf(stderr, "Input must be a regular file or block device\n");
		goto out;
	}
	if (size > INT64_MAX || size < sizeof(header) || read_at(fd, header, sizeof(header), 0))
		goto bad_fit;
	memcpy(&magic, header, sizeof(magic));
	if (le32toh(magic) == AVM_MAGIC)
		base = AVM_HEADER_SIZE;
	if (fdt_check_header(header + base))
		goto bad_fit;
	fit_size = fdt_totalsize(header + base);
	if (fit_size > MAX_FIT_SIZE || fit_size > size - base)
		goto bad_fit;
	if (hw5 && (!base || fit_size > HW5_FIT_SIZE - base))
		goto bad_fit;
	if (base) {
		memcpy(&outer_size, header + 4, sizeof(outer_size));
		if (le32toh(outer_size) != fit_size)
			goto bad_fit;
	}
	fit = malloc(fit_size);
	if (!fit || read_at(fd, fit, fit_size, base))
		goto out;
	if (fdt_check_full(fit, fit_size))
		goto bad_fit;
	configs = fdt_path_offset(fit, "/configurations");
	images = fdt_path_offset(fit, "/images");
	if (configs < 0 || images < 0)
		goto bad_fit;
	if (!config_name)
		config_name = string_prop(fit, configs, "default");
	if (!safe_name(config_name))
		goto bad_fit;
	config = fdt_subnode_offset(fit, configs, config_name);
	if (config < 0)
		goto bad_fit;
	if (hw5) {
		if (strcmp(config_name, HW5_CONFIG) ||
		    hw5_fit(fd, fit, configs, config, images, build_id, &selected) ||
		    check_rootfs(fd, &selected))
			goto bad_fit;
		if (puts(build_id) == EOF || fflush(stdout))
			goto out;
		if (loop && map_rootfs(fd, loop, &selected))
			goto out;
		ret = EXIT_SUCCESS;
		goto out;
	}
	if (extract)
		select_node = fdt_subnode_offset(fit, images, extract);
	else if (action)
		select_node = rootfs_node(fit, images, config);
	if (action && select_node < 0) {
		fprintf(stderr, "Requested image or unique rootfs not found\n");
		goto out;
	}
	if (!action)
		printf("configuration\t%s\n", config_name);
	fdt_for_each_subnode(node, fit, images) {
		if (image_info(fit, node, base, size, &image))
			goto bad_fit;
		if (check_image(fd, &image))
			goto out;
		if (node == select_node)
			selected = image;
		if (!action)
			printf("%s\t%s\t%s\t%" PRIu64 "\t%" PRIu64 "\tcrc32:%08" PRIx32 "\n",
			       image.name, image.type, image.compression,
			       image.offset, image.length, image.crc);
	}
	if (action) {
		if (!selected.length)
			goto bad_fit;
		if (loop ? check_rootfs(fd, &selected) || map_rootfs(fd, loop, &selected) :
			   copy_image(fd, &selected))
			goto out;
	} else if (fflush(stdout)) {
		goto out;
	}
	ret = EXIT_SUCCESS;
	goto out;

bad_fit:
	fprintf(stderr, "Invalid, truncated or unsupported FIT image\n");
	goto out;
invalid:
	usage(argv[0]);
out:
	free(fit);
	if (fd >= 0)
		close(fd);
	return ret;
}
