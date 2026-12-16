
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
@import UniformTypeIdentifiers;

static NSString *const IR_AGENT_VERSION = @"1.0";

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
  return FBResponseWithObject(@{@"irAgent": IR_AGENT_VERSION, @"orientation": @(o)});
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

@end

#endif
