#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define FAT_MAGIC 0xcafebabeU
#define MH_MAGIC_64 0xfeedfacfU
#define CPU_TYPE_X86_64 0x01000007U
#define CPU_TYPE_ARM64 0x0100000cU
#define LC_SYMTAB 0x2U
#define LC_ID_DYLIB 0xdU
#define LC_LOAD_DYLIB 0xcU
#define LC_LOAD_WEAK_DYLIB 0x80000018U
#define LC_REEXPORT_DYLIB 0x1fU
#define LC_LOAD_UPWARD_DYLIB 0x23U
#define LC_LAZY_LOAD_DYLIB 0x20U
#define N_UNDF 0x0U
#define N_TYPE 0x0eU
#define N_PEXT 0x10U
#define N_EXT 0x01U

typedef struct {
    unsigned char *data;
    size_t len;
} filebuf;

typedef struct {
    uint32_t off;
    uint32_t size;
    uint32_t cputype;
} slice;

static uint32_t rd32(const unsigned char *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint32_t rd32be(const unsigned char *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static int read_file(const char *path, filebuf *out) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        fprintf(stderr, "%s: %s\n", path, strerror(errno));
        return 1;
    }
    if (fseek(f, 0, SEEK_END) != 0) return 1;
    long end = ftell(f);
    if (end < 0 || fseek(f, 0, SEEK_SET) != 0) return 1;
    out->len = (size_t)end;
    out->data = malloc(out->len ? out->len : 1);
    if (!out->data || fread(out->data, 1, out->len, f) != out->len) {
        fprintf(stderr, "%s: cannot read\n", path);
        fclose(f);
        return 1;
    }
    fclose(f);
    return 0;
}

static const char *arch_name(uint32_t cpu) {
    if (cpu == CPU_TYPE_ARM64) return "arm64";
    if (cpu == CPU_TYPE_X86_64) return "x86_64";
    return NULL;
}

static int slices(filebuf *f, slice **out, size_t *count) {
    if (f->len < 32) {
        fprintf(stderr, "not a 64-bit Mach-O file\n");
        return 1;
    }
    slice *s = NULL;
    size_t n = 0;
    if (rd32be(f->data) == FAT_MAGIC) {
        uint32_t nfat = rd32be(f->data + 4);
        if (!nfat || nfat > 256 || f->len < 8 + (size_t)nfat * 20) {
            fprintf(stderr, "bad fat Mach-O header\n");
            return 1;
        }
        s = calloc(nfat, sizeof(*s));
        if (!s) return 1;
        for (uint32_t i = 0; i < nfat; i++) {
            const unsigned char *p = f->data + 8 + i * 20;
            s[i].cputype = rd32be(p);
            s[i].off = rd32be(p + 8);
            s[i].size = rd32be(p + 12);
            if ((uint64_t)s[i].off + s[i].size > f->len || s[i].size < 32 || rd32(f->data + s[i].off) != MH_MAGIC_64) {
                fprintf(stderr, "bad Mach-O slice\n");
                free(s);
                return 1;
            }
        }
        n = nfat;
    } else if (rd32(f->data) == MH_MAGIC_64) {
        s = calloc(1, sizeof(*s));
        if (!s) return 1;
        s[0].off = 0;
        s[0].size = (uint32_t)f->len;
        s[0].cputype = rd32(f->data + 4);
        n = 1;
    } else {
        fprintf(stderr, "not a 64-bit Mach-O file\n");
        return 1;
    }
    *out = s;
    *count = n;
    return 0;
}

static slice *find_arch(slice *s, size_t n, const char *arch) {
    uint32_t want = 0;
    if (!strcmp(arch, "arm64")) want = CPU_TYPE_ARM64;
    else if (!strcmp(arch, "x86_64")) want = CPU_TYPE_X86_64;
    else return NULL;
    for (size_t i = 0; i < n; i++) if (s[i].cputype == want) return &s[i];
    return NULL;
}

static int valid_cmd(filebuf *f, slice *sl, size_t pos, uint32_t *cmd, uint32_t *size) {
    if (pos + 8 > (uint64_t)sl->off + sl->size || pos + 8 > f->len) return 0;
    *cmd = rd32(f->data + pos);
    *size = rd32(f->data + pos + 4);
    return *size >= 8 && pos + *size <= f->len && pos + *size <= (uint64_t)sl->off + sl->size;
}

static int dylib_command(filebuf *f, slice *sl, uint32_t wanted, char *out, size_t outsz, uint32_t *version) {
    uint32_t ncmds = rd32(f->data + sl->off + 16);
    size_t pos = sl->off + 32;
    for (uint32_t i = 0; i < ncmds; i++) {
        uint32_t cmd, size;
        if (!valid_cmd(f, sl, pos, &cmd, &size)) break;
        if (cmd == wanted && size >= 24) {
            uint32_t noff = rd32(f->data + pos + 8);
            if (noff < size) {
                size_t max = size - noff;
                const unsigned char *s = f->data + pos + noff;
                const unsigned char *z = memchr(s, 0, max);
                if (z) {
                    size_t n = (size_t)(z - s);
                    if (n >= outsz) n = outsz - 1;
                    memcpy(out, s, n);
                    out[n] = 0;
                    if (version) *version = rd32(f->data + pos + 20);
                    return 0;
                }
            }
        }
        pos += size;
    }
    return 1;
}

static int find_symtab(filebuf *f, slice *sl, uint32_t *symoff, uint32_t *nsyms, uint32_t *stroff, uint32_t *strsize) {
    uint32_t ncmds = rd32(f->data + sl->off + 16);
    size_t pos = sl->off + 32;
    for (uint32_t i = 0; i < ncmds; i++) {
        uint32_t cmd, size;
        if (!valid_cmd(f, sl, pos, &cmd, &size)) break;
        if (cmd == LC_SYMTAB && size >= 24) {
            *symoff = rd32(f->data + pos + 8);
            *nsyms = rd32(f->data + pos + 12);
            *stroff = rd32(f->data + pos + 16);
            *strsize = rd32(f->data + pos + 20);
            uint64_t end1 = (uint64_t)sl->off + *symoff + (uint64_t)*nsyms * 16;
            uint64_t end2 = (uint64_t)sl->off + *stroff + *strsize;
            if (end1 <= (uint64_t)sl->off + sl->size && end2 <= (uint64_t)sl->off + sl->size) return 0;
            fprintf(stderr, "truncated symbol table\n");
            return 1;
        }
        pos += size;
    }
    fprintf(stderr, "no symbol table\n");
    return 1;
}

static int load_ordinals(filebuf *f, slice *sl, const char *want) {
    uint32_t ncmds = rd32(f->data + sl->off + 16);
    size_t pos = sl->off + 32;
    int ordinal = 0;
    for (uint32_t i = 0; i < ncmds; i++) {
        uint32_t cmd, size;
        if (!valid_cmd(f, sl, pos, &cmd, &size)) break;
        if (cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB || cmd == LC_REEXPORT_DYLIB ||
            cmd == LC_LOAD_UPWARD_DYLIB || cmd == LC_LAZY_LOAD_DYLIB) {
            ordinal++;
            uint32_t noff = rd32(f->data + pos + 8);
            if (noff < size) {
                const char *name = (const char *)(f->data + pos + noff);
                size_t max = size - noff;
                if (memchr(name, 0, max) && strlen(name) < max && !strcmp(name, want)) return ordinal;
            }
        }
        pos += size;
    }
    return 0;
}

static int load_compat_version(filebuf *f, slice *sl, const char *want, uint32_t *version) {
    uint32_t ncmds = rd32(f->data + sl->off + 16);
    size_t pos = sl->off + 32;
    for (uint32_t i = 0; i < ncmds; i++) {
        uint32_t cmd, size;
        if (!valid_cmd(f, sl, pos, &cmd, &size)) break;
        if ((cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB || cmd == LC_REEXPORT_DYLIB ||
             cmd == LC_LOAD_UPWARD_DYLIB || cmd == LC_LAZY_LOAD_DYLIB) && size >= 24) {
            uint32_t noff = rd32(f->data + pos + 8);
            if (noff < size) {
                const char *name = (const char *)(f->data + pos + noff);
                size_t max = size - noff;
                if (memchr(name, 0, max) && strlen(name) < max && !strcmp(name, want)) {
                    *version = rd32(f->data + pos + 20);
                    return 0;
                }
            }
        }
        pos += size;
    }
    return 1;
}

static const char *symname(filebuf *f, slice *sl, uint32_t stroff, uint32_t strsize, uint32_t index) {
    if (index >= strsize) return NULL;
    const char *s = (const char *)(f->data + sl->off + stroff + index);
    size_t max = strsize - index;
    return memchr(s, 0, max) ? s : NULL;
}

static int scan_symbols(filebuf *f, slice *sl, int imports, const char *install_name) {
    uint32_t symoff, nsyms, stroff, strsize;
    if (find_symtab(f, sl, &symoff, &nsyms, &stroff, &strsize)) return 1;
    int wanted_ordinal = 0;
    if (imports) {
        wanted_ordinal = load_ordinals(f, sl, install_name);
        if (!wanted_ordinal) {
            fprintf(stderr, "binary does not link %s\n", install_name);
            return 1;
        }
    }
    for (uint32_t i = 0; i < nsyms; i++) {
        const unsigned char *n = f->data + sl->off + symoff + (size_t)i * 16;
        uint32_t strx = rd32(n);
        uint8_t type = n[4];
        uint16_t desc = (uint16_t)(n[6] | ((uint16_t)n[7] << 8));
        const char *name = symname(f, sl, stroff, strsize, strx);
        if (!name || !*name || !(type & N_EXT) || (type & N_PEXT)) continue;
        if (imports) {
            int ordinal = (desc >> 8) & 0xff;
            if ((type & N_TYPE) == N_UNDF && ordinal == wanted_ordinal) puts(name);
        } else if ((type & N_TYPE) != N_UNDF) {
            puts(name);
        }
    }
    return 0;
}

static void version_string(uint32_t v, char *out, size_t n) {
    snprintf(out, n, "%u.%u.%u", v >> 16, (v >> 8) & 0xff, v & 0xff);
}

int main(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: macho-scan archs|install-name <binary>\n"
                        "       macho-scan compat-version <binary> [arch]\n"
                        "       macho-scan required-compat <binary> <arch> <install-name>\n"
                        "       macho-scan imports|exports <binary> <arch> [install-name]\n");
        return 2;
    }
    const char *op = argv[1];
    filebuf f = {0};
    if (read_file(argv[2], &f)) return 1;
    slice *sl = NULL;
    size_t count = 0;
    int rc = 1;
    if (slices(&f, &sl, &count)) goto done;

    if (!strcmp(op, "archs") && argc == 3) {
        for (size_t i = 0; i < count; i++) {
            const char *name = arch_name(sl[i].cputype);
            if (name) puts(name);
            else printf("cpu-0x%x\n", sl[i].cputype);
        }
        rc = 0;
    } else if (!strcmp(op, "install-name") && argc == 3) {
        char name[4096];
        if (dylib_command(&f, &sl[0], LC_ID_DYLIB, name, sizeof(name), NULL)) {
            fprintf(stderr, "no dylib identification command\n");
        } else {
            puts(name);
            rc = 0;
        }
    } else if (!strcmp(op, "compat-version") && (argc == 3 || argc == 4)) {
        slice *one = &sl[0];
        if (argc == 4) {
            one = find_arch(sl, count, argv[3]);
            if (!one) {
                fprintf(stderr, "no %s slice\n", argv[3]);
                goto done;
            }
        }
        char name[4096];
        uint32_t version = 0;
        if (dylib_command(&f, one, LC_ID_DYLIB, name, sizeof(name), &version)) {
            fprintf(stderr, "no dylib identification command\n");
        } else {
            char v[64];
            version_string(version, v, sizeof(v));
            puts(v);
            rc = 0;
        }
    } else if (!strcmp(op, "required-compat") && argc == 5) {
        slice *one = find_arch(sl, count, argv[3]);
        if (!one) {
            fprintf(stderr, "no %s slice\n", argv[3]);
            goto done;
        }
        uint32_t version = 0;
        if (load_compat_version(&f, one, argv[4], &version)) {
            fprintf(stderr, "binary does not link %s\n", argv[4]);
        } else {
            char v[64];
            version_string(version, v, sizeof(v));
            puts(v);
            rc = 0;
        }
    } else if ((!strcmp(op, "imports") || !strcmp(op, "exports")) && argc >= 4) {
        int imports = !strcmp(op, "imports");
        if ((imports && argc != 5) || (!imports && argc != 4)) {
            fprintf(stderr, "wrong argument count\n");
            goto done;
        }
        slice *one = find_arch(sl, count, argv[3]);
        if (!one) fprintf(stderr, "no %s slice\n", argv[3]);
        else rc = scan_symbols(&f, one, imports, imports ? argv[4] : NULL);
    } else {
        fprintf(stderr, "unknown operation\n");
    }

done:
    free(sl);
    free(f.data);
    return rc;
}
