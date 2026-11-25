#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define FAT_MAGIC 0xcafebabeU
#define MH_MAGIC_64 0xfeedfacfU
#define LC_LOAD_DYLIB 0xcU
#define LC_SEGMENT_64 0x19U

static uint32_t rd32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint32_t rd32be(const unsigned char *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static void wr32(unsigned char *p, uint32_t v) {
    p[0] = (unsigned char)v;
    p[1] = (unsigned char)(v >> 8);
    p[2] = (unsigned char)(v >> 16);
    p[3] = (unsigned char)(v >> 24);
}

static int inject_slice(unsigned char *buf, size_t len, uint32_t off, const char *path, int *changed) {
    if ((size_t)off + 32 > len || rd32(buf + off) != MH_MAGIC_64) {
        fprintf(stderr, "not a 64-bit Mach-O slice\n");
        return 1;
    }
    uint32_t ncmds = rd32(buf + off + 16);
    uint32_t sizeofcmds = rd32(buf + off + 20);
    size_t cur = (size_t)off + 32;
    uint32_t first_section = 0;
    int have_section = 0;

    for (uint32_t n = 0; n < ncmds; n++) {
        if (cur + 8 > len) {
            fprintf(stderr, "truncated load commands\n");
            return 1;
        }
        uint32_t cmd = rd32(buf + cur);
        uint32_t size = rd32(buf + cur + 4);
        if (size < 8 || cur + size > len) {
            fprintf(stderr, "bad load command size\n");
            return 1;
        }
        if (cmd == LC_LOAD_DYLIB) {
            uint32_t name_off = rd32(buf + cur + 8);
            if (name_off < size && cur + name_off < len) {
                const char *name = (const char *)(buf + cur + name_off);
                size_t max = size - name_off;
                if (memchr(name, 0, max) && strlen(name) < max && strcmp(name, path) == 0) {
                    *changed = 0;
                    return 0;
                }
            }
        }
        if (cmd == LC_SEGMENT_64 && size >= 72) {
            uint32_t nsects = rd32(buf + cur + 64);
            for (uint32_t i = 0; i < nsects; i++) {
                size_t s = cur + 72 + (size_t)i * 80;
                if (s + 52 > cur + size) break;
                uint32_t sect_off = rd32(buf + s + 48);
                if (sect_off && (!have_section || sect_off < first_section)) {
                    first_section = sect_off;
                    have_section = 1;
                }
            }
        }
        cur += size;
    }

    size_t name_len = strlen(path) + 1;
    uint32_t cmdsize = (uint32_t)((24 + name_len + 7) & ~(size_t)7);
    uint32_t end = 32 + sizeofcmds;
    if (have_section && (uint64_t)end + cmdsize > first_section) {
        fprintf(stderr, "no room for another load command\n");
        return 1;
    }
    if ((size_t)off + end + cmdsize > len) {
        fprintf(stderr, "truncated load command area\n");
        return 1;
    }
    for (uint32_t i = 0; i < cmdsize; i++) {
        if (buf[off + end + i]) {
            fprintf(stderr, "load command area is not empty\n");
            return 1;
        }
    }

    unsigned char cmd[24] = {0};
    wr32(cmd, LC_LOAD_DYLIB);
    wr32(cmd + 4, cmdsize);
    wr32(cmd + 8, 24);
    wr32(cmd + 12, 2);
    wr32(cmd + 16, 0x10000);
    wr32(cmd + 20, 0x10000);
    memcpy(buf + off + end, cmd, sizeof(cmd));
    memcpy(buf + off + end + 24, path, name_len);
    wr32(buf + off + 16, ncmds + 1);
    wr32(buf + off + 20, sizeofcmds + cmdsize);
    *changed = 1;
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: inject <binary> <dylib install path>\n");
        return 1;
    }
    const char *binary = argv[1];
    const char *path = argv[2];
    FILE *f = fopen(binary, "rb");
    if (!f) {
        fprintf(stderr, "%s: %s\n", binary, strerror(errno));
        return 1;
    }
    if (fseek(f, 0, SEEK_END) != 0) return 1;
    long flen = ftell(f);
    if (flen < 0 || fseek(f, 0, SEEK_SET) != 0) return 1;
    size_t len = (size_t)flen;
    unsigned char *buf = malloc(len ? len : 1);
    if (!buf || fread(buf, 1, len, f) != len) {
        fprintf(stderr, "%s: cannot read\n", binary);
        fclose(f);
        free(buf);
        return 1;
    }
    fclose(f);

    uint32_t offsets[256];
    size_t count = 0;
    if (len >= 8 && rd32be(buf) == FAT_MAGIC) {
        uint32_t nfat = rd32be(buf + 4);
        if (nfat > 256 || len < 8 + (size_t)nfat * 20) {
            fprintf(stderr, "bad fat Mach-O header\n");
            free(buf);
            return 1;
        }
        for (uint32_t i = 0; i < nfat; i++) offsets[count++] = rd32be(buf + 8 + i * 20 + 8);
    } else {
        offsets[count++] = 0;
    }

    int any_changed = 0;
    for (size_t i = 0; i < count; i++) {
        int changed = 0;
        if (inject_slice(buf, len, offsets[i], path, &changed)) {
            free(buf);
            return 1;
        }
        if (changed) any_changed = 1;
    }

    f = fopen(binary, "wb");
    if (!f || fwrite(buf, 1, len, f) != len || fclose(f) != 0) {
        fprintf(stderr, "%s: cannot write\n", binary);
        free(buf);
        return 1;
    }
    printf("%s %s into %zu slice(s)\n", any_changed ? "injected" : "already present", path, count);
    free(buf);
    return 0;
}
