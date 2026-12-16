#import "SVArchiveExtractor.h"
#import "SVZipArchive.h"
#import <Foundation/Foundation.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef SV_USE_LIBARCHIVE
#include <archive.h>
#include <archive_entry.h>
#endif

int sv_archive_supports_universal_formats(void) {
#ifdef SV_USE_LIBARCHIVE
    return 1;
#else
    return 0;
#endif
}

static void sv_set_err(char *buf, size_t cap, NSString *msg) {
    if (!buf || cap == 0) return;
    const char *s = (msg.length > 0 ? msg : @"解压失败").UTF8String;
    strlcpy(buf, s ? s : "extract error", cap);
}

static NSString *sv_canonical_path(NSURL *url) {
    if (!url.path.length) return @"";
    char resolved[PATH_MAX];
    if (realpath(url.path.fileSystemRepresentation, resolved) != NULL) {
        NSString *rp = [NSFileManager.defaultManager stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
        if (rp.length > 0) return rp;
    }
    return url.URLByResolvingSymlinksInPath.path ?: url.path;
}

static NSString * _Nullable sv_normalize_safe_rel(NSString *rawPath) {
    if (rawPath.length == 0) return nil;
    NSString *s = [rawPath stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
    while ([s hasPrefix:@"/"]) s = [s substringFromIndex:1];
    while ([s hasPrefix:@"./"]) s = [s substringFromIndex:2];
    while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    while ([s containsString:@"//"]) s = [s stringByReplacingOccurrencesOfString:@"//" withString:@"/"];
    while ([s containsString:@"/./"]) s = [s stringByReplacingOccurrencesOfString:@"/./" withString:@"/"];
    if (s.length == 0) return nil;
    if (s.length >= 2 && [s characterAtIndex:1] == ':') return nil;
    for (NSString *comp in [s componentsSeparatedByString:@"/"]) {
        if (comp.length == 0 || [comp isEqualToString:@"."] || [comp isEqualToString:@".."]) return nil;
        for (NSUInteger i = 0; i < comp.length; i++) {
            unichar c = [comp characterAtIndex:i];
            if (c < 0x20 || c == 0x7F) return nil;
        }
    }
    return s;
}

static NSString *sv_sanitize_mod_folder(NSString *raw) {
    if (![raw isKindOfClass:NSString.class] || raw.length == 0) return @"Mod";
    NSMutableString *out = [NSMutableString stringWithCapacity:raw.length];
    NSCharacterSet *forbidden = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|"];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if (c < 0x20 || c == 0x7F || [forbidden characterIsMember:c]) {
            [out appendString:@"_"];
        } else {
            [out appendFormat:@"%C", c];
        }
    }
    NSString *trimmed = [out stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    while ([trimmed hasPrefix:@"."]) {
        trimmed = [[trimmed substringFromIndex:1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    if (trimmed.length == 0 || [trimmed isEqualToString:@"."] || [trimmed isEqualToString:@".."]) return @"Mod";
    if (trimmed.length > 96) return [trimmed substringToIndex:96];
    return trimmed;
}

static NSString * _Nullable sv_decode_entry_name(const char *raw) {
    if (!raw || raw[0] == '\0') return nil;
    size_t len = strlen(raw);
    NSString *s = [[NSString alloc] initWithBytes:raw length:len encoding:NSUTF8StringEncoding];
    if (s) return s;
    NSStringEncoding gb = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
    s = [[NSString alloc] initWithBytes:raw length:len encoding:gb];
    if (s) return s;
    s = [[NSString alloc] initWithBytes:raw length:len encoding:NSShiftJISStringEncoding];
    if (s) return s;
    return [[NSString alloc] initWithBytes:raw length:len encoding:NSISOLatin1StringEncoding];
}

typedef NS_ENUM(NSInteger, SVArchiveKind) {
    SVArchiveKindUnknown = 0,
    SVArchiveKindZIP,
    SVArchiveKindRAR,
    SVArchiveKind7Z,
    SVArchiveKindTAR,
};

static SVArchiveKind sv_detect_archive_kind(NSURL *url) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
    NSData *head = fh ? [fh readDataOfLength:16] : nil;
    [fh closeFile];
    const uint8_t *b = (const uint8_t *)head.bytes;
    NSUInteger n = head.length;
    if (n >= 4 && b[0] == 0x50 && b[1] == 0x4B && ((b[2] == 3 && b[3] == 4) || (b[2] == 5 && b[3] == 6) || (b[2] == 7 && b[3] == 8))) {
        return SVArchiveKindZIP;
    }
    if (n >= 6 && b[0] == 0x52 && b[1] == 0x61 && b[2] == 0x72 && b[3] == 0x21 && b[4] == 0x1A && b[5] == 0x07) {
        return SVArchiveKindRAR;
    }
    if (n >= 6 && b[0] == 0x37 && b[1] == 0x7A && b[2] == 0xBC && b[3] == 0xAF && b[4] == 0x27 && b[5] == 0x1C) {
        return SVArchiveKind7Z;
    }
    if ((n >= 2 && b[0] == 0x1F && b[1] == 0x8B) ||
        (n >= 6 && b[0] == 0xFD && b[1] == 0x37 && b[2] == 0x7A && b[3] == 0x58 && b[4] == 0x5A && b[5] == 0x00)) {
        return SVArchiveKindTAR;
    }
    NSString *ext = url.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"zip"]) return SVArchiveKindZIP;
    if ([ext isEqualToString:@"rar"]) return SVArchiveKindRAR;
    if ([ext isEqualToString:@"7z"]) return SVArchiveKind7Z;
    if ([@[@"tar", @"tgz", @"txz", @"gz", @"xz"] containsObject:ext]) return SVArchiveKindTAR;
    return SVArchiveKindUnknown;
}

#ifdef SV_USE_LIBARCHIVE
static BOOL sv_extract_with_libarchive(NSURL *archiveURL, NSURL *destDir, NSString **errOut) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtURL:destDir withIntermediateDirectories:YES attributes:nil error:nil]) {
        if (errOut) *errOut = @"无法创建临时解压目录";
        return NO;
    }
    NSString *canonRoot = sv_canonical_path(destDir);
    NSString *canonPrefix = [canonRoot hasSuffix:@"/"] ? canonRoot : [canonRoot stringByAppendingString:@"/"];

    struct archive *a = archive_read_new();
    if (!a) {
        if (errOut) *errOut = @"初始化内置解压引擎失败";
        return NO;
    }
    archive_read_support_filter_all(a);
    archive_read_support_format_zip(a);
    archive_read_support_format_rar(a);
    archive_read_support_format_rar5(a);
    archive_read_support_format_7zip(a);
    archive_read_support_format_tar(a);

    int r = archive_read_open_filename(a, archiveURL.path.fileSystemRepresentation, 65536);
    if (r != ARCHIVE_OK) {
        const char *es = archive_error_string(a);
        NSString *msg = es ? [NSString stringWithUTF8String:es] : @"无法打开压缩包";
        archive_read_free(a);
        if (errOut) *errOut = [NSString stringWithFormat:@"解压打开失败：%@", msg];
        return NO;
    }

    struct archive_entry *entry = NULL;
    NSUInteger count = 0;
    uint64_t totalWritten = 0;
    const uint64_t kMaxSingle = 1024ULL * 1024ULL * 1024ULL;
    const uint64_t kMaxTotal = 3ULL * 1024ULL * 1024ULL * 1024ULL;

    while ((r = archive_read_next_header(a, &entry)) == ARCHIVE_OK || r == ARCHIVE_WARN) {
        count++;
        if (count > 25000) {
            archive_read_free(a);
            if (errOut) *errOut = @"压缩包文件数超过安全上限";
            return NO;
        }
        if (archive_entry_is_encrypted(entry)) {
            archive_read_free(a);
            if (errOut) *errOut = @"压缩包设有解压密码，暂不支持加密归档";
            return NO;
        }
        mode_t ftype = archive_entry_filetype(entry);
        if (ftype == AE_IFDIR) { archive_read_data_skip(a); continue; }
        if (ftype == AE_IFLNK) {
            archive_read_free(a);
            if (errOut) *errOut = @"检测到非法符号链接，已拦截";
            return NO;
        }
        if (ftype != 0 && ftype != AE_IFREG) { archive_read_data_skip(a); continue; }

        const char *rawPath = archive_entry_pathname_utf8(entry);
        if (!rawPath) rawPath = archive_entry_pathname(entry);
        NSString *decoded = sv_decode_entry_name(rawPath);
        if (!decoded) { archive_read_data_skip(a); continue; }

        NSString *slash = [decoded stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        if ([slash hasPrefix:@"__MACOSX/"] || [slash.lastPathComponent isEqualToString:@".DS_Store"] ||
            [slash hasSuffix:@"/"] || [slash isEqualToString:@"."]) {
            archive_read_data_skip(a);
            continue;
        }
        NSString *safeRel = sv_normalize_safe_rel(slash);
        if (!safeRel) {
            archive_read_free(a);
            if (errOut) *errOut = [NSString stringWithFormat:@"检测到非法路径：%@", decoded];
            return NO;
        }

        NSString *targetPath = [canonPrefix stringByAppendingString:safeRel];
        NSString *parentPath = targetPath.stringByDeletingLastPathComponent;
        [fm createDirectoryAtPath:parentPath withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *resolvedParent = sv_canonical_path([NSURL fileURLWithPath:parentPath isDirectory:YES]);
        if (!([resolvedParent isEqualToString:canonRoot] || [resolvedParent hasPrefix:canonPrefix])) {
            archive_read_free(a);
            if (errOut) *errOut = @"解压路径逃逸保护触发";
            return NO;
        }

        FILE *fp = fopen(targetPath.fileSystemRepresentation, "wb");
        if (!fp) {
            archive_read_free(a);
            if (errOut) *errOut = [NSString stringWithFormat:@"无法写入文件：%@", safeRel];
            return NO;
        }
        const void *buff = NULL;
        size_t sz = 0;
        la_int64_t off = 0;
        uint64_t fileWritten = 0;
        BOOL ok = YES;
        int dr = ARCHIVE_OK;
        while ((dr = archive_read_data_block(a, &buff, &sz, &off)) == ARCHIVE_OK) {
            if (sz == 0) continue;
            if (fileWritten + sz > kMaxSingle || totalWritten + sz > kMaxTotal) {
                ok = NO;
                if (errOut) *errOut = @"压缩包解压体积超过安全上限";
                break;
            }
            if (fwrite(buff, 1, sz, fp) != sz) {
                ok = NO;
                if (errOut) *errOut = @"写入磁盘失败（请检查剩余存储空间）";
                break;
            }
            fileWritten += sz;
            totalWritten += sz;
        }
        fclose(fp);
        if (!ok || dr != ARCHIVE_EOF) {
            [fm removeItemAtPath:targetPath error:nil];
            if (ok && errOut) {
                const char *es = archive_error_string(a);
                *errOut = es ? [NSString stringWithUTF8String:es] : @"压缩流解码失败";
            }
            archive_read_free(a);
            return NO;
        }
    }
    if (r != ARCHIVE_EOF) {
        const char *es = archive_error_string(a);
        if (errOut) *errOut = es ? [NSString stringWithUTF8String:es] : @"压缩包格式损坏";
        archive_read_free(a);
        return NO;
    }
    archive_read_free(a);
    if (count == 0) {
        if (errOut) *errOut = @"压缩包内没有任何文件";
        return NO;
    }
    return YES;
}
#endif

static BOOL sv_dir_has_manifest(NSURL *dirURL) {
    NSArray<NSURL *> *items = [NSFileManager.defaultManager contentsOfDirectoryAtURL:dirURL
                                                          includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                                             options:0
                                                                               error:nil];
    for (NSURL *u in items) {
        if ([u.lastPathComponent.lowercaseString isEqualToString:@"manifest.json"]) {
            NSNumber *isReg = nil;
            [u getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil];
            if (isReg.boolValue) return YES;
        }
    }
    return NO;
}

static NSArray<NSURL *> *sv_find_manifest_roots(NSURL *rootDir) {
    if (sv_dir_has_manifest(rootDir)) return @[rootDir];
    NSMutableArray<NSURL *> *found = [NSMutableArray array];
    NSDirectoryEnumerator<NSURL *> *en = [NSFileManager.defaultManager enumeratorAtURL:rootDir
                                                            includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                                               options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                          errorHandler:nil];
    for (NSURL *u in en) {
        NSNumber *isDir = nil;
        [u getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
        if (!isDir.boolValue) continue;
        if ([u.lastPathComponent.lowercaseString isEqualToString:@"__macosx"]) {
            [en skipDescendants];
            continue;
        }
        if (sv_dir_has_manifest(u)) {
            [found addObject:u];
            [en skipDescendants];
        }
    }
    return found;
}

int sv_archive_extract_mod_to_dir(const char *archive_path,
                                  const char *mods_dir,
                                  const char *fallback_folder_name,
                                  char *out_top_folders,
                                  size_t out_top_folders_size,
                                  char *err_buf,
                                  size_t err_buf_size) {
    @autoreleasepool {
        if (out_top_folders && out_top_folders_size > 0) out_top_folders[0] = '\0';
        if (!archive_path || !mods_dir) {
            sv_set_err(err_buf, err_buf_size, @"解压参数无效");
            return -1;
        }

        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *archiveURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:archive_path]];
        NSURL *modsURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:mods_dir] isDirectory:YES];
        NSString *fallback = (fallback_folder_name && fallback_folder_name[0] != '\0')
            ? [NSString stringWithUTF8String:fallback_folder_name]
            : archiveURL.lastPathComponent.stringByDeletingPathExtension;
        fallback = sv_sanitize_mod_folder(fallback);

        [fm createDirectoryAtURL:modsURL withIntermediateDirectories:YES attributes:nil error:nil];
        NSURL *stageDir = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES]
                           URLByAppendingPathComponent:[NSString stringWithFormat:@"sv_extract_%@", NSUUID.UUID.UUIDString]
                                           isDirectory:YES];
        [fm createDirectoryAtURL:stageDir withIntermediateDirectories:YES attributes:nil error:nil];

        SVArchiveKind kind = sv_detect_archive_kind(archiveURL);
        BOOL extracted = NO;
        NSString *errMsg = nil;

        if (kind == SVArchiveKindZIP) {
            char zipErr[512] = {0};
            if (sv_zip_extract_to_dir(archive_path, stageDir.path.fileSystemRepresentation, zipErr, sizeof(zipErr)) == 0) {
                extracted = YES;
            } else {
                errMsg = [NSString stringWithUTF8String:zipErr];
#ifdef SV_USE_LIBARCHIVE
                [fm removeItemAtURL:stageDir error:nil];
                [fm createDirectoryAtURL:stageDir withIntermediateDirectories:YES attributes:nil error:nil];
                NSString *laErr = nil;
                if (sv_extract_with_libarchive(archiveURL, stageDir, &laErr)) {
                    extracted = YES;
                    errMsg = nil;
                } else if (laErr.length > 0) {
                    errMsg = laErr;
                }
#endif
            }
        } else if (kind == SVArchiveKindRAR || kind == SVArchiveKind7Z || kind == SVArchiveKindTAR) {
#ifdef SV_USE_LIBARCHIVE
            extracted = sv_extract_with_libarchive(archiveURL, stageDir, &errMsg);
#else
            errMsg = @"当前构建暂未启用 RAR/7Z 解压引擎，请改用 ZIP 或在 LCModHub 中导入";
#endif
        } else {
#ifdef SV_USE_LIBARCHIVE
            extracted = sv_extract_with_libarchive(archiveURL, stageDir, &errMsg);
#else
            errMsg = @"不支持的压缩包格式（仅支持 .zip / .rar / .7z / .tar.gz）";
#endif
        }

        if (!extracted) {
            [fm removeItemAtURL:stageDir error:nil];
            sv_set_err(err_buf, err_buf_size, errMsg ?: @"压缩包解压失败");
            return -2;
        }

        // Smart SMAPI mod-root placement (mirrors LCModHub LCMHModAdapterModSubfolder)
        NSMutableArray<NSString *> *deployedFolders = [NSMutableArray array];
        NSArray<NSURL *> *modRoots = sv_find_manifest_roots(stageDir);
        NSString *stageCanon = sv_canonical_path(stageDir);

        if (modRoots.count > 0) {
            NSMutableSet<NSString *> *used = [NSMutableSet set];
            for (NSURL *rootURL in modRoots) {
                NSString *rootCanon = sv_canonical_path(rootURL);
                NSString *baseName = [rootCanon isEqualToString:stageCanon]
                    ? fallback
                    : sv_sanitize_mod_folder(rootURL.lastPathComponent);
                if (baseName.length == 0 || [baseName.lowercaseString isEqualToString:@"mods"]) {
                    baseName = fallback;
                }
                NSString *finalName = baseName;
                NSUInteger suffix = 2;
                while ([used containsObject:finalName.lowercaseString]) {
                    finalName = [NSString stringWithFormat:@"%@_%lu", baseName, (unsigned long)suffix++];
                }
                [used addObject:finalName.lowercaseString];

                NSURL *dst = [modsURL URLByAppendingPathComponent:finalName isDirectory:YES];
                [fm removeItemAtURL:dst error:nil];
                NSError *mvErr = nil;
                if (![fm moveItemAtURL:rootURL toURL:dst error:&mvErr]) {
                    if (![fm copyItemAtURL:rootURL toURL:dst error:&mvErr]) {
                        [fm removeItemAtURL:stageDir error:nil];
                        sv_set_err(err_buf, err_buf_size, mvErr.localizedDescription ?: @"写入模组目录失败");
                        return -3;
                    }
                }
                [deployedFolders addObject:finalName];
            }
        } else {
            // Fallback for non-manifest packs: copy top-level folders or wrap loose files into fallback/
            NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:stageDir
                                        includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                           options:NSDirectoryEnumerationSkipsHiddenFiles
                                                             error:nil];
            BOOL allDirs = (items.count > 0);
            for (NSURL *it in items) {
                if ([it.lastPathComponent.lowercaseString isEqualToString:@"__macosx"]) continue;
                NSNumber *isDir = nil;
                [it getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
                if (!isDir.boolValue) { allDirs = NO; break; }
            }
            if (allDirs) {
                for (NSURL *it in items) {
                    if ([it.lastPathComponent.lowercaseString isEqualToString:@"__macosx"]) continue;
                    NSString *finalName = sv_sanitize_mod_folder(it.lastPathComponent);
                    NSURL *dst = [modsURL URLByAppendingPathComponent:finalName isDirectory:YES];
                    [fm removeItemAtURL:dst error:nil];
                    if ([fm moveItemAtURL:it toURL:dst error:nil] || [fm copyItemAtURL:it toURL:dst error:nil]) {
                        [deployedFolders addObject:finalName];
                    }
                }
            } else if (items.count > 0) {
                NSURL *dst = [modsURL URLByAppendingPathComponent:fallback isDirectory:YES];
                [fm removeItemAtURL:dst error:nil];
                if ([fm moveItemAtURL:stageDir toURL:dst error:nil] || [fm copyItemAtURL:stageDir toURL:dst error:nil]) {
                    [deployedFolders addObject:fallback];
                }
            }
        }

        [fm removeItemAtURL:stageDir error:nil];
        if (deployedFolders.count == 0) {
            sv_set_err(err_buf, err_buf_size, @"压缩包内未找到可安装的模组文件");
            return -4;
        }
        if (out_top_folders && out_top_folders_size > 0) {
            NSString *joined = [deployedFolders componentsJoinedByString:@"\n"];
            strlcpy(out_top_folders, joined.UTF8String, out_top_folders_size);
        }
        return 0;
    }
}
