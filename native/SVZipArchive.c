// Lightweight pure-C ZIP extractor using iOS system zlib (-lz).
// Used by the built-in SwiftUI Mod Manager to import .zip mods from Files and NexusMods.

#include "SVZipArchive.h"

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <zlib.h>

static uint16_t rd16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void set_err(char *buf, size_t sz, const char *msg) {
    if (buf && sz > 0) {
        snprintf(buf, sz, "%s", msg ? msg : "unknown error");
    }
}

static int mkdir_p(const char *path) {
    char tmp[1024];
    if (strlen(path) >= sizeof(tmp))
        return -1;
    strcpy(tmp, path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    if (mkdir(tmp, 0755) != 0 && errno != EEXIST)
        return -1;
    return 0;
}

static int is_safe_relative_path(const char *rel) {
    if (!rel || !rel[0] || rel[0] == '/' || rel[0] == '\\')
        return 0;
    const char *p = rel;
    while (*p) {
        if (p[0] == '.' && p[1] == '.' && (p[2] == '/' || p[2] == '\\' || p[2] == '\0'))
            return 0;
        p++;
    }
    return 1;
}

int sv_zip_extract_to_dir(const char *zip_path, const char *dest_dir, char *err_buf, size_t err_buf_size) {
    FILE *fp = fopen(zip_path, "rb");
    if (!fp) {
        set_err(err_buf, err_buf_size, "Cannot open zip archive");
        return -1;
    }

    if (fseek(fp, 0, SEEK_END) != 0) {
        fclose(fp);
        set_err(err_buf, err_buf_size, "Cannot seek zip archive");
        return -2;
    }
    long file_size = ftell(fp);
    if (file_size < 22) {
        fclose(fp);
        set_err(err_buf, err_buf_size, "Archive too small to be a valid ZIP");
        return -3;
    }

    // Locate End of Central Directory (EOCD) within last 65557 bytes.
    long search_len = file_size < 65557 ? file_size : 65557;
    uint8_t *tail = (uint8_t *)malloc((size_t)search_len);
    if (!tail) {
        fclose(fp);
        set_err(err_buf, err_buf_size, "Out of memory");
        return -4;
    }
    fseek(fp, file_size - search_len, SEEK_SET);
    if (fread(tail, 1, (size_t)search_len, fp) != (size_t)search_len) {
        free(tail);
        fclose(fp);
        set_err(err_buf, err_buf_size, "Read error locating EOCD");
        return -5;
    }

    long eocd_pos = -1;
    for (long i = search_len - 22; i >= 0; i--) {
        if (rd32(tail + i) == 0x06054b50u) {
            eocd_pos = i;
            break;
        }
    }
    if (eocd_pos < 0) {
        free(tail);
        fclose(fp);
        set_err(err_buf, err_buf_size, "Invalid ZIP: EOCD signature not found");
        return -6;
    }

    uint16_t entry_count = rd16(tail + eocd_pos + 10);
    uint32_t cd_size = rd32(tail + eocd_pos + 12);
    uint32_t cd_offset = rd32(tail + eocd_pos + 16);
    free(tail);

    if ((long)cd_offset + (long)cd_size > file_size) {
        fclose(fp);
        set_err(err_buf, err_buf_size, "Corrupt ZIP central directory");
        return -7;
    }

    uint8_t *cd = (uint8_t *)malloc(cd_size);
    if (!cd) {
        fclose(fp);
        set_err(err_buf, err_buf_size, "Out of memory reading central directory");
        return -8;
    }
    fseek(fp, (long)cd_offset, SEEK_SET);
    if (fread(cd, 1, cd_size, fp) != cd_size) {
        free(cd);
        fclose(fp);
        set_err(err_buf, err_buf_size, "Failed reading central directory");
        return -9;
    }

    mkdir_p(dest_dir);

    size_t pos = 0;
    for (uint16_t idx = 0; idx < entry_count && pos + 46 <= cd_size; idx++) {
        if (rd32(cd + pos) != 0x02014b50u)
            break;
        uint16_t method = rd16(cd + pos + 10);
        uint32_t comp_size = rd32(cd + pos + 20);
        uint32_t uncomp_size = rd32(cd + pos + 24);
        uint16_t name_len = rd16(cd + pos + 28);
        uint16_t extra_len = rd16(cd + pos + 30);
        uint16_t comment_len = rd16(cd + pos + 32);
        uint32_t local_off = rd32(cd + pos + 42);

        if (pos + 46 + name_len > cd_size)
            break;

        char rel[768];
        size_t copy_len = name_len < sizeof(rel) - 1 ? name_len : sizeof(rel) - 1;
        memcpy(rel, cd + pos + 46, copy_len);
        rel[copy_len] = '\0';
        for (size_t i = 0; i < copy_len; i++) {
            if (rel[i] == '\\') rel[i] = '/';
        }

        pos += 46 + name_len + extra_len + comment_len;

        if (!is_safe_relative_path(rel))
            continue;
        if (strncmp(rel, "__MACOSX/", 9) == 0)
            continue;

        char full_path[1536];
        snprintf(full_path, sizeof(full_path), "%s/%s", dest_dir, rel);

        if (rel[copy_len - 1] == '/') {
            mkdir_p(full_path);
            continue;
        }

        // Ensure parent directory exists.
        char *slash = strrchr(full_path, '/');
        if (slash) {
            *slash = '\0';
            mkdir_p(full_path);
            *slash = '/';
        }

        // Read local file header.
        uint8_t lfh[30];
        fseek(fp, (long)local_off, SEEK_SET);
        if (fread(lfh, 1, 30, fp) != 30 || rd32(lfh) != 0x04034b50u) {
            free(cd);
            fclose(fp);
            set_err(err_buf, err_buf_size, "Corrupt ZIP local file header");
            return -10;
        }
        uint16_t l_name_len = rd16(lfh + 26);
        uint16_t l_extra_len = rd16(lfh + 28);
        fseek(fp, (long)(local_off + 30 + l_name_len + l_extra_len), SEEK_SET);

        uint8_t *comp_buf = (uint8_t *)malloc(comp_size > 0 ? comp_size : 1);
        if (!comp_buf) {
            free(cd);
            fclose(fp);
            set_err(err_buf, err_buf_size, "Out of memory extracting entry");
            return -11;
        }
        if (comp_size > 0 && fread(comp_buf, 1, comp_size, fp) != comp_size) {
            free(comp_buf);
            free(cd);
            fclose(fp);
            set_err(err_buf, err_buf_size, "Truncated ZIP entry");
            return -12;
        }

        FILE *out = fopen(full_path, "wb");
        if (!out) {
            free(comp_buf);
            continue;
        }

        if (method == 0) {
            if (comp_size > 0)
                fwrite(comp_buf, 1, comp_size, out);
        } else if (method == 8) {
            z_stream strm;
            memset(&strm, 0, sizeof(strm));
            strm.next_in = comp_buf;
            strm.avail_in = comp_size;
            if (inflateInit2(&strm, -MAX_WBITS) == Z_OK) {
                uint8_t out_chunk[32768];
                int ret;
                do {
                    strm.next_out = out_chunk;
                    strm.avail_out = sizeof(out_chunk);
                    ret = inflate(&strm, Z_NO_FLUSH);
                    size_t have = sizeof(out_chunk) - strm.avail_out;
                    if (have > 0)
                        fwrite(out_chunk, 1, have, out);
                } while (ret == Z_OK);
                inflateEnd(&strm);
            } else {
                (void)uncomp_size;
            }
        }
        fclose(out);
        free(comp_buf);
    }

    free(cd);
    fclose(fp);
    return 0;
}
