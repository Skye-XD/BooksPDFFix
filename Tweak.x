// Apple Books saves PDF annotations with
//   [pdfDocument writeToURL:url withOptions:@{kPDFDocumentWriteOption_UseAppendMode: @YES}]
// Append mode adds every changed object to the end of the file as an incremental
// update and never drops older revisions, so the file grows on every save.
//
// While a book is open, saves stay exactly as Books does them (fast appends).
// When the book is closed, the file is rewritten once, losslessly (Compactor.cpp,
// qpdf): only the latest revision is kept, duplicate fonts/images are merged and
// streams are recompressed. A HUD shows progress meanwhile. At launch, PDFs in
// the Books library that already carry appended revisions are compacted too.
// Fallback: if a file still balloons past 150 MB mid-session, it is compacted
// right away under a separate "fallback" HUD.

#import <UIKit/UIKit.h>
#import <PDFKit/PDFKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#include <dlfcn.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include "Compactor.h"

static NSString *const kLibraryDir = @"/var/mobile/Media/Books/Purchases";
static const char *const kMarkerXattr = "com.local.bookspdffix.compacted";
static const unsigned long long kFallbackSize = 150ull * 1024 * 1024;

static os_log_t sLog;
static dispatch_queue_t sCompactQueue;
// Held while a PDF on disk is written or replaced, by Books or by us.
static NSLock *sFileLock;
// Path -> when we last replaced it. PDFDocuments loaded before that must not
// append to the new file: their offsets describe the old one.
static NSMutableDictionary<NSString *, NSDate *> *sCompactedAt;
static char kLoadedAtKey;
// Set on a PDFDocument whose source file we replaced. Its incremental state
// describes the old file, so it may never append again, only write whole.
static char kStaleKey;
// Paths with a compaction queued or running; guarded by @synchronized.
static NSMutableSet<NSString *> *sQueued;

@interface BKPDFModernBookViewController : UIViewController
- (PDFDocument *)pdfDocument;
@end

// Books' URL -> PDFDocument cache. Reopening a book takes the document from here
// when present, so a document loaded before we replaced the file would be reused.
@protocol BPFPdfCache <NSObject>
+ (id)sharedInstance;
- (void)removeCacheObjectForURL:(NSURL *)url;
@end

static void EvictFromBooksCache(NSURL *url) {
    Class cls = objc_getClass("AEPdfCache");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return;
    id<BPFPdfCache> cache = [(id<BPFPdfCache>)cls sharedInstance];
    if ([cache respondsToSelector:@selector(removeCacheObjectForURL:)])
        [cache removeCacheObjectForURL:url];
}

static NSString *AppendModeKey(void) {
    static NSString *key;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *__unsafe_unretained const *p = (NSString *__unsafe_unretained const *)
            dlsym(RTLD_DEFAULT, "kPDFDocumentWriteOption_UseAppendMode");
        key = p ? *p : nil;
    });
    return key;
}

static NSString *CanonicalPath(NSURL *url) {
    return url.URLByResolvingSymlinksInPath.path;
}

#pragma mark - Progress HUD

// Created off the main thread; every UI call is queued onto the main queue.
@interface BPFHUD : NSObject
- (instancetype)initWithTitle:(NSString *)title detail:(NSString *)detail;
- (void)show;
- (void)setPercent:(int)percent;
- (void)hide;
@end

@implementation BPFHUD {
    NSString *_title;
    NSString *_detail;
    UIWindow *_window;
    UIProgressView *_bar;
    UILabel *_percent;
    int _lastPercent;
}

- (instancetype)initWithTitle:(NSString *)title detail:(NSString *)detail {
    if ((self = [super init])) {
        _title = [title copy];
        _detail = [detail copy];
    }
    return self;
}

- (void)show {
    dispatch_async(dispatch_get_main_queue(), ^{ [self buildWindow]; });
}

- (void)buildWindow {
    UIWindowScene *scene = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (s.activationState == UISceneActivationStateForegroundActive &&
            [s isKindOfClass:UIWindowScene.class]) {
            scene = (UIWindowScene *)s;
            break;
        }
    }
    if (!scene) return;

    // Swallows touches until hidden, so the book cannot be reopened while its
    // file is being replaced.
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
    window.windowLevel = UIWindowLevelAlert + 1;
    window.backgroundColor = [UIColor colorWithWhite:0 alpha:0.3];
    UIViewController *root = [UIViewController new];
    window.rootViewController = root;

    UIView *box = [UIView new];
    box.backgroundColor = UIColor.secondarySystemBackgroundColor;
    box.layer.cornerRadius = 14;
    box.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *title = [UILabel new];
    title.text = _title;
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    title.textColor = UIColor.labelColor;

    UILabel *detail = [UILabel new];
    detail.text = _detail;
    detail.hidden = _detail.length == 0;
    detail.numberOfLines = 0;
    detail.textAlignment = NSTextAlignmentCenter;
    detail.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    detail.textColor = UIColor.secondaryLabelColor;
    [detail.widthAnchor constraintLessThanOrEqualToConstant:300].active = YES;

    UIProgressView *bar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    [bar.widthAnchor constraintEqualToConstant:240].active = YES;

    UILabel *percent = [UILabel new];
    percent.text = @"0%";
    percent.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightRegular];
    percent.textColor = UIColor.secondaryLabelColor;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, detail, bar, percent]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 12;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    [box addSubview:stack];
    [root.view addSubview:box];
    [NSLayoutConstraint activateConstraints:@[
        [box.centerXAnchor constraintEqualToAnchor:root.view.centerXAnchor],
        [box.centerYAnchor constraintEqualToAnchor:root.view.centerYAnchor],
        [stack.topAnchor constraintEqualToAnchor:box.topAnchor constant:24],
        [stack.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-20],
        [stack.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:28],
        [stack.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-28],
    ]];
    window.hidden = NO;
    _window = window;
    _bar = bar;
    _percent = percent;
}

- (void)setPercent:(int)percent {
    if (percent == _lastPercent) return;  // called on the compaction queue only
    _lastPercent = percent;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_bar setProgress:percent / 100.0f animated:YES];
        self->_percent.text = [NSString stringWithFormat:@"%d%%", percent];
    });
}

- (void)hide {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_window.hidden = YES;
        self->_window = nil;
    });
}

@end

static void ReportProgress(int percent, void *ctx) {
    [(__bridge BPFHUD *)ctx setPercent:percent];
}

#pragma mark - Compaction

// "<size>:<mtime>" of the file as we last left it; a match means nothing new to do.
static NSString *FileStamp(NSString *path) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0) return nil;
    return [NSString stringWithFormat:@"%lld:%ld.%09ld", (long long)st.st_size,
                                      (long)st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec];
}

static BOOL MarkerMatches(NSString *path) {
    NSString *stamp = FileStamp(path);
    char buf[128];
    ssize_t n = getxattr(path.fileSystemRepresentation, kMarkerXattr, buf, sizeof buf - 1, 0, 0);
    if (!stamp || n <= 0) return NO;
    buf[n] = 0;
    return [stamp isEqualToString:@(buf)];
}

// File size recorded by the last compaction, 0 if never compacted.
static unsigned long long MarkerSize(NSString *path) {
    char buf[128];
    ssize_t n = getxattr(path.fileSystemRepresentation, kMarkerXattr, buf, sizeof buf - 1, 0, 0);
    if (n <= 0) return 0;
    buf[n] = 0;
    return strtoull(buf, NULL, 10);
}

static void SetMarker(NSString *path) {
    const char *stamp = FileStamp(path).UTF8String;
    if (stamp) setxattr(path.fileSystemRepresentation, kMarkerXattr, stamp, strlen(stamp), 0, 0);
}

// Incremental updates leave a /Prev entry in the final trailer.
static BOOL HasAppendedRevisions(NSString *path) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return NO;
    unsigned long long size = [fh seekToEndOfFile];
    [fh seekToFileOffset:size > 4096 ? size - 4096 : 0];
    NSData *tail = [fh readDataToEndOfFile];
    [fh closeFile];
    return [tail rangeOfData:[@"/Prev" dataUsingEncoding:NSASCIIStringEncoding]
                     options:0 range:NSMakeRange(0, tail.length)].location != NSNotFound;
}

// Worst case only: the file passed 150 MB and grew well beyond what the last
// compaction left (a book that is simply large on its own never triggers it).
static BOOL NeedsFallback(NSString *path) {
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || (unsigned long long)st.st_size < kFallbackSize)
        return NO;
    if (MarkerMatches(path)) return NO;
    unsigned long long base = MarkerSize(path);
    if (base == 0) return HasAppendedRevisions(path);
    return (unsigned long long)st.st_size >= base + base / 2;
}

// Runs on sCompactQueue. Replaces the file only with a verified, smaller copy;
// on any failure the original stays as Books wrote it.
static void CompactNow(NSURL *url, BOOL fallback) {
    NSString *path = CanonicalPath(url);
    @synchronized (sQueued) { [sQueued removeObject:path]; }
    if (MarkerMatches(path)) return;

    BPFHUD *hud = fallback
        ? [[BPFHUD alloc] initWithTitle:@"Запасной механизм сжатия"
                                 detail:@"Это запасной механизм, если сжатие не удалось и файл расширился. "
                                        @"Ваша книга сжимается, ожидайте"]
        : [[BPFHUD alloc] initWithTitle:@"Оптимизация PDF…" detail:nil];
    [hud show];
    UIApplication *app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    task = [app beginBackgroundTaskWithName:@"BooksPDFFix compact" expirationHandler:^{
        os_log_error(sLog, "background time expired during compaction");
        [app endBackgroundTask:task];
        task = UIBackgroundTaskInvalid;
    }];

    NSError *coordError = nil;
    NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    [coordinator coordinateWritingItemAtURL:url options:NSFileCoordinatorWritingForReplacing
                                      error:&coordError byAccessor:^(NSURL *target) {
        [sFileLock lock];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSError *error = nil;
        NSURL *tmpDir = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                          appropriateForURL:target create:YES error:&error];
        NSURL *tmp = [tmpDir URLByAppendingPathComponent:target.lastPathComponent];
        char err[256] = "";
        int pages = 0;
        unsigned long long before = [[fm attributesOfItemAtPath:target.path error:nil] fileSize];

        BOOL ok = tmpDir && bpf_compact_pdf(target.path.fileSystemRepresentation,
                                            tmp.path.fileSystemRepresentation, ReportProgress,
                                            (__bridge void *)hud, &pages, err, sizeof err);
        unsigned long long after = ok ? [[fm attributesOfItemAtPath:tmp.path error:nil] fileSize] : 0;
        if (ok && after < before) {
            // Books must be able to open what we leave behind.
            PDFDocument *check = [[PDFDocument alloc] initWithURL:tmp];
            ok = check && (int)check.pageCount == pages;
            if (!ok) snprintf(err, sizeof err, "PDFKit could not reopen the result");
            if (ok) ok = [fm replaceItemAtURL:target withItemAtURL:tmp backupItemName:nil
                                      options:0 resultingItemURL:nil error:&error];
            if (ok) {
                sCompactedAt[path] = [NSDate date];
                // Next open must load the new file, not reuse the cached document
                // (whose saves would then all need slow whole-file writes).
                EvictFromBooksCache(url);
            }
        }
        if (ok) {
            SetMarker(target.path);
            os_log(sLog, "compacted %{public}@: %llu -> %llu bytes", target.lastPathComponent,
                   before, after < before ? after : before);
        } else {
            os_log_error(sLog, "compaction of %{public}@ failed: %{public}s %{public}@",
                         target.lastPathComponent, err, error);
        }
        if (tmpDir) [fm removeItemAtURL:tmpDir error:nil];
        [sFileLock unlock];
    }];
    if (coordError) os_log_error(sLog, "file coordination failed: %{public}@", coordError);

    [hud hide];
    if (task != UIBackgroundTaskInvalid) [app endBackgroundTask:task];
}

// Coalesces requests: a path already waiting in the queue is not queued twice.
static void CompactLater(NSURL *url, BOOL fallback) {
    NSString *path = CanonicalPath(url);
    @synchronized (sQueued) {
        if ([sQueued containsObject:path]) return;
        [sQueued addObject:path];
    }
    dispatch_async(sCompactQueue, ^{ CompactNow(url, fallback); });
}

#pragma mark - Full write for stale documents

// A document loaded before we replaced its file cannot append to the new one;
// write it out whole instead, verified and swapped in atomically.
static BOOL FullWrite(PDFDocument *doc, NSURL *url, NSDictionary *options,
                      BOOL (^write)(NSURL *, NSDictionary *)) {
    NSMutableDictionary *fullOptions = [options mutableCopy];
    [fullOptions removeObjectForKey:AppendModeKey()];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error = nil;
    NSURL *tmpDir = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                      appropriateForURL:url create:YES error:&error];
    if (!tmpDir) return NO;
    NSURL *tmp = [tmpDir URLByAppendingPathComponent:url.lastPathComponent];
    BOOL ok = write(tmp, fullOptions);
    if (ok) {
        PDFDocument *check = [[PDFDocument alloc] initWithURL:tmp];
        ok = check && check.pageCount == doc.pageCount;
    }
    if (ok) ok = [fm replaceItemAtURL:url withItemAtURL:tmp backupItemName:nil
                              options:0 resultingItemURL:nil error:&error];
    [fm removeItemAtURL:tmpDir error:nil];
    if (ok) os_log(sLog, "whole-file save of stale document %{public}@", url.lastPathComponent);
    else os_log_error(sLog, "full write of stale document failed: %{public}@", error);
    return ok;
}

#pragma mark - Hooks

%hook PDFDocument

- (instancetype)initWithURL:(NSURL *)url {
    PDFDocument *doc = %orig;
    if (doc) objc_setAssociatedObject(doc, &kLoadedAtKey, [NSDate date], OBJC_ASSOCIATION_RETAIN);
    return doc;
}

- (BOOL)writeToURL:(NSURL *)url withOptions:(NSDictionary *)options {
    NSString *key = AppendModeKey();
    if (!key || !url.isFileURL || ![options[key] boolValue])
        return %orig;

    NSString *path = CanonicalPath(url);
    [sFileLock lock];
    // Stale: loaded before we last replaced this file (Books caches documents and
    // can reopen a book with one), or of unknown origin once we have replaced it.
    // Stays stale for good: after a whole write PDFKit still appends relative to
    // the file it originally loaded.
    BOOL stale = [objc_getAssociatedObject(self, &kStaleKey) boolValue];
    if (!stale) {
        NSDate *loadedAt = objc_getAssociatedObject(self, &kLoadedAtKey);
        NSDate *compactedAt = sCompactedAt[path];
        stale = compactedAt && (!loadedAt || [loadedAt compare:compactedAt] == NSOrderedAscending);
        if (stale) objc_setAssociatedObject(self, &kStaleKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    BOOL ok = stale
        ? FullWrite(self, url, options, ^BOOL(NSURL *u, NSDictionary *o) { return %orig(u, o); })
        : %orig;
    [sFileLock unlock];
    if (ok && NeedsFallback(path)) CompactLater(url, YES);
    return ok;
}

%end

%hook BKPDFModernBookViewController

// Books writes the closing save synchronously inside this call; compact after it.
- (void)saveStateClosing:(BOOL)closing suspending:(BOOL)suspending {
    %orig;
    if (!closing || ![self respondsToSelector:@selector(pdfDocument)]) return;
    NSURL *url = [self pdfDocument].documentURL;
    if (url.isFileURL) CompactLater(url, NO);
}

%end

%ctor {
    sLog = os_log_create("com.local.bookspdffix", "compact");
    sCompactQueue = dispatch_queue_create("com.local.bookspdffix.compact", DISPATCH_QUEUE_SERIAL);
    sFileLock = [NSLock new];
    sCompactedAt = [NSMutableDictionary new];
    sQueued = [NSMutableSet new];

    // Library PDFs that grew while the tweak was absent (or Books was killed
    // with a book open). Delayed so the library UI is up to show progress.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), sCompactQueue, ^{
        NSDirectoryEnumerator<NSURL *> *it =
            [NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:kLibraryDir]
                               includingPropertiesForKeys:nil options:0 errorHandler:nil];
        for (NSURL *url in it) {
            if ([url.pathExtension caseInsensitiveCompare:@"pdf"] != NSOrderedSame) continue;
            NSString *path = url.path;
            if (NeedsFallback(path)) CompactNow(url, YES);
            else if (!MarkerMatches(path) && HasAppendedRevisions(path)) CompactNow(url, NO);
        }
    });
}
