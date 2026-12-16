#ifndef SVMONO_ARCHIVE_EXTRACTOR_H
#define SVMONO_ARCHIVE_EXTRACTOR_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Returns 1 if static libarchive (RAR4/RAR5/7Z/TAR/ZIP) is compiled in, 0 if ZIP-only.
int sv_archive_supports_universal_formats(void);

// Extracts a Stardew Valley mod archive (.zip / .rar / .7z / .tar.gz) safely into mods_dir,
// automatically isolating manifest.json roots into per-mod subfolders (preserving Unicode & [CP] names).
// If out_top_folders != NULL, writes newline-separated top-level deployed folder names.
// Returns 0 on success, non-zero on error (with message in err_buf).
int sv_archive_extract_mod_to_dir(const char *archive_path,
                                  const char *mods_dir,
                                  const char *fallback_folder_name,
                                  char *out_top_folders,
                                  size_t out_top_folders_size,
                                  char *err_buf,
                                  size_t err_buf_size);

#ifdef __cplusplus
}
#endif

#endif // SVMONO_ARCHIVE_EXTRACTOR_H
