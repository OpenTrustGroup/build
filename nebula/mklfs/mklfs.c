// SPDX-License-Identifier: BSD-3-Clause
//
// mklfs: build a littlefs image for the MT8668 board's nbl_data partition, or check one.
//
// The geometry is what nebula's littlefs server uses on the board
// (garnet/lib/littlefs/littlefs.cpp): 4 KiB read/prog, 32 KiB lookahead, no
// wear levelling, and by default 4 KiB blocks, the production format.
// -b BLOCK_SIZE picks a bigger power-of-two block size, which only the dev
// line's (venus-ci) server mounts -- it reads the block size from the
// superblock; its cache is the block size, at most 64 KiB, as here.
// BLOCK_COUNT is the partition's size in blocks of that size (nbl_data, 1 GiB:
// 0x40000 of 4 KiB). Erase is a no-op there and here; littlefs only reads
// blocks it has written.
//
// Files are allocated from block 0 up, and the image ends after the last block
// in use, so it is only as large as its contents. The rest of the partition
// keeps whatever it held; nothing references it. (The BSP's own nbl_data.img is
// 8 KiB for the same 1 GiB partition.)
//
// usage: mklfs [-b BLOCK_SIZE] make IMAGE BLOCK_COUNT DIR [HOSTFILE LFSPATH]...
//        mklfs [-b BLOCK_SIZE] cat  IMAGE BLOCK_COUNT LFSPATH > out  (read a file back)
//        mklfs [-b BLOCK_SIZE] ls   IMAGE BLOCK_COUNT DIR
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "lfs.h"

#define IO 4096  // read and prog size

static int img_fd = -1;
static lfs_size_t block = 4096;  // -b

static int bd_read(const struct lfs_config* c, lfs_block_t b, lfs_off_t off, void* buf, lfs_size_t n) {
    ssize_t r = pread(img_fd, buf, n, (off_t)b * block + off);
    if (r < 0) return LFS_ERR_IO;
    if ((lfs_size_t)r < n) memset((char*)buf + r, 0, n - r);  // past the end of a cut image
    return 0;
}

static int bd_prog(const struct lfs_config* c, lfs_block_t b, lfs_off_t off, const void* buf, lfs_size_t n) {
    return pwrite(img_fd, buf, n, (off_t)b * block + off) == (ssize_t)n ? 0 : LFS_ERR_IO;
}

static int bd_erase(const struct lfs_config* c, lfs_block_t b) { return 0; }
static int bd_sync(const struct lfs_config* c) { return fsync(img_fd) == 0 ? 0 : LFS_ERR_IO; }

static struct lfs_config cfg = {
    .read = bd_read, .prog = bd_prog, .erase = bd_erase, .sync = bd_sync,
    .read_size = IO, .prog_size = IO,
    .lookahead_size = 32 * 1024, .block_cycles = -1,
};

static lfs_block_t max_used;
static int note_block(void* data, lfs_block_t b) {
    if (b > max_used) max_used = b;
    return 0;
}

static int die(const char* what, int err) {
    fprintf(stderr, "mklfs: %s: %d\n", what, err);
    exit(1);
}

static void copy_in(lfs_t* lfs, const char* host, const char* path) {
    int in = open(host, O_RDONLY);
    if (in < 0) { perror(host); exit(1); }
    lfs_file_t f;
    int err = lfs_file_open(lfs, &f, path, LFS_O_WRONLY | LFS_O_CREAT | LFS_O_EXCL);
    if (err) die(path, err);
    static char buf[1 << 20];
    ssize_t n;
    while ((n = read(in, buf, sizeof buf)) > 0)
        if (lfs_file_write(lfs, &f, buf, n) != n) die("write", -1);
    if (n < 0) { perror(host); exit(1); }
    if ((err = lfs_file_close(lfs, &f))) die("close", err);
    close(in);
}

int main(int argc, char** argv) {
    if (argc > 2 && !strcmp(argv[1], "-b")) {
        block = strtoul(argv[2], NULL, 0);
        if (block < IO || block > (1 << 20) || (block & (block - 1))) die("-b: block size", -1);
        argc -= 2;
        argv += 2;
    }
    cfg.block_size = block;
    cfg.cache_size = block < 65536 ? block : 65536;
    if (argc < 5) {
        fprintf(stderr, "usage: mklfs [-b BLOCK_SIZE] make IMAGE BLOCK_COUNT DIR [HOSTFILE LFSPATH]...\n"
                        "       mklfs [-b BLOCK_SIZE] cat IMAGE BLOCK_COUNT LFSPATH\n"
                        "       mklfs [-b BLOCK_SIZE] ls IMAGE BLOCK_COUNT DIR\n");
        return 2;
    }
    const char* mode = argv[1];
    cfg.block_count = strtoul(argv[3], NULL, 0);
    lfs_t lfs;
    int err;

    if (!strcmp(mode, "make")) {
        if ((argc - 5) % 2) die("files come in HOSTFILE LFSPATH pairs", -1);
        img_fd = open(argv[2], O_RDWR | O_CREAT | O_EXCL, 0644);
        if (img_fd < 0) { perror(argv[2]); return 1; }
        if ((err = lfs_format(&lfs, &cfg))) die("format", err);
        if ((err = lfs_mount(&lfs, &cfg))) die("mount", err);
        // Mount starts the allocator at a block derived from the metadata's
        // CRCs; start it at 0 so that the files sit right after the superblock.
        lfs.lookahead.start = 0;
        lfs.lookahead.size = 0;
        lfs.lookahead.next = 0;
        if ((err = lfs_mkdir(&lfs, argv[4]))) die(argv[4], err);
        for (int i = 5; i < argc; i += 2) copy_in(&lfs, argv[i], argv[i + 1]);
        if ((err = lfs_fs_traverse(&lfs, note_block, NULL))) die("traverse", err);
        if ((err = lfs_unmount(&lfs))) die("unmount", err);
        if (ftruncate(img_fd, ((off_t)max_used + 1) * block)) { perror("ftruncate"); return 1; }
        fsync(img_fd);
        printf("blocks used: 0..%u of %u; image %llu bytes\n", max_used, cfg.block_count,
               ((unsigned long long)max_used + 1) * block);
        return 0;
    }

    img_fd = open(argv[2], O_RDONLY);
    if (img_fd < 0) { perror(argv[2]); return 1; }
    if ((err = lfs_mount(&lfs, &cfg))) die("mount", err);
    if (!strcmp(mode, "cat")) {
        lfs_file_t f;
        if ((err = lfs_file_open(&lfs, &f, argv[4], LFS_O_RDONLY))) die(argv[4], err);
        static char buf[1 << 20];
        lfs_ssize_t n;
        while ((n = lfs_file_read(&lfs, &f, buf, sizeof buf)) > 0)
            if (fwrite(buf, 1, n, stdout) != (size_t)n) die("stdout", -1);
        if (n < 0) die("read", n);
        lfs_file_close(&lfs, &f);
    } else if (!strcmp(mode, "ls")) {
        lfs_dir_t d;
        struct lfs_info info;
        if ((err = lfs_dir_open(&lfs, &d, argv[4]))) die(argv[4], err);
        while (lfs_dir_read(&lfs, &d, &info) > 0)
            printf("%c %10u %s\n", info.type == LFS_TYPE_DIR ? 'd' : '-', (unsigned)info.size, info.name);
        lfs_dir_close(&lfs, &d);
    } else {
        die("unknown mode", -1);
    }
    lfs_unmount(&lfs);
    return 0;
}
