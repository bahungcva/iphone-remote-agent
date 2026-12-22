"""Thêm mật khẩu cho IRAgent: vá 3 file của WebDriverAgent lúc build (không chứa mật khẩu nào).

Mật khẩu do PC trao lúc khởi chạy qua biến môi trường IR_TOKEN (ít nhất 16 ký tự):
- Có IR_TOKEN: mọi yêu cầu HTTP và luồng hình MJPEG phải có header "X-IR-Token: <mật khẩu>", sai thì 401 / cắt kết nối.
- Không có IR_TOKEN: chỉ nhận kết nối từ chính iPhone (cáp USB đi qua usbmux là localhost), không nhận từ mạng Wi-Fi.

Chạy: python3 patch_auth.py <thư mục wda>. Đoạn mã gốc không khớp đúng 1 chỗ → dừng, không build ra bản hở.
"""
import sys
from pathlib import Path

ROOT = Path(sys.argv[1]) / "WebDriverAgentLib"

HEADER = '''
#import <Foundation/Foundation.h>
#import <Network/Network.h>

NS_ASSUME_NONNULL_BEGIN

/// Mật khẩu PC trao lúc khởi chạy (IR_TOKEN); nil nếu không có hoặc quá ngắn.
NSString * _Nullable IRAuthToken(void);
/// So mật khẩu, thời gian không phụ thuộc vị trí ký tự sai.
BOOL IRAuthMatches(NSString * _Nullable candidate);
/// Khối header HTTP thô có mang đúng mật khẩu không.
BOOL IRAuthHeaderBlockMatches(NSData *block);
/// Kết nối này có được nhận không: chưa đặt mật khẩu thì chỉ nhận từ localhost.
BOOL IRAuthAcceptsPeer(nw_connection_t connection);

NS_ASSUME_NONNULL_END
'''

IMPL = '''
#import "IRAuth.h"
#import <netinet/in.h>
#import <sys/socket.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"

NSString *IRAuthToken(void)
{
  static NSString *token;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSString *value = NSProcessInfo.processInfo.environment[@"IR_TOKEN"];
    token = value.length >= 16 ? value.copy : nil;
  });
  return token;
}

BOOL IRAuthMatches(NSString *candidate)
{
  NSString *token = IRAuthToken();
  if (nil == token) {
    return YES; // chưa đặt mật khẩu: IRAuthAcceptsPeer đã chặn mọi kết nối từ mạng
  }
  NSData *want = [token dataUsingEncoding:NSUTF8StringEncoding];
  NSData *got = [(candidate ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
  const uint8_t *w = (const uint8_t *)want.bytes;
  const uint8_t *g = (const uint8_t *)got.bytes;
  uint8_t diff = want.length == got.length ? 0 : 1;
  for (NSUInteger i = 0; i < want.length; i++) {
    diff |= (uint8_t)(w[i] ^ (i < got.length ? g[i] : 0));
  }
  return 0 == diff;
}

BOOL IRAuthHeaderBlockMatches(NSData *block)
{
  if (nil == IRAuthToken()) {
    return YES;
  }
  NSString *text = [[NSString alloc] initWithData:block encoding:NSUTF8StringEncoding];
  for (NSString *line in [text componentsSeparatedByString:@"\\r\\n"]) {
    NSRange colon = [line rangeOfString:@":"];
    if (NSNotFound == colon.location) {
      continue;
    }
    if ([[line substringToIndex:colon.location].lowercaseString isEqualToString:@"x-ir-token"]) {
      return IRAuthMatches([[line substringFromIndex:colon.location + 1]
                            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]);
    }
  }
  return NO;
}

BOOL IRAuthAcceptsPeer(nw_connection_t connection)
{
  if (nil != IRAuthToken()) {
    return YES;
  }
  nw_endpoint_t endpoint = nw_connection_copy_endpoint(connection);
  if (nil == endpoint || nw_endpoint_type_address != nw_endpoint_get_type(endpoint)) {
    return NO;
  }
  const struct sockaddr *address = nw_endpoint_get_address(endpoint);
  if (NULL == address) {
    return NO;
  }
  if (AF_INET == address->sa_family) {
    struct sockaddr_in v4;
    memcpy(&v4, address, sizeof(v4));
    return 127 == (ntohl(v4.sin_addr.s_addr) >> 24);
  }
  if (AF_INET6 == address->sa_family) {
    struct sockaddr_in6 v6;
    memcpy(&v6, address, sizeof(v6));
    if (IN6_IS_ADDR_LOOPBACK(&v6.sin6_addr)) {
      return YES;
    }
    return IN6_IS_ADDR_V4MAPPED(&v6.sin6_addr) && 127 == v6.sin6_addr.s6_addr[12];
  }
  return NO;
}

#pragma clang diagnostic pop
'''

PUSH = '#pragma clang diagnostic push\n#pragma clang diagnostic ignored "-Weverything"\n'
POP = "#pragma clang diagnostic pop\n"


def patch(name, pairs):
    p = ROOT / name
    s = p.read_text(encoding="utf-8")
    for old, new in pairs:
        n = s.count(old)
        if n != 1:
            sys.exit(f"{name}: cần khớp đúng 1 chỗ, thấy {n}: {old.strip()[:80]!r}")
        s = s.replace(old, new)
    p.write_text(s, encoding="utf-8")


# Phần cài đặt nằm chung trong FBTCPSocket.m để không phải thêm file vào project Xcode.
(ROOT / "Routing" / "IRAuth.h").write_text(HEADER.lstrip(), encoding="utf-8")

patch("Routing/FBTCPSocket.m", [
    ("\n@interface FBTCPSocket()\n", IMPL + "\n@interface FBTCPSocket()\n"),
    ("- (void)acceptConnection:(nw_connection_t)connection\n{\n",
     "- (void)acceptConnection:(nw_connection_t)connection\n{\n"
     "  if (!IRAuthAcceptsPeer(connection)) {\n"
     "    nw_connection_set_queue(connection, self.socketQueue);\n"
     "    nw_connection_start(connection);\n"
     "    nw_connection_cancel(connection);\n"
     "    return;\n"
     "  }\n"),
])

# Kiểm ngay sau khi đọc header: trước khi nhận phần thân và trước mọi route (kể cả /status, /health).
patch("Routing/FBHTTPServer.m", [
    ('#import "FBTCPSocket.h"\n', '#import "FBTCPSocket.h"\n#import "IRAuth.h"\n'),
    ("  NSUInteger contentLength = 0;\n  if (![self resolveBodyLength:&contentLength fromHeaderFields:requestHeaders forClient:client]) {\n",
     PUSH + "  if (!IRAuthMatches(requestHeaders[@\"x-ir-token\"])) {\n"
     "    RouteResponse *denied = [RouteResponse new];\n"
     "    [FBResponseWithStatus([FBCommandStatus invalidArgumentErrorWithMessage:@\"IR_AUTH: missing or wrong X-IR-Token\"\n"
     "                                                                 traceback:nil]) dispatchWithResponse:denied];\n"
     "    denied.statusCode = (HTTPStatusCode)401;\n"
     "    [self failClient:client withResponse:denied];\n"
     "    return nil;\n"
     "  }\n" + POP +
     "  NSUInteger contentLength = 0;\n  if (![self resolveBodyLength:&contentLength fromHeaderFields:requestHeaders forClient:client]) {\n"),
])

patch("Utilities/FBMjpegServer.m", [
    ('#import "FBConfiguration.h"\n', '#import "FBConfiguration.h"\n#import "../Routing/IRAuth.h"\n'),
    ("@property (nonatomic, readonly) NSMapTable<id, NSNumber *> *pendingFrameCounts;\n",
     "@property (nonatomic, readonly) NSMapTable<id, NSNumber *> *pendingFrameCounts;\n"
     "// Header đang nhận dở của client chưa kiểm mật khẩu. Guarded by @synchronized (self.listeningClients).\n"
     "@property (nonatomic, readonly) NSMapTable<id, NSMutableData *> *irHeaders;\n"),
    ("    _imageProcessor = [[FBImageProcessor alloc] init];\n",
     "    _irHeaders = [NSMapTable mapTableWithKeyOptions:(NSPointerFunctionsOptions)(NSMapTableObjectPointerPersonality | NSMapTableStrongMemory)\n"
     "                                       valueOptions:(NSPointerFunctionsOptions)NSMapTableStrongMemory];\n"
     "    _imageProcessor = [[FBImageProcessor alloc] init];\n"),
    ("  [FBLogger log:@\"Starting screenshots broadcast for the client\"];\n",
     PUSH + "  if (nil != IRAuthToken()) {\n"
     "    BOOL isComplete = NO;\n"
     "    BOOL isAllowed = NO;\n"
     "    @synchronized (self.listeningClients) {\n"
     "      NSMutableData *header = [self.irHeaders objectForKey:client] ?: [NSMutableData data];\n"
     "      [header appendData:data];\n"
     "      NSData *end = (NSData * _Nonnull)[@\"\\r\\n\\r\\n\" dataUsingEncoding:NSUTF8StringEncoding];\n"
     "      NSRange range = [header rangeOfData:end options:(NSDataSearchOptions)0 range:NSMakeRange(0, header.length)];\n"
     "      isComplete = NSNotFound != range.location || header.length > 16384;\n"
     "      if (isComplete) {\n"
     "        isAllowed = NSNotFound != range.location && IRAuthHeaderBlockMatches([header subdataWithRange:NSMakeRange(0, range.location)]);\n"
     "        [self.irHeaders removeObjectForKey:client];\n"
     "      } else {\n"
     "        [self.irHeaders setObject:header forKey:client];\n"
     "      }\n"
     "    }\n"
     "    if (!isComplete) {\n"
     "      return;\n"
     "    }\n"
     "    if (!isAllowed) {\n"
     "      nw_connection_cancel(client);\n"
     "      return;\n"
     "    }\n"
     "  }\n" + POP +
     "\n  [FBLogger log:@\"Starting screenshots broadcast for the client\"];\n"),
    ("    [self.pendingFrameCounts removeObjectForKey:client];\n  }\n  // Nothing is owed",
     "    [self.pendingFrameCounts removeObjectForKey:client];\n    [self.irHeaders removeObjectForKey:client];\n  }\n  // Nothing is owed"),
])
print("IRAuth: đã vá FBTCPSocket, FBHTTPServer, FBMjpegServer")
