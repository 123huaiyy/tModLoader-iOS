#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const SVDownloadErrorDomain;

typedef NS_ENUM(NSInteger, SVDownloadErrorCode) {
    SVDownloadErrorCancelled = 1,
    SVDownloadErrorInvalidURL = 2,
    SVDownloadErrorHTTPFailed = 3,
    SVDownloadErrorAuthOrExpired = 4, // 401/403/410 -> caller may fallback to WKDownload
    SVDownloadErrorIOFailed = 5,
    SVDownloadErrorRetriesExhausted = 6,
};

@interface SVDownloadRequest : NSObject
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, copy, nullable) NSString *suggestedFileName;
@property (nonatomic, copy, nullable) NSString *cookieHeader;
@property (nonatomic, copy, nullable) NSString *referer;
@property (nonatomic, copy, nullable) NSString *userAgent;
@property (nonatomic, copy, nullable) NSDictionary<NSString *, NSString *> *extraHeaders;
@property (nonatomic, assign) NSUInteger maxConnections; // Default 6 (clamped 1..8)
@property (nonatomic, strong, nullable) NSURL *destinationURL;
@end

@interface SVDownloadProgress : NSObject
@property (nonatomic, assign) int64_t bytesDownloaded;
@property (nonatomic, assign) int64_t totalBytes; // -1 if unknown
@property (nonatomic, assign) double fraction;    // 0.0..1.0
@property (nonatomic, assign) double bytesPerSecond;
@property (nonatomic, assign) NSUInteger activeConnections;
@property (nonatomic, assign) NSUInteger configuredConnections;
@property (nonatomic, assign) BOOL supportsMultiStream;
@property (nonatomic, assign) BOOL isPaused;
@property (nonatomic, assign) NSUInteger retryCount;
@property (nonatomic, copy) NSString *statusMessage;
@property (nonatomic, copy) NSString *resolvedFileName;
@property (nonatomic, copy) NSString *directURLString;
@end

@interface SVDownloadTask : NSObject
@property (nonatomic, readonly) BOOL isPaused;
@property (nonatomic, readonly) BOOL isCancelled;
@property (nonatomic, readonly) BOOL isFinished;
@property (nonatomic, copy, readonly) NSString *directURLString;
- (void)pause;
- (void)resume;
- (void)cancel;
@end

@interface SVDownloader : NSObject

+ (instancetype)sharedDownloader NS_SWIFT_NAME(shared());
+ (NSURL *)downloadsDirectoryURL;

/// Motrix/aria2-style multi-stream HTTP Range downloader (aligned 1:1 with LCModHub's LCMHDownloader).
/// Supports 1..8 parallel Range chunks, breakpoint .svpart writes, auto-retry, 429 concurrency backoff,
/// pause/resume/cancel, and automatic single-stream fallback.
- (SVDownloadTask *)startDownloadWithRequest:(SVDownloadRequest *)request
                                    progress:(nullable void (^)(SVDownloadProgress *progress))progress
                                  completion:(void (^)(NSURL * _Nullable localFileURL,
                                                       NSString * _Nullable fileName,
                                                       NSError * _Nullable error))completion
    NS_SWIFT_NAME(startDownload(with:progress:completion:));

+ (nullable NSString *)parseFilenameFromContentDisposition:(nullable NSString *)header
    NS_SWIFT_NAME(parseFilename(fromContentDisposition:));
+ (int64_t)parseTotalLengthFromContentRange:(nullable NSString *)header;
+ (NSString *)formatBytes:(uint64_t)bytes;

@end

NS_ASSUME_NONNULL_END
