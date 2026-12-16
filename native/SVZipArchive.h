#ifndef SVMONO_ZIP_ARCHIVE_H
#define SVMONO_ZIP_ARCHIVE_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Extracts a standard ZIP archive (STORE and DEFLATE via system zlib) into dest_dir.
// Protects against zip-slip path traversal. Returns 0 on success, non-zero error code otherwise.
int sv_zip_extract_to_dir(const char *zip_path, const char *dest_dir, char *err_buf, size_t err_buf_size);

#ifdef __cplusplus
}
#endif

#endif // SVMONO_ZIP_ARCHIVE_H
