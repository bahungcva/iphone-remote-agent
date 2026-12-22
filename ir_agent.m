
// ============================================================================
// IRAgent extension for WebDriverAgent
// Copyright (c) 2026, bahungcva and contributors. BSD 3-Clause License (see LICENSE).
// WebDriverAgent: Copyright (c) 2015-present, Facebook, Inc. BSD License
// (see THIRD_PARTY_NOTICES.md). Not affiliated with Apple, Meta or Appium.
// Provided AS IS, without warranty. Use only on devices you own or are authorized to control.
// IRAgent - phần mở rộng cho WebDriverAgent dùng với iPhone Remote.
// Được nối vào cuối WebDriverAgentLib/Commands/FBCustomCommands.m khi build
// (xem .github/workflows/build-iragent.yml). Lớp tuân theo FBCommandHandler nên
// WDA tự đăng ký các route bên dưới.
//
// Khác biệt so với /actions của WDA gốc (xem README.md):
//   * không cần session, không dò "app đang chạy" ở mỗi request
//   * không phân tích chuỗi W3C actions, không tạo XCUICoordinate (vốn phải chụp snapshot app)
//   * không chờ app "yên" (quiescence) trước/sau sự kiện
//   * tọa độ là điểm màn hình, hướng dọc; hướng khác → trả lỗi IR_FALLBACK để tool dùng /actions
// ============================================================================
#if !TARGET_OS_TV && !TARGET_OS_WATCH

#import "XCPointerEventPath.h"
#import "XCSynthesizedEventRecord.h"
#import "FBXCTestDaemonsProxy.h"
#import "FBScreenshot.h"
#import "FBImageProcessor.h"
#import "RouteResponse.h"
#import "FBCommandStatus.h"
#import "../Routing/IRAuth.h"
@import UniformTypeIdentifiers;
@import Photos;

static NSString *const IR_AGENT_VERSION = @"1.2";

@interface IRBinaryPayload : NSObject <FBResponsePayload>
@property (nonatomic, copy) NSData *data;
@property (nonatomic, copy) NSString *contentType;
@end

@implementation IRBinaryPayload
- (void)dispatchWithResponse:(RouteResponse *)response
{
  [response setHeader:@"Content-Type" value:self.contentType];
  [response setHeader:@"Cache-Control" value:@"no-store"];
  [response setStatusCode:200];
  [response respondWithData:self.data];
}
@end

@interface IRAgentCommands : NSObject <FBCommandHandler>
@end

@implementation IRAgentCommands

static UIInterfaceOrientation irCachedOrientation = UIInterfaceOrientationPortrait;
static NSTimeInterval irOrientationTime = 0;

+ (NSArray *)routes
{
  return @[
    [[FBRoute GET:@"/ir/ping"].withoutSession respondWithTarget:self action:@selector(handlePing:)],
    [[FBRoute POST:@"/ir/tap"].withoutSession respondWithTarget:self action:@selector(handleTap:)],
    [[FBRoute POST:@"/ir/swipe"].withoutSession respondWithTarget:self action:@selector(handleSwipe:)],
    [[FBRoute POST:@"/ir/path"].withoutSession respondWithTarget:self action:@selector(handlePath:)],
    // standalone: không phải xếp hàng sau các lệnh chậm (tìm element, đọc cây UI...)
    [[FBRoute POST:@"/ir/frame"].withoutSession.standalone respondWithTarget:self action:@selector(handleFrame:)],
    // ảnh/video: PC chép file qua cáp (AFC/house_arrest) vào Documents/ir_inbox, rồi gọi import
    [[FBRoute GET:@"/ir/media/status"].withoutSession respondWithTarget:self action:@selector(handleMediaStatus:)],
    [[FBRoute POST:@"/ir/media/auth"].withoutSession respondWithTarget:self action:@selector(handleMediaAuth:)],
    [[FBRoute POST:@"/ir/media/import"].withoutSession respondWithTarget:self action:@selector(handleMediaImport:)],
    [[FBRoute POST:@"/ir/media/clear"].withoutSession respondWithTarget:self action:@selector(handleMediaClear:)],
  ];
}

// Hướng màn hình: hỏi app đang chạy tối đa 1 lần / 3 giây (việc hỏi tốn vài chục ms)
+ (UIInterfaceOrientation)orientation:(BOOL)force
{
  NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
  if (force || now - irOrientationTime > 3.0) {
    @try {
      irCachedOrientation = XCUIApplication.fb_activeApplication.interfaceOrientation;
    } @catch (NSException *e) {
      irCachedOrientation = UIInterfaceOrientationPortrait;
    }
    irOrientationTime = now;
  }
  return irCachedOrientation;
}

+ (id<FBResponsePayload>)fallback:(NSString *)why
{
  return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:[NSString stringWithFormat:@"IR_FALLBACK: %@", why]
                                                                    traceback:nil]);
}

+ (BOOL)portraitOrFallback
{
  UIInterfaceOrientation o = [self orientation:NO];
  return o == UIInterfaceOrientationPortrait || o == UIInterfaceOrientationUnknown;
}

+ (id<FBResponsePayload>)send:(XCSynthesizedEventRecord *)record
{
  NSError *error;
  if (![FBXCTestDaemonsProxy synthesizeEventWithRecord:record error:&error]) {
    return FBResponseWithUnknownError(error);
  }
  return FBResponseWithOK();
}

+ (XCSynthesizedEventRecord *)recordNamed:(NSString *)name
{
  return [[XCSynthesizedEventRecord alloc] initWithName:name interfaceOrientation:UIInterfaceOrientationPortrait];
}

+ (id<FBResponsePayload>)handlePing:(FBRouteRequest *)request
{
  UIInterfaceOrientation o = [self orientation:YES];
  return FBResponseWithObject(@{@"irAgent": IR_AGENT_VERSION, @"orientation": @(o), @"media": @YES, @"auth": @(nil != IRAuthToken())});
}

// {x, y, count=1, duration=0.05 (giây giữ), interval=0.08 (giữa các lần chạm)}
+ (id<FBResponsePayload>)handleTap:(FBRouteRequest *)request
{
  if (![self portraitOrFallback]) {
    return [self fallback:@"not portrait"];
  }
  NSDictionary *a = request.arguments;
  if (nil == a[@"x"] || nil == a[@"y"]) {
    return [self fallback:@"missing x/y"];
  }
  CGPoint p = CGPointMake([a[@"x"] doubleValue], [a[@"y"] doubleValue]);
  NSInteger count = MAX(1, MIN(5, [a[@"count"] integerValue] ?: 1));
  double hold = a[@"duration"] ? MAX(0.01, [a[@"duration"] doubleValue]) : 0.05;
  double interval = a[@"interval"] ? MAX(0.03, [a[@"interval"] doubleValue]) : 0.08;
  XCSynthesizedEventRecord *rec = [self recordNamed:@"IR tap"];
  double t = 0;
  for (NSInteger i = 0; i < count; i++) {
    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:p offset:t];
    [path liftUpAtOffset:t + hold];
    [rec addPointerEventPath:path];
    t += hold + interval;
  }
  return [self send:rec];
}

// {x1, y1, x2, y2, duration=0.3 (giây di chuyển), hold=0.03 (giữ trước khi kéo), end_hold=0}
+ (id<FBResponsePayload>)handleSwipe:(FBRouteRequest *)request
{
  if (![self portraitOrFallback]) {
    return [self fallback:@"not portrait"];
  }
  NSDictionary *a = request.arguments;
  CGPoint p1 = CGPointMake([a[@"x1"] doubleValue], [a[@"y1"] doubleValue]);
  CGPoint p2 = CGPointMake([a[@"x2"] doubleValue], [a[@"y2"] doubleValue]);
  double hold = a[@"hold"] ? MAX(0.0, [a[@"hold"] doubleValue]) : 0.03;
  double dur = a[@"duration"] ? MAX(0.02, [a[@"duration"] doubleValue]) : 0.3;
  double endHold = a[@"end_hold"] ? MAX(0.0, [a[@"end_hold"] doubleValue]) : 0.0;
  XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:p1 offset:0];
  if (hold > 0) {
    [path moveToPoint:p1 atOffset:hold];
  }
  [path moveToPoint:p2 atOffset:hold + dur];
  [path liftUpAtOffset:hold + dur + endHold];
  XCSynthesizedEventRecord *rec = [self recordNamed:@"IR swipe"];
  [rec addPointerEventPath:path];
  return [self send:rec];
}

// Nhiều ngón, mỗi ngón 1 đường: {"fingers": [[{"x":..,"y":..,"t":giây}, ...], ...]}
// điểm đầu = chạm xuống, điểm cuối = nhấc lên (dùng cho pinch, vẽ, cử chỉ tùy ý)
+ (id<FBResponsePayload>)handlePath:(FBRouteRequest *)request
{
  if (![self portraitOrFallback]) {
    return [self fallback:@"not portrait"];
  }
  NSArray *fingers = request.arguments[@"fingers"];
  if (![fingers isKindOfClass:NSArray.class] || fingers.count == 0 || fingers.count > 5) {
    return [self fallback:@"fingers must be 1..5 paths"];
  }
  XCSynthesizedEventRecord *rec = [self recordNamed:@"IR path"];
  for (NSArray *pts in fingers) {
    if (![pts isKindOfClass:NSArray.class] || pts.count < 1) {
      return [self fallback:@"empty path"];
    }
    NSDictionary *first = pts.firstObject;
    CGPoint p0 = CGPointMake([first[@"x"] doubleValue], [first[@"y"] doubleValue]);
    XCPointerEventPath *path = [[XCPointerEventPath alloc] initForTouchAtPoint:p0 offset:[first[@"t"] doubleValue]];
    double lastT = [first[@"t"] doubleValue];
    for (NSUInteger i = 1; i < pts.count; i++) {
      NSDictionary *pt = pts[i];
      lastT = MAX(lastT, [pt[@"t"] doubleValue]);
      [path moveToPoint:CGPointMake([pt[@"x"] doubleValue], [pt[@"y"] doubleValue]) atOffset:lastT];
    }
    [path liftUpAtOffset:lastT + 0.01];
    [rec addPointerEventPath:path];
  }
  return [self send:rec];
}

// Ảnh JPEG thu nhỏ của màn hình (cho chế độ lưới): {"scale": 0.3, "quality": 0.4} → image/jpeg
+ (id<FBResponsePayload>)handleFrame:(FBRouteRequest *)request
{
  double scale = request.arguments[@"scale"] ? [request.arguments[@"scale"] doubleValue] : 0.3;
  double quality = request.arguments[@"quality"] ? [request.arguments[@"quality"] doubleValue] : 0.4;
  scale = MAX(0.05, MIN(1.0, scale));
  quality = MAX(0.05, MIN(1.0, quality));
  NSError *error;
  NSData *jpeg = [FBScreenshot takeInOriginalResolutionWithScreenID:[FBScreen displayID]
                                                 compressionQuality:quality
                                                                uti:UTTypeJPEG
                                                            timeout:2.0
                                                              error:&error];
  if (nil == jpeg) {
    return FBResponseWithUnknownError(error);
  }
  if (scale < 0.999) {
    NSData *scaled = [[[FBImageProcessor alloc] init] scaledImageWithData:jpeg
                                                                      uti:UTTypeJPEG
                                                            scalingFactor:scale
                                                       compressionQuality:quality
                                                                    error:&error];
    if (nil != scaled) {
      jpeg = scaled;
    }
  }
  IRBinaryPayload *payload = [[IRBinaryPayload alloc] init];
  payload.data = jpeg;
  payload.contentType = @"image/jpeg";
  return payload;
}

// ---------------------------------------------------------------------------
// Ảnh / video vào thư viện Ảnh (IRAgent 1.1)
//   GET  /ir/media/status  → quyền Ảnh, danh sách file trong inbox, các job gần nhất
//   POST /ir/media/auth    {level: "add"|"readwrite"} → hiện hộp hỏi quyền nếu chưa hỏi (không chờ)
//   POST /ir/media/import  {files: [tên], album?, date? (unix giây), keep?} → {job}
//   POST /ir/media/clear   → xóa mọi file còn trong inbox
// File nằm ở <container>/Documents/ir_inbox (PC chép qua house_arrest VendContainer).
// Import chạy ở hàng đợi nền nên không chặn các lệnh chạm/vuốt.
// ---------------------------------------------------------------------------

static dispatch_queue_t irMediaQueue;
static NSMutableDictionary<NSString *, NSDictionary *> *irJobs;
static NSInteger irJobSeq = 0;

static NSString *irAuthName(PHAuthorizationStatus s)
{
  switch (s) {
    case PHAuthorizationStatusAuthorized: return @"authorized";
    case PHAuthorizationStatusLimited: return @"limited";
    case PHAuthorizationStatusDenied: return @"denied";
    case PHAuthorizationStatusRestricted: return @"restricted";
    default: return @"notDetermined";
  }
}

+ (void)mediaInit
{
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    irMediaQueue = dispatch_queue_create("ir.media", DISPATCH_QUEUE_SERIAL);
    irJobs = [NSMutableDictionary dictionary];
  });
}

+ (NSString *)inboxPath
{
  NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
  NSString *p = [docs stringByAppendingPathComponent:@"ir_inbox"];
  [[NSFileManager defaultManager] createDirectoryAtPath:p withIntermediateDirectories:YES attributes:nil error:nil];
  return p;
}

+ (id<FBResponsePayload>)mediaError:(NSString *)why
{
  return FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:[NSString stringWithFormat:@"IR_MEDIA: %@", why]
                                                                    traceback:nil]);
}

+ (void)setJob:(NSString *)jid state:(NSString *)state done:(NSUInteger)done total:(NSUInteger)total ok:(NSArray *)ok errors:(NSArray *)errs
{
  @synchronized (irJobs) {
    irJobs[jid] = @{@"state": state, @"done": @(done), @"total": @(total), @"ok": [ok copy], @"errors": [errs copy]};
    while (irJobs.count > 20) {
      NSString *oldest = [[irJobs.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [@(a.integerValue) compare:@(b.integerValue)];
      }] firstObject];
      [irJobs removeObjectForKey:oldest];
    }
  }
}

+ (id<FBResponsePayload>)handleMediaStatus:(FBRouteRequest *)request
{
  [self mediaInit];
  NSString *inbox = [self inboxPath];
  NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:inbox error:nil] ?: @[];
  NSDictionary *jobs;
  @synchronized (irJobs) {
    jobs = [irJobs copy];
  }
  return FBResponseWithObject(@{
    @"add": irAuthName([PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly]),
    @"readwrite": irAuthName([PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite]),
    @"inbox": @"Documents/ir_inbox",
    @"files": files,
    @"jobs": jobs,
  });
}

+ (id<FBResponsePayload>)handleMediaAuth:(FBRouteRequest *)request
{
  BOOL rw = [request.arguments[@"level"] isEqual:@"readwrite"];
  PHAccessLevel level = rw ? PHAccessLevelReadWrite : PHAccessLevelAddOnly;
  PHAuthorizationStatus s = [PHPhotoLibrary authorizationStatusForAccessLevel:level];
  if (s == PHAuthorizationStatusNotDetermined) {
    // không chờ: hộp hỏi quyền của hệ thống hiện lên, tool (hoặc người dùng) bấm Cho phép
    [PHPhotoLibrary requestAuthorizationForAccessLevel:level handler:^(PHAuthorizationStatus status) {}];
    return FBResponseWithObject(@{@"status": @"notDetermined", @"prompted": @YES});
  }
  return FBResponseWithObject(@{@"status": irAuthName(s), @"prompted": @NO});
}

+ (id<FBResponsePayload>)handleMediaClear:(FBRouteRequest *)request
{
  NSString *inbox = [self inboxPath];
  NSFileManager *fm = [NSFileManager defaultManager];
  NSUInteger n = 0;
  for (NSString *f in [fm contentsOfDirectoryAtPath:inbox error:nil] ?: @[]) {
    if ([fm removeItemAtPath:[inbox stringByAppendingPathComponent:f] error:nil]) {
      n++;
    }
  }
  return FBResponseWithObject(@{@"removed": @(n)});
}

+ (PHAssetCollection *)albumNamed:(NSString *)title error:(NSError **)error
{
  if ([PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite] != PHAuthorizationStatusAuthorized) {
    if (error) {
      *error = [NSError errorWithDomain:@"IRAgent" code:1
                               userInfo:@{NSLocalizedDescriptionKey: @"album needs full Photos access (readwrite)"}];
    }
    return nil;
  }
  PHFetchOptions *fo = [[PHFetchOptions alloc] init];
  fo.predicate = [NSPredicate predicateWithFormat:@"title == %@", title];
  PHAssetCollection *c = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                                                                  subtype:PHAssetCollectionSubtypeAlbumRegular
                                                                  options:fo].firstObject;
  if (c) {
    return c;
  }
  __block NSString *cid = nil;
  BOOL ok = [[PHPhotoLibrary sharedPhotoLibrary] performChangesAndWait:^{
    cid = [PHAssetCollectionChangeRequest creationRequestForAssetCollectionWithTitle:title].placeholderForCreatedAssetCollection.localIdentifier;
  } error:error];
  if (!ok || nil == cid) {
    return nil;
  }
  return [PHAssetCollection fetchAssetCollectionsWithLocalIdentifiers:@[cid] options:nil].firstObject;
}

+ (void)runImport:(NSString *)jid paths:(NSArray<NSString *> *)paths album:(NSString *)album keep:(BOOL)keep date:(NSDate *)date
{
  NSMutableArray *ok = [NSMutableArray array];
  NSMutableArray *errs = [NSMutableArray array];
  PHAssetCollection *coll = nil;
  if (album) {
    NSError *e = nil;
    coll = [self albumNamed:album error:&e];
    if (nil == coll) {
      [errs addObject:@{@"file": @"", @"error": [NSString stringWithFormat:@"album: %@", e.localizedDescription ?: @"unavailable"]}];
    }
  }
  NSArray *videoExt = @[@"mp4", @"mov", @"m4v", @"3gp"];
  [self setJob:jid state:@"running" done:0 total:paths.count ok:ok errors:errs];
  NSUInteger done = 0;
  for (NSString *p in paths) {
    BOOL video = [videoExt containsObject:p.pathExtension.lowercaseString];
    NSURL *url = [NSURL fileURLWithPath:p];
    __block NSString *localId = nil;
    NSError *err = nil;
    BOOL success = [[PHPhotoLibrary sharedPhotoLibrary] performChangesAndWait:^{
      PHAssetCreationRequest *req = [PHAssetCreationRequest creationRequestForAsset];
      PHAssetResourceCreationOptions *opt = [[PHAssetResourceCreationOptions alloc] init];
      opt.shouldMoveFile = !keep;
      opt.originalFilename = p.lastPathComponent;
      [req addResourceWithType:(video ? PHAssetResourceTypeVideo : PHAssetResourceTypePhoto) fileURL:url options:opt];
      if (date) {
        req.creationDate = date;
      }
      PHObjectPlaceholder *ph = req.placeholderForCreatedAsset;
      localId = ph.localIdentifier;
      if (coll) {
        [[PHAssetCollectionChangeRequest changeRequestForAssetCollection:coll] addAssets:@[ph]];
      }
    } error:&err];
    if (success) {
      [ok addObject:@{@"file": p.lastPathComponent, @"id": localId ?: @"", @"video": @(video)}];
      if (!keep) {
        [[NSFileManager defaultManager] removeItemAtPath:p error:nil];
      }
    } else {
      [errs addObject:@{@"file": p.lastPathComponent, @"error": err.localizedDescription ?: @"failed"}];
    }
    done++;
    [self setJob:jid state:@"running" done:done total:paths.count ok:ok errors:errs];
  }
  [self setJob:jid state:@"done" done:done total:paths.count ok:ok errors:errs];
}

+ (id<FBResponsePayload>)handleMediaImport:(FBRouteRequest *)request
{
  [self mediaInit];
  NSArray *names = request.arguments[@"files"];
  if (![names isKindOfClass:NSArray.class] || names.count == 0 || names.count > 500) {
    return [self mediaError:@"files must be an array of 1..500 names"];
  }
  id albumArg = request.arguments[@"album"];
  NSString *album = ([albumArg isKindOfClass:NSString.class] && [albumArg length] > 0) ? albumArg : nil;
  BOOL keep = [request.arguments[@"keep"] boolValue];
  id ts = request.arguments[@"date"];
  NSDate *date = [ts isKindOfClass:NSNumber.class] ? [NSDate dateWithTimeIntervalSince1970:[ts doubleValue]] : nil;
  NSString *inbox = [self inboxPath];
  NSMutableArray *paths = [NSMutableArray array];
  for (id n in names) {
    if (![n isKindOfClass:NSString.class]) {
      return [self mediaError:@"file names must be strings"];
    }
    NSString *safe = [(NSString *)n lastPathComponent];
    if (safe.length == 0 || [safe hasPrefix:@"."]) {
      return [self mediaError:[NSString stringWithFormat:@"bad file name: %@", n]];
    }
    NSString *p = [inbox stringByAppendingPathComponent:safe];
    if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
      return [self mediaError:[NSString stringWithFormat:@"not in inbox: %@", safe]];
    }
    [paths addObject:p];
  }
  NSString *jid;
  @synchronized (irJobs) {
    jid = [NSString stringWithFormat:@"%ld", (long)++irJobSeq];
  }
  [self setJob:jid state:@"queued" done:0 total:paths.count ok:@[] errors:@[]];
  dispatch_async(irMediaQueue, ^{
    [self runImport:jid paths:paths album:album keep:keep date:date];
  });
  return FBResponseWithObject(@{@"job": jid, @"total": @(paths.count)});
}

@end


#endif
