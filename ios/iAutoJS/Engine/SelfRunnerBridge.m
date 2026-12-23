//
//  SelfRunnerBridge.m
//  iAutoJS 跨版本 (iOS 15 - 27) Self-Runner 桥接：DDI 扫描、XCTest 加载、原生节点树与触控合成
//

#import "SelfRunnerBridge.h"

#import <CFNetwork/CFNetwork.h>
#import <CoreGraphics/CoreGraphics.h>
#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <dlfcn.h>
#import <errno.h>
#import <ifaddrs.h>
#import <malloc/malloc.h>
#import <net/if.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <signal.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

@implementation SelfRunnerBridge

static NSLock *sAXElementCacheLock = nil;
static NSRecursiveLock *sXCTestDriverLock = nil;
static NSRecursiveLock *sScreenshotLock = nil;
static NSMutableDictionary<NSString *, id> *sRecentAXElementMap = nil;
static NSMutableArray<NSString *> *sRecentAXElementOrder = nil;
static NSMutableDictionary<NSNumber *, NSString *> *sPidToBundleIDMap = nil;
static NSMutableDictionary<NSNumber *, NSString *> *sPidToAppNameMap = nil;
static NSMutableSet<NSString *> *sKnownInstalledBundleIDs = nil;
static NSString *sPendingLaunchedBundleID = @"";
static CFAbsoluteTime sPendingLaunchedTime = 0;
static uint64_t sNextNodeUIDCounter = 1000;
static const NSUInteger kMaxCachedAXElements = 2000;
static NSString *sLastForegroundSummary = @"";
static NSString *sLastScreenshotError = @"";
static BOOL sAXSubsystemLoaded = NO;
// 默认优先启用 DaemonSessionXPC 高速通道（兼容 iOS 15 ~ 27，彻底消除 iOS 15 首抓 25s 卡顿与 iOS 26 空壳节点）
static BOOL sPreferDaemonSessionXPC = YES;
static BOOL sAuthorizationLostFlag = NO;
static BOOL sWaitForQuiescence = NO;
static double sSnapshotTimeoutSec = 6.0;
static BOOL sHasExplicitAXTimeout = NO;
static double sAppliedAXTimeoutSec = -1.0;
static NSInteger sActiveMaxChildrenLimit = 80;
static NSDictionary<NSString *, id> *sCachedForegroundInfo = nil;
static CFAbsoluteTime sCachedForegroundInfoTime = 0;
static int sLastKnownForegroundPID = 0;
static BOOL sIsHostAppForegroundActive = YES;

static double sCachedScreenWidthPt = 375.0;
static double sCachedScreenHeightPt = 667.0;
static double sObservedForegroundWidthPt = 0.0;
static double sObservedForegroundHeightPt = 0.0;
static double sCachedScreenScale = 2.0;
static NSInteger sCachedOrientation = 1; // UIInterfaceOrientationPortrait = 1

+ (void)ensureAXCacheInitialized {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sAXElementCacheLock = [[NSLock alloc] init];
        sXCTestDriverLock = [[NSRecursiveLock alloc] init];
        sScreenshotLock = [[NSRecursiveLock alloc] init];
        sRecentAXElementMap = [NSMutableDictionary dictionaryWithCapacity:1024];
        sRecentAXElementOrder = [NSMutableArray arrayWithCapacity:1024];
        sPidToBundleIDMap = [NSMutableDictionary dictionaryWithCapacity:32];
        sPidToAppNameMap = [NSMutableDictionary dictionaryWithCapacity:32];
        sKnownInstalledBundleIDs = [NSMutableSet setWithCapacity:32];

        // 实时跟踪宿主 App 前后台状态，避免后台线程跨线程读 UIApplication.applicationState 阻塞主线程
        dispatch_block_t syncAppState = ^{
            sIsHostAppForegroundActive = ([UIApplication sharedApplication].applicationState == UIApplicationStateActive);
        };
        if ([NSThread isMainThread]) {
            syncAppState();
        } else {
            dispatch_async(dispatch_get_main_queue(), syncAppState);
        }
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification * _Nonnull note) {
            sIsHostAppForegroundActive = YES;
        }];
        [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification * _Nonnull note) {
            sIsHostAppForegroundActive = NO;
        }];
        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification * _Nonnull note) {
            sIsHostAppForegroundActive = NO;
        }];
    });
}

/// 线程安全登记已知应用的 PID -> BundleID 与已安装状态缓存（消除 iOS 15 跨进程前台识别退化为 pid.xxx）
+ (void)recordKnownBundleID:(nullable NSString *)bundleID
                     forPID:(int)pid
                    appName:(nullable NSString *)appName {
    if (bundleID.length == 0 && appName.length == 0) { return; }
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    if (bundleID.length > 0 && [bundleID containsString:@"."]) {
        [sKnownInstalledBundleIDs addObject:[bundleID lowercaseString]];
        if (pid > 0) {
            // 清理之前旧进程留下的同包名陈旧 PID 映射
            NSMutableArray<NSNumber *> *staleKeys = [NSMutableArray array];
            [sPidToBundleIDMap enumerateKeysAndObjectsUsingBlock:^(NSNumber *k, NSString *v, BOOL *stop) {
                if ([k intValue] != pid && [v caseInsensitiveCompare:bundleID] == NSOrderedSame) {
                    [staleKeys addObject:k];
                }
            }];
            for (NSNumber *sk in staleKeys) {
                [sPidToBundleIDMap removeObjectForKey:sk];
                [sPidToAppNameMap removeObjectForKey:sk];
            }
            sPidToBundleIDMap[@(pid)] = bundleID;
        }
    }
    if (pid > 0 && appName.length > 0) {
        sPidToAppNameMap[@(pid)] = appName;
    }
    [sAXElementCacheLock unlock];
}

+ (int)latestKnownPIDForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) { return 0; }
    [self ensureAXCacheInitialized];
    __block int foundPid = 0;
    [sAXElementCacheLock lock];
    [sPidToBundleIDMap enumerateKeysAndObjectsUsingBlock:^(NSNumber *k, NSString *v, BOOL *stop) {
        if ([v caseInsensitiveCompare:bundleID] == NSOrderedSame) {
            foundPid = [k intValue];
            *stop = YES;
        }
    }];
    [sAXElementCacheLock unlock];
    if (foundPid > 0 && kill((pid_t)foundPid, 0) != 0 && errno == ESRCH) {
        [sAXElementCacheLock lock];
        [sPidToBundleIDMap removeObjectForKey:@(foundPid)];
        [sPidToAppNameMap removeObjectForKey:@(foundPid)];
        [sAXElementCacheLock unlock];
        return 0;
    }
    return foundPid;
}

+ (void)updateCachedScreenWidth:(double)widthPt
                         height:(double)heightPt
                          scale:(double)scale
                    orientation:(NSInteger)orientation {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    if (widthPt > 0) { sCachedScreenWidthPt = widthPt; }
    if (heightPt > 0) { sCachedScreenHeightPt = heightPt; }
    if (scale > 0) { sCachedScreenScale = scale; }
    if (orientation >= 1 && orientation <= 4) { sCachedOrientation = orientation; }
    [sAXElementCacheLock unlock];
}

+ (NSInteger)currentCachedOrientation {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    NSInteger ori = sCachedOrientation;
    [sAXElementCacheLock unlock];
    return (ori >= 1 && ori <= 4) ? ori : 1;
}

+ (CGSize)currentCachedScreenSizePt {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    CGSize sz = CGSizeMake((CGFloat)sCachedScreenWidthPt, (CGFloat)sCachedScreenHeightPt);
    [sAXElementCacheLock unlock];
    return sz;
}

+ (CGSize)currentActiveForegroundScreenSizePt {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    double w = (sObservedForegroundWidthPt >= 280.0) ? sObservedForegroundWidthPt : sCachedScreenWidthPt;
    double h = (sObservedForegroundHeightPt >= 280.0) ? sObservedForegroundHeightPt : sCachedScreenHeightPt;
    [sAXElementCacheLock unlock];
    return CGSizeMake((CGFloat)w, (CGFloat)h);
}

+ (NSString *)nextMonotonicNodeUID {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    sNextNodeUIDCounter += 1;
    uint64_t val = sNextNodeUIDCounter;
    [sAXElementCacheLock unlock];
    return [NSString stringWithFormat:@"n_%llu", (unsigned long long)val];
}

+ (void)mergeAXElementsIntoRingCache:(NSDictionary<NSString *, id> *)newEntries
                         orderedUIDs:(nullable NSArray<NSString *> *)orderedUIDs
                   foregroundProcess:(nullable NSString *)firstProc {
    if (newEntries.count == 0 && firstProc.length == 0) { return; }
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    NSArray<NSString *> *keysToInsert = (orderedUIDs.count > 0) ? orderedUIDs : newEntries.allKeys;
    for (NSString *uid in keysToInsert) {
        id elem = newEntries[uid];
        if (elem != nil) {
            if (sRecentAXElementMap[uid] == nil) {
                [sRecentAXElementOrder addObject:uid];
            }
            sRecentAXElementMap[uid] = elem;
        }
    }
    if (sRecentAXElementOrder.count > kMaxCachedAXElements) {
        NSUInteger overflow = sRecentAXElementOrder.count - kMaxCachedAXElements;
        for (NSUInteger i = 0; i < overflow; i++) {
            NSString *oldUid = sRecentAXElementOrder[i];
            [sRecentAXElementMap removeObjectForKey:oldUid];
        }
        [sRecentAXElementOrder removeObjectsInRange:NSMakeRange(0, overflow)];
    }
    if (firstProc.length > 0 && ![firstProc isEqualToString:@"SpringBoard"]) {
        sLastForegroundSummary = firstProc;
    }
    [sAXElementCacheLock unlock];
}

+ (void)trimCachedAXElementsToLimit:(NSUInteger)limit {
    [self ensureAXCacheInitialized];
    NSUInteger safeLimit = MAX((NSUInteger)128, limit);
    [sAXElementCacheLock lock];
    if (sRecentAXElementOrder.count > safeLimit) {
        NSUInteger overflow = sRecentAXElementOrder.count - safeLimit;
        for (NSUInteger i = 0; i < overflow; i++) {
            NSString *oldUid = sRecentAXElementOrder[i];
            [sRecentAXElementMap removeObjectForKey:oldUid];
        }
        [sRecentAXElementOrder removeObjectsInRange:NSMakeRange(0, overflow)];
    }
    [sAXElementCacheLock unlock];
}

+ (void)clearCachedAXElements {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    [sRecentAXElementMap removeAllObjects];
    [sRecentAXElementOrder removeAllObjects];
    [sAXElementCacheLock unlock];
}

+ (void)relieveMemoryPressure {
    malloc_zone_pressure_relief(NULL, 0);
}

+ (int)currentProcessID {
    return (int)getpid();
}

+ (NSString *)localWiFiIPAddress {
    NSString *address = @"127.0.0.1";
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) == 0) {
        struct ifaddrs *cursor = interfaces;
        while (cursor != NULL) {
            if (cursor->ifa_addr != NULL && cursor->ifa_addr->sa_family == AF_INET) {
                unsigned int flags = cursor->ifa_flags;
                BOOL isUp = (flags & IFF_UP) != 0;
                BOOL isLoopback = (flags & IFF_LOOPBACK) != 0;
                if (isUp && !isLoopback) {
                    NSString *name = [NSString stringWithUTF8String:cursor->ifa_name];
                    char buf[INET_ADDRSTRLEN] = {0};
                    struct sockaddr_in *sin = (struct sockaddr_in *)cursor->ifa_addr;
                    if (inet_ntop(AF_INET, &(sin->sin_addr), buf, sizeof(buf)) != NULL) {
                        NSString *ip = [NSString stringWithUTF8String:buf];
                        if ([name isEqualToString:@"en0"]) {
                            address = ip;
                            break;
                        }
                        if ([name hasPrefix:@"en"] && [address isEqualToString:@"127.0.0.1"]) {
                            address = ip;
                        }
                    }
                }
            }
            cursor = cursor->ifa_next;
        }
        freeifaddrs(interfaces);
    }
    return address;
}

+ (NSDictionary<NSString *, id> *)localNetworkInterfaceAddresses {
    NSMutableArray<NSString *> *allIPs = [NSMutableArray array];
    NSString *en0IPv6 = @"";
    unsigned int en0Scope = if_nametoindex("en0");

    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) == 0) {
        struct ifaddrs *cursor = interfaces;
        while (cursor != NULL) {
            if (cursor->ifa_addr != NULL && cursor->ifa_name != NULL && (cursor->ifa_flags & IFF_UP) != 0) {
                NSString *ifName = [NSString stringWithUTF8String:cursor->ifa_name];
                sa_family_t fam = cursor->ifa_addr->sa_family;
                if (fam == AF_INET) {
                    char buf[INET_ADDRSTRLEN] = {0};
                    struct sockaddr_in *sin4 = (struct sockaddr_in *)cursor->ifa_addr;
                    if (inet_ntop(AF_INET, &(sin4->sin_addr), buf, sizeof(buf)) != NULL) {
                        NSString *ip4 = [NSString stringWithUTF8String:buf];
                        if (ip4.length > 0 && ![allIPs containsObject:ip4]) {
                            [allIPs addObject:ip4];
                        }
                    }
                } else if (fam == AF_INET6) {
                    char buf6[INET6_ADDRSTRLEN] = {0};
                    struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)cursor->ifa_addr;
                    if (inet_ntop(AF_INET6, &(sin6->sin6_addr), buf6, sizeof(buf6)) != NULL) {
                        NSString *ip6 = [NSString stringWithUTF8String:buf6];
                        if (ip6.length > 0) {
                            if (![allIPs containsObject:ip6]) {
                                [allIPs addObject:ip6];
                            }
                            if ([ifName isEqualToString:@"en0"] && [ip6.lowercaseString hasPrefix:@"fe80:"] && en0IPv6.length == 0) {
                                en0IPv6 = ip6;
                                if (sin6->sin6_scope_id != 0) {
                                    en0Scope = sin6->sin6_scope_id;
                                }
                            }
                        }
                    }
                }
            }
            cursor = cursor->ifa_next;
        }
        freeifaddrs(interfaces);
    }

    return @{
        @"allIPs": allIPs,
        @"en0IPv6": en0IPv6,
        @"en0ScopeId": @(en0Scope)
    };
}

+ (NSDictionary<NSString *, id> *)detectVPNStatus {
    NSMutableArray<NSString *> *ipv4TunnelIfaces = [NSMutableArray array];
    NSMutableArray<NSString *> *ipv6GlobalTunnelIfaces = [NSMutableArray array];
    BOOL loopbackTunnelActive = NO;
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) == 0) {
        struct ifaddrs *cursor = interfaces;
        while (cursor != NULL) {
            if (cursor->ifa_addr != NULL && cursor->ifa_name != NULL) {
                unsigned int flags = cursor->ifa_flags;
                BOOL isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0;
                NSString *ifName = [NSString stringWithUTF8String:cursor->ifa_name];
                BOOL isTunPrefix = [ifName hasPrefix:@"utun"] ||
                                   [ifName hasPrefix:@"ppp"] ||
                                   [ifName hasPrefix:@"ipsec"] ||
                                   [ifName hasPrefix:@"tun"] ||
                                   [ifName hasPrefix:@"tap"];
                if (isUp && isTunPrefix && cursor->ifa_addr->sa_family == AF_INET) {
                    char ipBuf[INET_ADDRSTRLEN] = {0};
                    struct sockaddr_in *sin4 = (struct sockaddr_in *)cursor->ifa_addr;
                    NSString *ip4 = @"";
                    if (inet_ntop(AF_INET, &(sin4->sin_addr), ipBuf, sizeof(ipBuf)) != NULL) {
                        ip4 = [NSString stringWithUTF8String:ipBuf];
                    }
                    // 排除 10.7.0.x 本机自激活回环虚拟网卡，避免将 StosVPN / 内置回环误判为外部代理 VPN
                    if ([ip4 hasPrefix:@"10.7.0."]) {
                        loopbackTunnelActive = YES;
                    } else if (![ipv4TunnelIfaces containsObject:ifName]) {
                        [ipv4TunnelIfaces addObject:ifName];
                    }
                } else if (isUp && isTunPrefix && cursor->ifa_addr->sa_family == AF_INET6) {
                    char ip6Buf[INET6_ADDRSTRLEN] = {0};
                    struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)cursor->ifa_addr;
                    if (inet_ntop(AF_INET6, &(sin6->sin6_addr), ip6Buf, sizeof(ip6Buf)) != NULL) {
                        NSString *ip6 = [[NSString stringWithUTF8String:ip6Buf] lowercaseString];
                        if (ip6.length > 0 && ![ip6 hasPrefix:@"fe80:"] && ![ip6 isEqualToString:@"::1"]) {
                            if (![ipv6GlobalTunnelIfaces containsObject:ifName]) {
                                [ipv6GlobalTunnelIfaces addObject:ifName];
                            }
                        }
                    }
                }
            }
            cursor = cursor->ifa_next;
        }
        freeifaddrs(interfaces);
    }

    NSMutableArray<NSString *> *scopedTunnelIfaces = [NSMutableArray array];
    CFDictionaryRef cfProxy = CFNetworkCopySystemProxySettings();
    if (cfProxy != NULL) {
        NSDictionary *proxyDict = CFBridgingRelease(cfProxy);
        NSDictionary *scoped = [proxyDict[@"__SCOPED__"] isKindOfClass:[NSDictionary class]] ? proxyDict[@"__SCOPED__"] : nil;
        for (NSString *key in scoped.allKeys) {
            if ([key hasPrefix:@"utun"] ||
                [key hasPrefix:@"ppp"] ||
                [key hasPrefix:@"ipsec"] ||
                [key hasPrefix:@"tun"] ||
                [key hasPrefix:@"tap"]) {
                [scopedTunnelIfaces addObject:key];
            }
        }
    }

    BOOL isActive = (ipv4TunnelIfaces.count > 0);
    if (!isActive && scopedTunnelIfaces.count > 0 && !loopbackTunnelActive) {
        for (NSString *k in scopedTunnelIfaces) {
            if ([k hasPrefix:@"ppp"] || [k hasPrefix:@"ipsec"] || [k hasPrefix:@"tun"] || [k hasPrefix:@"tap"] || [ipv6GlobalTunnelIfaces containsObject:k]) {
                isActive = YES;
                break;
            }
        }
    }

    NSMutableArray<NSString *> *mergedInterfaces = [NSMutableArray arrayWithArray:ipv4TunnelIfaces];
    if (isActive) {
        for (NSString *sc in scopedTunnelIfaces) {
            if (![mergedInterfaces containsObject:sc]) {
                [mergedInterfaces addObject:sc];
            }
        }
    }

    return @{
        @"active": @(isActive),
        @"interfaces": mergedInterfaces,
        @"ipv4Tunnels": ipv4TunnelIfaces,
        @"scopedTunnels": scopedTunnelIfaces,
        @"loopbackActive": @(loopbackTunnelActive)
    };
}

+ (double)freeDiskSpaceMB {
    NSDictionary<NSFileAttributeKey, id> *attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:NSHomeDirectory() error:nil];
    NSNumber *freeBytes = attrs[NSFileSystemFreeSize];
    if (freeBytes == nil) { return 0.0; }
    double mb = [freeBytes doubleValue] / (1024.0 * 1024.0);
    return round(mb * 10.0) / 10.0;
}

+ (NSDictionary<NSString *, id> *)inspectEmbeddedProvisioning {
    static NSDictionary<NSString *, id> *sCachedProvisioning = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sCachedProvisioning = [self parseEmbeddedProvisioningOnce];
    });
    return sCachedProvisioning ?: @{ @"found": @NO };
}

+ (NSDictionary<NSString *, id> *)parseEmbeddedProvisioningOnce {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (path.length == 0) {
        return @{
            @"found": @NO,
            @"message": @"未找到 embedded.mobileprovision（模拟器或未签名包属正常）"
        };
    }

    NSData *rawData = [NSData dataWithContentsOfFile:path];
    if (rawData.length == 0) {
        return @{ @"found": @YES, @"parsed": @NO, @"message": @"描述文件存在但无法读取内容" };
    }

    NSData *startTag = [@"<plist" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *endTag = [@"</plist>" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange startRange = [rawData rangeOfData:startTag options:0 range:NSMakeRange(0, rawData.length)];
    NSRange endRange = [rawData rangeOfData:endTag options:NSDataSearchBackwards range:NSMakeRange(0, rawData.length)];

    if (startRange.location == NSNotFound || endRange.location == NSNotFound || endRange.location <= startRange.location) {
        return @{ @"found": @YES, @"parsed": @NO, @"message": @"未定位到 XML plist 区间" };
    }

    NSUInteger length = (endRange.location + endRange.length) - startRange.location;
    NSData *plistData = [rawData subdataWithRange:NSMakeRange(startRange.location, length)];

    NSError *error = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:plistData
                                                       options:NSPropertyListImmutable
                                                        format:NULL
                                                         error:&error];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        return @{ @"found": @YES, @"parsed": @NO, @"message": error.localizedDescription ?: @"plist 解析失败" };
    }

    NSDictionary *plist = (NSDictionary *)obj;
    NSDictionary *ent = [plist[@"Entitlements"] isKindOfClass:[NSDictionary class]] ? plist[@"Entitlements"] : @{};
    NSDate *expDate = [plist[@"ExpirationDate"] isKindOfClass:[NSDate class]] ? plist[@"ExpirationDate"] : nil;

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    // 强制锁定公历与 POSIX Locale，杜绝东南亚/泰国佛历改区机将 2027 年格式化为 2570 年或混入 12 小时制汉字
    fmt.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *expStr = expDate ? [fmt stringFromDate:expDate] : @"未知";

    return @{
        @"found": @YES,
        @"parsed": @YES,
        @"name": plist[@"Name"] ?: @"",
        @"teamName": plist[@"TeamName"] ?: @"",
        @"applicationIdentifier": ent[@"application-identifier"] ?: @"",
        @"expirationDate": expStr,
        @"getTaskAllow": @([ent[@"get-task-allow"] boolValue]),
        @"hasNetworkExtension": @(ent[@"com.apple.developer.networking.networkextension"] != nil),
        @"hasAppGroups": @(ent[@"com.apple.security.application-groups"] != nil),
        @"isEnterprise": @([plist[@"ProvisionsAllDevices"] boolValue]),
        @"entitlementKeys": ent.allKeys ?: @[]
    };
}

/// 按依赖拓扑顺序返回需要预加载的开发者动态库与框架路径（兼容 iOS 15 - 27）
+ (NSArray<NSString *> *)orderedCandidateLibraries {
    return @[
        // 1. iOS 17 - 27 底层支撑 dylib（注意：绝对不能加载 libXCTestBundleInject.dylib，其构造函数会主动 exit()）
        @"/System/Developer/usr/lib/lib_TestingInterop.dylib",
        @"/System/Developer/usr/lib/libXCTestSwiftSupport.dylib",
        @"/System/Developer/Library/PrivateFrameworks/DTXConnectionServices.framework/DTXConnectionServices",
        @"/System/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework/XCTAutomationSupport",
        @"/System/Developer/Library/PrivateFrameworks/XCTestSupport.framework/XCTestSupport",
        @"/System/Developer/Library/Frameworks/Testing.framework/Testing",
        @"/System/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
        @"/System/Developer/Library/Frameworks/XCTest.framework/XCTest",
        @"/System/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation",
        // 2. iOS 15 - 16 传统 DeveloperDiskImage 路径
        @"/Developer/usr/lib/libXCTestSwiftSupport.dylib",
        @"/Developer/Library/PrivateFrameworks/DTXConnectionServices.framework/DTXConnectionServices",
        @"/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework/XCTAutomationSupport",
        @"/Developer/Library/PrivateFrameworks/XCTestSupport.framework/XCTestSupport",
        @"/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
        @"/Developer/Library/Frameworks/XCTest.framework/XCTest",
        @"/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation"
    ];
}

+ (NSArray<NSDictionary<NSString *, id> *> *)scanDeveloperDiskPaths {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary<NSString *, id> *> *results = [NSMutableArray array];

    NSArray<NSString *> *roots = @[
        @"/System/Developer",
        @"/System/Developer/usr/lib",
        @"/System/Developer/Library/Frameworks",
        @"/System/Developer/Library/PrivateFrameworks",
        @"/Developer",
        @"/Developer/usr/lib",
        @"/Developer/Library"
    ];
    for (NSString *root in roots) {
        BOOL isDir = NO;
        BOOL exists = [fm fileExistsAtPath:root isDirectory:&isDir];
        BOOL readable = [fm isReadableFileAtPath:root];
        NSMutableDictionary *entry = [@{
            @"kind": @"dir",
            @"path": root,
            @"exists": @(exists),
            @"isDir": @(isDir),
            @"readable": @(readable)
        } mutableCopy];
        if (exists && isDir && readable && [root hasSuffix:@"usr/lib"]) {
            NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:root error:nil];
            if (children.count > 0) {
                entry[@"children"] = [children subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)30, children.count))];
            }
        }
        [results addObject:entry];
    }

    for (NSString *path in [self orderedCandidateLibraries]) {
        BOOL exists = [fm fileExistsAtPath:path];
        BOOL readable = [fm isReadableFileAtPath:path];
        [results addObject:@{
            @"kind": @"library",
            @"path": path,
            @"exists": @(exists),
            @"readable": @(readable)
        }];
    }
    return results;
}

+ (NSArray<NSString *> *)discoverLoadedXCTestClassNames {
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    NSMutableArray<NSString *> *matched = [NSMutableArray array];
    if (classes != NULL) {
        for (unsigned int i = 0; i < count; i++) {
            const char *name = class_getName(classes[i]);
            if (name == NULL) { continue; }
            if (strncmp(name, "XCAX", 4) == 0 ||
                strncmp(name, "XCTRunner", 9) == 0 ||
                strncmp(name, "XCSynthesized", 13) == 0 ||
                strncmp(name, "XCPointerEvent", 14) == 0 ||
                strncmp(name, "XCUIElementSnapshot", 19) == 0 ||
                strncmp(name, "XCAccessibility", 15) == 0) {
                [matched addObject:[NSString stringWithUTF8String:name]];
            }
        }
        free(classes);
    }
    [matched sortUsingSelector:@selector(compare:)];
    if (matched.count > 80) {
        return [matched subarrayWithRange:NSMakeRange(0, 80)];
    }
    return matched;
}

+ (NSDictionary<NSString *, id> *)probeSelfRunnerLoadWithSessionUUID:(nullable NSString *)sessionUUID {
    [self ensureAXCacheInitialized];
    [sXCTestDriverLock lock];
    @try {
    NSString *uuid = (sessionUUID.length > 0) ? [sessionUUID uppercaseString] : [[[NSUUID UUID] UUIDString] uppercaseString];

    // 写入与 testmanagerd 握手所需的关键环境变量（兼容 iOS 15 - 27）
    setenv("XCTestSessionIdentifier", uuid.UTF8String, 1);
    setenv("XCTestManagerVariant", "DDI", 1);
    const char *readBack = getenv("XCTestSessionIdentifier");

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary<NSString *, id> *> *loadLogs = [NSMutableArray array];
    NSInteger loadedCount = 0;

    for (NSString *path in [self orderedCandidateLibraries]) {
        BOOL exists = [fm fileExistsAtPath:path];
        if (!exists) { continue; }

        dlerror();
        void *handle = dlopen(path.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        const char *err = dlerror();
        if (handle != NULL) {
            loadedCount += 1;
            [loadLogs addObject:@{
                @"path": path,
                @"exists": @YES,
                @"loaded": @YES,
                @"error": @""
            }];
        } else {
            [loadLogs addObject:@{
                @"path": path,
                @"exists": @YES,
                @"loaded": @NO,
                @"error": err ? [NSString stringWithUTF8String:err] : @"未知 dlopen 错误"
            }];
        }
    }

    // 关键：在首次访问 XCUIDevice.sharedDevice 之前，将 XCTestConfiguration 设为 UI Testing 模式
    BOOL uiConfigApplied = NO;
    Class cfgCls = NSClassFromString(@"XCTestConfiguration");
    if (cfgCls != Nil) {
        @try {
            id cfg = [[cfgCls alloc] init];
            SEL setUISel = NSSelectorFromString(@"setInitializeForUITesting:");
            if ([cfg respondsToSelector:setUISel]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(cfg, setUISel, YES);
            }
            // iOS 15.x (iPhone 6s Plus / 7) 兼容：显式向 XCTestConfiguration 注入 sessionIdentifier
            NSUUID *nsUuid = [[NSUUID alloc] initWithUUIDString:uuid];
            SEL setSidSel = NSSelectorFromString(@"setSessionIdentifier:");
            if (nsUuid != nil && [cfg respondsToSelector:setSidSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(cfg, setSidSel, nsUuid);
            }
            SEL setPathSel = NSSelectorFromString(@"setAutomationFrameworkPath:");
            if ([cfg respondsToSelector:setPathSel]) {
                NSString *axPath = [fm fileExistsAtPath:@"/System/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework"]
                    ? @"/System/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework"
                    : @"/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework";
                ((void (*)(id, SEL, id))objc_msgSend)(cfg, setPathSel, axPath);
            }
            SEL setActiveSel = NSSelectorFromString(@"setActiveTestConfiguration:");
            if ([cfgCls respondsToSelector:setActiveSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(cfgCls, setActiveSel, cfg);
                uiConfigApplied = YES;
            }
        } @catch (NSException *ignored) {
            uiConfigApplied = NO;
        }
    }

    NSArray<NSString *> *targetClasses = @[
        @"XCTRunnerDaemonSession",
        @"XCAXClient_iOS",
        @"XCAccessibilityElement",
        @"XCSynthesizedEventRecord",
        @"XCPointerEventPath",
        @"XCElementSnapshot",
        @"XCUIScreen",
        @"XCUIApplication",
        @"XCTestDriver",
        @"XCUIDevice"
    ];
    NSMutableDictionary<NSString *, NSNumber *> *classStatus = [NSMutableDictionary dictionary];
    for (NSString *clsName in targetClasses) {
        classStatus[clsName] = @(NSClassFromString(clsName) != Nil);
    }

    BOOL loadOk = (loadedCount > 0) && [classStatus[@"XCTRunnerDaemonSession"] boolValue];
    return @{
        @"ok": @(loadOk),
        @"pid": @([self currentProcessID]),
        @"sessionUUID": uuid,
        @"envVerified": @(readBack != NULL && strcmp(readBack, uuid.UTF8String) == 0),
        @"uiConfigApplied": @(uiConfigApplied),
        @"loadedCount": @(loadedCount),
        @"loadLogs": loadLogs,
        @"classes": classStatus,
        @"discoveredXCTClasses": [self discoverLoadedXCTestClassNames]
    };
    } @finally {
        [sXCTestDriverLock unlock];
    }
}

+ (nullable id)sharedDaemonSession {
    Class sessionCls = NSClassFromString(@"XCTRunnerDaemonSession");
    if (sessionCls == Nil) { return nil; }
    static SEL sharedSel = NULL;
    if (sharedSel == NULL) { sharedSel = NSSelectorFromString(@"sharedSession"); }
    if (![sessionCls respondsToSelector:sharedSel]) { return nil; }
    return ((id (*)(id, SEL))objc_msgSend)(sessionCls, sharedSel);
}

+ (nullable id)sharedXCUIDevice {
    Class devCls = NSClassFromString(@"XCUIDevice");
    if (devCls == Nil) { return nil; }
    static SEL sharedSel = NULL;
    if (sharedSel == NULL) { sharedSel = NSSelectorFromString(@"sharedDevice"); }
    if ([devCls respondsToSelector:sharedSel]) {
        return ((id (*)(id, SEL))objc_msgSend)(devCls, sharedSel);
    }
    return nil;
}

+ (nullable id)sharedAXClient {
    // 1. iOS 17 - 27 标准路径：[[XCUIDevice sharedDevice] accessibilityInterface]
    id dev = [self sharedXCUIDevice];
    if (dev != nil) {
        static SEL axSel = NULL;
        if (axSel == NULL) { axSel = NSSelectorFromString(@"accessibilityInterface"); }
        if ([dev respondsToSelector:axSel]) {
            id client = ((id (*)(id, SEL))objc_msgSend)(dev, axSel);
            if (client != nil) {
                return client;
            }
        }
    }
    // 2. iOS 15 - 16 兼容路径：[XCAXClient_iOS sharedClient]
    Class axCls = NSClassFromString(@"XCAXClient_iOS");
    if (axCls != Nil) {
        static SEL sharedSel = NULL;
        if (sharedSel == NULL) { sharedSel = NSSelectorFromString(@"sharedClient"); }
        if ([axCls respondsToSelector:sharedSel]) {
            return ((id (*)(id, SEL))objc_msgSend)(axCls, sharedSel);
        }
    }
    return nil;
}

+ (NSDictionary<NSString *, id> *)inspectMethodsOfClassNamed:(NSString *)className {
    Class cls = NSClassFromString(className);
    if (cls == Nil) {
        return @{ @"ok": @NO, @"className": className, @"message": @"类尚未加载" };
    }

    NSMutableArray<NSString *> *instanceMethods = [NSMutableArray array];
    unsigned int iCount = 0;
    Method *iList = class_copyMethodList(cls, &iCount);
    if (iList != NULL) {
        for (unsigned int i = 0; i < iCount; i++) {
            [instanceMethods addObject:NSStringFromSelector(method_getName(iList[i]))];
        }
        free(iList);
    }
    [instanceMethods sortUsingSelector:@selector(compare:)];

    NSMutableArray<NSString *> *classMethods = [NSMutableArray array];
    unsigned int cCount = 0;
    Method *cList = class_copyMethodList(object_getClass(cls), &cCount);
    if (cList != NULL) {
        for (unsigned int i = 0; i < cCount; i++) {
            [classMethods addObject:NSStringFromSelector(method_getName(cList[i]))];
        }
        free(cList);
    }
    [classMethods sortUsingSelector:@selector(compare:)];

    return @{
        @"ok": @YES,
        @"className": className,
        @"classMethods": classMethods,
        @"instanceMethods": instanceMethods
    };
}

/// 关闭 iOS 15+ 无 XCTestCase 上下文时默认 5.0 秒的隐式无障碍事件确认等待（将点击/滑动延迟从 5007ms 压回 ~50ms）
+ (void)disableImplicitEventConfirmationDelayOnTarget:(nullable id)target {
    if (target == nil) { return; }
    NSArray<NSString *> *selNames = @[
        @"setImplicitEventConfirmationIntervalForCurrentContextWithoutSideEffects:",
        @"setImplicitEventConfirmationIntervalForCurrentContext:"
    ];
    for (NSString *selName in selNames) {
        SEL sel = NSSelectorFromString(selName);
        if ([target respondsToSelector:sel]) {
            @try {
                Method m = class_getInstanceMethod([target class], sel);
                char argType[32] = {0};
                if (m != NULL) {
                    method_getArgumentType(m, 2, argType, sizeof(argType));
                }
                if (argType[0] == 'f') {
                    ((void (*)(id, SEL, float))objc_msgSend)(target, sel, 0.0f);
                } else {
                    ((void (*)(id, SEL, double))objc_msgSend)(target, sel, 0.0);
                }
            } @catch (NSException *ignored) {}
        }
    }
}

/// 统一应用零确认等待与快速 AX 超时上限，彻底防止 iOS 15 触控 5s 卡顿与 60s 默认 AX 挂死
+ (void)configureFastEventSynthesisAndTimeouts {
    id session = [self sharedDaemonSession];
    if (session != nil) {
        [self disableImplicitEventConfirmationDelayOnTarget:session];
    }
    id dev = [self sharedXCUIDevice];
    if (dev != nil) {
        [self disableImplicitEventConfirmationDelayOnTarget:dev];
        static SEL evSynthSel = NULL;
        if (evSynthSel == NULL) { evSynthSel = NSSelectorFromString(@"eventSynthesizer"); }
        if ([dev respondsToSelector:evSynthSel]) {
            @try {
                id evSynth = ((id (*)(id, SEL))objc_msgSend)(dev, evSynthSel);
                [self disableImplicitEventConfirmationDelayOnTarget:evSynth];
            } @catch (NSException *ignored) {}
        }
    }
    id axClient = [self sharedAXClient];
    if (axClient != nil) {
        [self ensureAXCacheInitialized];
        [sAXElementCacheLock lock];
        double desiredTimeout = sHasExplicitAXTimeout ? sSnapshotTimeoutSec : 6.0;
        [sAXElementCacheLock unlock];
        if (fabs(sAppliedAXTimeoutSec - desiredTimeout) > 0.05) {
            static SEL setTimeoutSel = NULL;
            if (setTimeoutSel == NULL) { setTimeoutSel = NSSelectorFromString(@"setAXTimeout:"); }
            if ([axClient respondsToSelector:setTimeoutSel]) {
                @try {
                    Method tm = class_getInstanceMethod([axClient class], setTimeoutSel);
                    char argType[32] = {0};
                    if (tm != NULL) { method_getArgumentType(tm, 2, argType, sizeof(argType)); }
                    if (argType[0] == 'f') {
                        ((void (*)(id, SEL, float))objc_msgSend)(axClient, setTimeoutSel, (float)desiredTimeout);
                    } else {
                        ((void (*)(id, SEL, double))objc_msgSend)(axClient, setTimeoutSel, desiredTimeout);
                    }
                    sAppliedAXTimeoutSec = desiredTimeout;
                } @catch (NSException *ignored) {}
            }
        }
    }
}

+ (NSDictionary<NSString *, id> *)probeDaemonSessionHandshake {
    @try {
        id session = [self sharedDaemonSession];
        if (session == nil) {
            return @{
                @"ok": @NO,
                @"message": @"未获取到 XCTRunnerDaemonSession.sharedSession（请先执行 dlopen，并确保已激活 PID 授权）"
            };
        }

        NSArray<NSString *> *selectors = @[
            @"daemonProxy",
            @"enableAutomationModeWithError:",
            @"hasStarted",
            @"supportsEventSynthesis",
            @"useLegacyEventCoordinateTransformationPath",
            @"requestAutomationSessionForTestTargetWithPID:reply:",
            @"setImplicitEventConfirmationIntervalForCurrentContext:"
        ];
        NSMutableDictionary<NSString *, NSNumber *> *selStatus = [NSMutableDictionary dictionary];
        for (NSString *name in selectors) {
            selStatus[name] = @([session respondsToSelector:NSSelectorFromString(name)]);
        }

        id daemonProxy = nil;
        SEL proxySel = NSSelectorFromString(@"daemonProxy");
        if ([session respondsToSelector:proxySel]) {
            daemonProxy = ((id (*)(id, SEL))objc_msgSend)(session, proxySel);
        }

        // 触发 DaemonSession 完成 UI 自动化初始化，并立即关闭 5.0s 隐式事件确认等待
        SEL finishUISel = NSSelectorFromString(@"finishInitializationForUIAutomation");
        if ([session respondsToSelector:finishUISel]) {
            @try {
                ((void (*)(id, SEL))objc_msgSend)(session, finishUISel);
            } @catch (NSException *ignored) {}
        }
        [self configureFastEventSynthesisAndTimeouts];

        // 读取 XCUIDevice.configuredForUITesting 状态
        BOOL deviceConfigured = NO;
        id dev = [self sharedXCUIDevice];
        SEL cfgSel = NSSelectorFromString(@"configuredForUITesting");
        if (dev != nil && [dev respondsToSelector:cfgSel]) {
            deviceConfigured = ((BOOL (*)(id, SEL))objc_msgSend)(dev, cfgSel);
        }

        id axClient = [self sharedAXClient];
        NSMutableDictionary<NSString *, NSNumber *> *axSelStatus = [NSMutableDictionary dictionary];
        if (axClient != nil) {
            NSArray<NSString *> *axSelectors = @[
                @"activeApplications",
                @"activeForegroundApplications",
                @"systemApplication",
                @"defaultParameters",
                @"loadAccessibility:",
                @"requestSnapshotForElement:attributes:parameters:error:",
                @"snapshotForElement:attributes:parameters:error:",
                @"performAction:onElement:value:error:"
            ];
            for (NSString *name in axSelectors) {
                axSelStatus[name] = @([axClient respondsToSelector:NSSelectorFromString(name)]);
            }
        }

        return @{
            @"ok": @YES,
            @"message": @"已获取 XCTRunnerDaemonSession 实例！",
            @"sessionClass": NSStringFromClass([session class]) ?: @"",
            @"sessionDescription": [session description] ?: @"",
            @"hasDaemonProxy": @(daemonProxy != nil),
            @"daemonProxyDescription": daemonProxy ? ([daemonProxy description] ?: @"") : @"",
            @"deviceConfiguredForUITesting": @(deviceConfigured),
            @"sessionSelectors": selStatus,
            @"axClientAvailable": @(axClient != nil),
            @"axClientSelectors": axSelStatus
        };
    } @catch (NSException *exception) {
        return @{
            @"ok": @NO,
            @"message": [NSString stringWithFormat:@"捕获异常 %@: %@", exception.name, exception.reason ?: @""]
        };
    }
}

+ (NSDictionary<NSString *, id> *)enableAutomationMode {
    @try {
        id session = [self sharedDaemonSession];
        if (session == nil) {
            return @{ @"ok": @NO, @"message": @"请先加载 XCTest 并建立 DaemonSession" };
        }
        SEL enableSel = NSSelectorFromString(@"enableAutomationModeWithError:");
        if (![session respondsToSelector:enableSel]) {
            return @{ @"ok": @NO, @"message": @"当前版本 XCTRunnerDaemonSession 不响应 enableAutomationModeWithError:" };
        }
        NSError *error = nil;
        BOOL ok = ((BOOL (*)(id, SEL, NSError * __autoreleasing *))objc_msgSend)(session, enableSel, &error);
        return @{
            @"ok": @(ok),
            @"error": error ? (error.localizedDescription ?: [error description]) : @"",
            @"errorDomain": error ? (error.domain ?: @"") : @"",
            @"errorCode": error ? @(error.code) : @0
        };
    } @catch (NSException *exception) {
        return @{
            @"ok": @NO,
            @"message": [NSString stringWithFormat:@"捕获异常 %@: %@", exception.name, exception.reason ?: @""]
        };
    }
}

/// 将 XCTest elementType 枚举数字转为可读类型名（对齐 WDA / XCUITest 命名）
+ (NSString *)nameForElementType:(NSUInteger)t {
    static NSDictionary<NSNumber *, NSString *> *map = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = @{
            @0: @"Any", @1: @"Other", @2: @"Application", @3: @"Group", @4: @"Window",
            @5: @"Sheet", @6: @"Drawer", @7: @"Alert", @8: @"Dialog", @9: @"Button",
            @10: @"RadioButton", @11: @"RadioGroup", @12: @"CheckBox", @13: @"DisclosureTriangle",
            @14: @"PopUpButton", @15: @"ComboBox", @16: @"MenuButton", @17: @"ToolbarButton",
            @18: @"Popover", @19: @"Keyboard", @20: @"Key", @21: @"NavigationBar",
            @22: @"TabBar", @23: @"TabGroup", @24: @"Toolbar", @25: @"StatusBar",
            @26: @"Table", @27: @"TableRow", @28: @"TableColumn", @29: @"Outline",
            @30: @"OutlineRow", @31: @"Browser", @32: @"CollectionView", @33: @"Slider",
            @34: @"PageIndicator", @35: @"ProgressIndicator", @36: @"ActivityIndicator",
            @37: @"SegmentedControl", @38: @"Picker", @39: @"PickerWheel", @40: @"Switch",
            @41: @"Toggle", @42: @"Link", @43: @"Image", @44: @"Icon", @45: @"SearchField",
            @46: @"ScrollView", @47: @"ScrollBar", @48: @"StaticText", @49: @"TextField",
            @50: @"SecureTextField", @51: @"DatePicker", @52: @"TextView", @53: @"Menu",
            @54: @"MenuItem", @55: @"MenuBar", @56: @"MenuBarItem", @57: @"Map",
            @58: @"WebView", @59: @"IncrementArrow", @60: @"DecrementArrow", @61: @"Timeline",
            @62: @"RatingIndicator", @63: @"ValueIndicator", @64: @"SplitGroup", @65: @"Splitter",
            @66: @"RelevanceIndicator", @67: @"ColorWell", @68: @"HelpTag", @69: @"Matte",
            @70: @"DockItem", @71: @"Ruler", @72: @"RulerMarker", @73: @"Grid",
            @74: @"LevelIndicator", @75: @"Cell", @76: @"LayoutArea", @77: @"LayoutItem",
            @78: @"Handle", @79: @"Stepper", @80: @"Tab", @81: @"TouchBar"
        };
    });
    return map[@(t)] ?: [NSString stringWithFormat:@"Type_%lu", (unsigned long)t];
}

+ (nullable NSString *)collectSnapshot:(id)snapshot
                             parentUid:(NSString *)parentUid
                                 depth:(NSInteger)depth
                              maxDepth:(NSInteger)maxDepth
                              maxNodes:(NSInteger)maxNodes
                           processName:(NSString *)processName
                             axMapInto:(NSMutableDictionary<NSString *, id> *)axMap
                                  into:(NSMutableArray<NSMutableDictionary<NSString *, id> *> *)outNodes {
    if (snapshot == nil || depth > maxDepth || (NSInteger)outNodes.count >= maxNodes) {
        return nil;
    }

    // 预缓存全部节点属性 SEL，彻底消灭每节点 10 次 NSSelectorFromString 反射开销
    static SEL sTypeSel, sIdSel, sLabelSel, sTitleSel, sValSel, sFrameSel, sEnabledSel, sSelectedSel, sAxElemSel, sChildrenSel;
    static dispatch_once_t selOnce;
    dispatch_once(&selOnce, ^{
        sTypeSel = NSSelectorFromString(@"elementType");
        sIdSel = NSSelectorFromString(@"identifier");
        sLabelSel = NSSelectorFromString(@"label");
        sTitleSel = NSSelectorFromString(@"title");
        sValSel = NSSelectorFromString(@"value");
        sFrameSel = NSSelectorFromString(@"frame");
        sEnabledSel = NSSelectorFromString(@"isEnabled");
        sSelectedSel = NSSelectorFromString(@"isSelected");
        sAxElemSel = NSSelectorFromString(@"accessibilityElement");
        sChildrenSel = NSSelectorFromString(@"children");
    });

    NSUInteger elemType = 0;
    if ([snapshot respondsToSelector:sTypeSel]) {
        elemType = ((NSUInteger (*)(id, SEL))objc_msgSend)(snapshot, sTypeSel);
    }

    NSString *identifier = @"";
    if ([snapshot respondsToSelector:sIdSel]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(snapshot, sIdSel);
        if ([v isKindOfClass:[NSString class]]) { identifier = v; }
    }

    NSString *label = @"";
    if ([snapshot respondsToSelector:sLabelSel]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(snapshot, sLabelSel);
        if ([v isKindOfClass:[NSString class]]) { label = v; }
    }

    NSString *title = @"";
    if ([snapshot respondsToSelector:sTitleSel]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(snapshot, sTitleSel);
        if ([v isKindOfClass:[NSString class]]) { title = v; }
    }

    NSString *valStr = @"";
    if ([snapshot respondsToSelector:sValSel]) {
        id v = ((id (*)(id, SEL))objc_msgSend)(snapshot, sValSel);
        if ([v isKindOfClass:[NSString class]]) {
            valStr = v;
        } else if (v != nil && ![v isKindOfClass:[NSNull class]]) {
            valStr = [v description] ?: @"";
        }
    }

    CGRect frame = CGRectZero;
    if ([snapshot respondsToSelector:sFrameSel]) {
        frame = ((CGRect (*)(id, SEL))objc_msgSend)(snapshot, sFrameSel);
        if (CGRectIsNull(frame) || CGRectIsInfinite(frame) ||
            !isfinite(frame.origin.x) || !isfinite(frame.origin.y) ||
            !isfinite(frame.size.width) || !isfinite(frame.size.height)) {
            frame = CGRectZero;
        }
    }

    BOOL enabled = YES;
    if ([snapshot respondsToSelector:sEnabledSel]) {
        enabled = ((BOOL (*)(id, SEL))objc_msgSend)(snapshot, sEnabledSel);
    }

    BOOL selected = NO;
    if ([snapshot respondsToSelector:sSelectedSel]) {
        selected = ((BOOL (*)(id, SEL))objc_msgSend)(snapshot, sSelectedSel);
    }

    // 提前读取当前节点的 XCAccessibilityElement 引用（既用于语义点击缓存，也用于根节点自动绑定 PID -> BundleID）
    id axElem = nil;
    if ([snapshot respondsToSelector:sAxElemSel]) {
        axElem = ((id (*)(id, SEL))objc_msgSend)(snapshot, sAxElemSel);
    }

    // 根节点若为 Application，记录其应用名/标识、绑定 PID->BundleID 缓存并同步实时宽高方向
    NSString *resolvedProcess = processName;
    if (depth == 0 && elemType == 2 && ![processName isEqualToString:@"SpringBoard"]) {
        NSString *trimId = [identifier stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *trimLbl = [label stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimId.length > 0) {
            resolvedProcess = trimId;
        } else if (trimLbl.length > 0) {
            resolvedProcess = trimLbl;
        }
        NSString *mappedBid = [self mapAppLabelToKnownBundleID:(trimId.length > 0 ? trimId : trimLbl)];
        int rootPid = [self extractProcessIDFromObject:axElem];
        if (rootPid > 0 && rootPid != [self currentProcessID] && ![mappedBid isEqualToString:@"com.apple.springboard"]) {
            [sAXElementCacheLock lock];
            sLastKnownForegroundPID = rootPid;
            [sAXElementCacheLock unlock];
        }
        if (mappedBid.length > 0) {
            [self recordKnownBundleID:mappedBid forPID:rootPid appName:(trimLbl.length > 0 ? trimLbl : mappedBid)];
            if (![resolvedProcess containsString:@"."]) {
                resolvedProcess = mappedBid;
            }
        }
        if (frame.size.width >= 280.0 && frame.size.height >= 280.0) {
            NSInteger inferredOri = (frame.size.width > frame.size.height) ? 3 : 1;
            [sAXElementCacheLock lock];
            sObservedForegroundWidthPt = frame.size.width;
            sObservedForegroundHeightPt = frame.size.height;
            sCachedOrientation = inferredOri;
            [sAXElementCacheLock unlock];
        }
    }

    BOOL visible = !CGRectIsEmpty(frame) && frame.size.width > 0.5 && frame.size.height > 0.5;
    NSString *uid = [self nextMonotonicNodeUID];

    if (axElem != nil) {
        axMap[uid] = axElem;
    }

    NSMutableArray<NSString *> *childUids = [NSMutableArray array];
    NSMutableDictionary<NSString *, id> *nodeDict = [@{
        @"uid": uid,
        @"parentUid": parentUid ?: @"",
        @"childUids": childUids,
        @"type": [self nameForElementType:elemType],
        @"identifier": identifier,
        @"label": label,
        @"title": title,
        @"value": valStr,
        @"x": @(frame.origin.x),
        @"y": @(frame.origin.y),
        @"width": @(frame.size.width),
        @"height": @(frame.size.height),
        @"depth": @(depth),
        @"visible": @(visible),
        @"enabled": @(enabled),
        @"selected": @(selected),
        @"process": resolvedProcess
    } mutableCopy];
    [outNodes addObject:nodeDict];

    if ([snapshot respondsToSelector:sChildrenSel]) {
        id children = ((id (*)(id, SEL))objc_msgSend)(snapshot, sChildrenSel);
        if ([children isKindOfClass:[NSArray class]]) {
            NSInteger childCap = MAX(8, sActiveMaxChildrenLimit);
            NSInteger visitedChildren = 0;
            for (id child in (NSArray *)children) {
                if ((NSInteger)outNodes.count >= maxNodes || visitedChildren >= childCap) { break; }
                visitedChildren++;
                NSString *childUid = [self collectSnapshot:child
                                                 parentUid:uid
                                                     depth:depth + 1
                                                  maxDepth:maxDepth
                                                  maxNodes:maxNodes
                                               processName:resolvedProcess
                                                 axMapInto:axMap
                                                      into:outNodes];
                if (childUid.length > 0) {
                    [childUids addObject:childUid];
                }
            }
        }
    }
    return uid;
}

/// 静态缓存精简无障碍属性投影（剔除昂贵的几何光栅遮挡计算属性，降低被测 App IPC 序列化开销）
+ (nullable NSArray *)cachedSnapshotAttributesForClient:(nullable id)axClient {
    static NSArray *sCachedAttrs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class snapCls = NSClassFromString(@"XCElementSnapshot");
        SEL attrMapSel = NSSelectorFromString(@"axAttributesForElementSnapshotKeyPaths:isMacOS:");
        if (snapCls != Nil && [snapCls respondsToSelector:attrMapSel]) {
            @try {
                NSArray<NSString *> *keyPaths = @[
                    @"elementType", @"identifier", @"label", @"title",
                    @"value", @"frame", @"enabled", @"selected"
                ];
                id mapped = ((id (*)(id, SEL, id, BOOL))objc_msgSend)(snapCls, attrMapSel, keyPaths, NO);
                if ([mapped isKindOfClass:[NSSet class]]) {
                    sCachedAttrs = [(NSSet *)mapped allObjects];
                } else if ([mapped isKindOfClass:[NSArray class]]) {
                    sCachedAttrs = [(NSArray *)mapped copy];
                }
            } @catch (NSException *ignored) {
                sCachedAttrs = nil;
            }
        }
    });
    if (sCachedAttrs != nil) {
        return sCachedAttrs;
    }
    if (axClient != nil) {
        SEL attrsSel = NSSelectorFromString(@"defaultAttributes");
        if ([axClient respondsToSelector:attrsSel]) {
            id defAttrs = ((id (*)(id, SEL))objc_msgSend)(axClient, attrsSel);
            if ([defAttrs isKindOfClass:[NSSet class]]) {
                return [(NSSet *)defAttrs allObjects];
            } else if ([defAttrs isKindOfClass:[NSArray class]]) {
                return (NSArray *)defAttrs;
            }
        }
    }
    return nil;
}

+ (void)resetAXSubsystemState {
    [self ensureAXCacheInitialized];
    [sXCTestDriverLock lock];
    sAXSubsystemLoaded = NO;
    sPreferDaemonSessionXPC = YES;
    sHasExplicitAXTimeout = NO;
    sAppliedAXTimeoutSec = -1.0;
    [sXCTestDriverLock unlock];
    [sAXElementCacheLock lock];
    sCachedForegroundInfo = nil;
    sCachedForegroundInfoTime = 0;
    sLastScreenshotError = @"";
    sAuthorizationLostFlag = NO;
    [sAXElementCacheLock unlock];
}

+ (void)applyAXDriverSettingsWaitForQuiescence:(BOOL)waitForQuiescence
                             snapshotTimeoutMs:(NSInteger)timeoutMs {
    [self ensureAXCacheInitialized];
    double sec = MAX(0.3, MIN(15.0, (double)timeoutMs / 1000.0));
    [sAXElementCacheLock lock];
    sWaitForQuiescence = waitForQuiescence;
    sSnapshotTimeoutSec = sec;
    sHasExplicitAXTimeout = YES;
    [sAXElementCacheLock unlock];
}

+ (void)checkAndMarkAuthorizationLost:(nullable NSString *)errorText {
    if (errorText.length == 0) { return; }
    NSString *lower = [errorText lowercaseString];
    if ([lower containsString:@"not authorized"] || [lower containsString:@"not permitted for ui testing"]) {
        [sXCTestDriverLock lock];
        sAXSubsystemLoaded = NO;
        [sXCTestDriverLock unlock];
        [sAXElementCacheLock lock];
        sAuthorizationLostFlag = YES;
        [sAXElementCacheLock unlock];
    }
}

+ (BOOL)consumeAuthorizationLostFlag {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    BOOL lost = sAuthorizationLostFlag;
    sAuthorizationLostFlag = NO;
    [sAXElementCacheLock unlock];
    return lost;
}

+ (NSString *)lastScreenshotErrorMessage {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    NSString *msg = sLastScreenshotError ?: @"";
    [sAXElementCacheLock unlock];
    return msg;
}

+ (void)setLastScreenshotErrorMessage:(NSString *)msg {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    sLastScreenshotError = msg ?: @"";
    [sAXElementCacheLock unlock];
}

/// 递归清洗 XPC 参数字典：保留全部合法 NSSecureCoding 基础类型与集合，剔除非安全编码对象
+ (nullable id)sanitizeSecureCodingValue:(nullable id)obj depth:(NSInteger)depth {
    if (obj == nil || depth > 8) { return nil; }
    if ([obj isKindOfClass:[NSNumber class]] ||
        [obj isKindOfClass:[NSString class]] ||
        [obj isKindOfClass:[NSData class]] ||
        [obj isKindOfClass:[NSNull class]] ||
        [obj isKindOfClass:[NSDate class]]) {
        return obj;
    }
    if ([obj isKindOfClass:[NSArray class]]) {
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:[(NSArray *)obj count]];
        for (id item in (NSArray *)obj) {
            id clean = [self sanitizeSecureCodingValue:item depth:depth + 1];
            if (clean != nil) { [arr addObject:clean]; }
        }
        return arr;
    }
    if ([obj isKindOfClass:[NSSet class]]) {
        NSMutableSet *set = [NSMutableSet setWithCapacity:[(NSSet *)obj count]];
        for (id item in (NSSet *)obj) {
            id clean = [self sanitizeSecureCodingValue:item depth:depth + 1];
            if (clean != nil) { [set addObject:clean]; }
        }
        return set;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithCapacity:[(NSDictionary *)obj count]];
        [(NSDictionary *)obj enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            id ck = [self sanitizeSecureCodingValue:k depth:depth + 1];
            id cv = [self sanitizeSecureCodingValue:v depth:depth + 1];
            if (ck != nil && cv != nil) {
                dict[ck] = cv;
            }
        }];
        return dict;
    }
    if ([obj conformsToProtocol:@protocol(NSSecureCoding)]) {
        return obj;
    }
    return nil;
}

/// 兼容从 XCAccessibilityElement / XCUIApplication / XCUIApplicationProcess 提取真实 PID
+ (int)extractProcessIDFromObject:(nullable id)obj {
    if (obj == nil) { return 0; }
    static SEL sPidIdentSel = NULL, sProcIDSel = NULL, sAppProcSel = NULL, sBidSel = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sPidIdentSel = NSSelectorFromString(@"processIdentifier");
        sProcIDSel = NSSelectorFromString(@"processID");
        sAppProcSel = NSSelectorFromString(@"applicationProcess");
        sBidSel = NSSelectorFromString(@"bundleIdentifier");
    });
    @try {
        if ([obj respondsToSelector:sPidIdentSel]) {
            int p = ((int (*)(id, SEL))objc_msgSend)(obj, sPidIdentSel);
            if (p > 0) { return p; }
        }
        if ([obj respondsToSelector:sProcIDSel]) {
            int p = ((int (*)(id, SEL))objc_msgSend)(obj, sProcIDSel);
            if (p > 0) { return p; }
        }
        if ([obj respondsToSelector:sAppProcSel]) {
            id proc = ((id (*)(id, SEL))objc_msgSend)(obj, sAppProcSel);
            if (proc != nil) {
                if ([proc respondsToSelector:sProcIDSel]) {
                    int p = ((int (*)(id, SEL))objc_msgSend)(proc, sProcIDSel);
                    if (p > 0) { return p; }
                }
                if ([proc respondsToSelector:sPidIdentSel]) {
                    int p = ((int (*)(id, SEL))objc_msgSend)(proc, sPidIdentSel);
                    if (p > 0) { return p; }
                }
            }
        }
        if ([obj respondsToSelector:sBidSel]) {
            id bid = ((id (*)(id, SEL))objc_msgSend)(obj, sBidSel);
            NSString *selfBid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
            if ([bid isKindOfClass:[NSString class]] && selfBid.length > 0 &&
                [(NSString *)bid caseInsensitiveCompare:selfBid] == NSOrderedSame) {
                return [self currentProcessID];
            }
        }
    } @catch (NSException *ignored) {}
    return 0;
}

/// 将任意系统前台应用对象（含 iOS 26 activeForegroundApplications 返回的 XCUIApplication）安全转换为纯正 XCAccessibilityElement
+ (nullable id)resolveAccessibilityElementFromObject:(nullable id)rawObj {
    if (rawObj == nil) { return nil; }
    Class axElemClass = NSClassFromString(@"XCAccessibilityElement");
    if (axElemClass != Nil && [rawObj isKindOfClass:axElemClass]) {
        return rawObj;
    }
    static SEL sAxElemSel = NULL, sAppProcSel = NULL, sByPidSel = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sAxElemSel = NSSelectorFromString(@"accessibilityElement");
        sAppProcSel = NSSelectorFromString(@"applicationProcess");
        sByPidSel = NSSelectorFromString(@"elementWithProcessIdentifier:");
    });
    @try {
        // 1. 直接读取 accessibilityElement
        if ([rawObj respondsToSelector:sAxElemSel]) {
            id unwrapped = ((id (*)(id, SEL))objc_msgSend)(rawObj, sAxElemSel);
            if (unwrapped != nil && (axElemClass == Nil || [unwrapped isKindOfClass:axElemClass] || [unwrapped conformsToProtocol:@protocol(NSSecureCoding)])) {
                return unwrapped;
            }
        }
        // 2. 读取 XCUIApplication.applicationProcess.accessibilityElement
        if ([rawObj respondsToSelector:sAppProcSel]) {
            id proc = ((id (*)(id, SEL))objc_msgSend)(rawObj, sAppProcSel);
            if (proc != nil && [proc respondsToSelector:sAxElemSel]) {
                id unwrapped = ((id (*)(id, SEL))objc_msgSend)(proc, sAxElemSel);
                if (unwrapped != nil && (axElemClass == Nil || [unwrapped isKindOfClass:axElemClass] || [unwrapped conformsToProtocol:@protocol(NSSecureCoding)])) {
                    return unwrapped;
                }
            }
        }
        // 3. 通过 processID / processIdentifier 构造纯正的 XCAccessibilityElement
        int pid = [self extractProcessIDFromObject:rawObj];
        if (pid > 0 && axElemClass != Nil && [axElemClass respondsToSelector:sByPidSel]) {
            id byPid = ((id (*)(id, SEL, int))objc_msgSend)(axElemClass, sByPidSel, pid);
            if (byPid != nil) {
                return byPid;
            }
        }
    } @catch (NSException *ignored) {}
    if ([rawObj conformsToProtocol:@protocol(NSSecureCoding)]) {
        return rawObj;
    }
    return nil;
}

+ (NSDictionary<NSString *, id> *)dumpForegroundNodesWithMaxDepth:(NSInteger)maxDepth
                                                       maxNodes:(NSInteger)maxNodes
                                             includeSpringBoard:(BOOL)includeSpringBoard {
    return [self dumpForegroundNodesWithMaxDepth:maxDepth
                                        maxNodes:maxNodes
                                     maxChildren:80
                              includeSpringBoard:includeSpringBoard];
}

+ (NSDictionary<NSString *, id> *)dumpForegroundNodesWithMaxDepth:(NSInteger)maxDepth
                                                       maxNodes:(NSInteger)maxNodes
                                                    maxChildren:(NSInteger)maxChildren
                                             includeSpringBoard:(BOOL)includeSpringBoard {
    [self ensureAXCacheInitialized];
    [sXCTestDriverLock lock];
    @autoreleasepool {
    NSDate *start = [NSDate date];
    @try {
        NSInteger depthLimitFast = MAX(1, maxDepth);
        NSInteger nodeLimitFast = MAX(10, maxNodes);
        NSInteger childLimitFast = (maxChildren > 0) ? MAX(8, maxChildren) : 80;
        sActiveMaxChildrenLimit = childLimitFast;

        // 默认全程走 DaemonSessionXPC 纯异步信号量通道（兼容 iOS 15 ~ 27）：
        // 严禁在后台 GCD 工作线程回退 XCAXClient_iOS.activeApplications（否则 XCTWaiter 在无 Source 的 CFRunLoop 上会触发 100% CPU 忙等死循环！）
        if (sPreferDaemonSessionXPC) {
            NSDictionary *fastRes = [self dumpNodesViaDaemonSessionWithMaxDepth:depthLimitFast maxNodes:nodeLimitFast];
            if (![fastRes[@"unsupportedSelector"] boolValue]) {
                return fastRes;
            }
            sPreferDaemonSessionXPC = NO;
        }

        id axClient = [self sharedAXClient];
        if (axClient == nil) {
            return @{ @"ok": @NO, @"message": @"无法获取 XCAXClient_iOS（请先加载 XCUIAutomation 并建立 DaemonSession）" };
        }

        // 仅在首次加载无障碍子系统；仅当用户显式通过 setDriverSettings 指定 snapshotTimeoutMs 时才改写系统默认 AXTimeout
        [sAXElementCacheLock lock];
        BOOL hasExplicitTimeout = sHasExplicitAXTimeout;
        double targetTimeoutSec = sSnapshotTimeoutSec;
        BOOL wantQuiescence = sWaitForQuiescence;
        [sAXElementCacheLock unlock];

        if (!sAXSubsystemLoaded) {
            BOOL loadOk = YES;
            SEL loadAXSel = NSSelectorFromString(@"loadAccessibility:");
            if ([axClient respondsToSelector:loadAXSel]) {
                NSError *loadErr = nil;
                loadOk = ((BOOL (*)(id, SEL, NSError * __autoreleasing *))objc_msgSend)(axClient, loadAXSel, &loadErr);
            }
            if (loadOk) {
                sAXSubsystemLoaded = YES;
            }
        }
        // 统一确保关闭 5s 隐式确认等待并将 AXTimeout 控制在合理上限（默认 2.0s，绝不保持系统默认 60s）
        [self configureFastEventSynthesisAndTimeouts];
        (void)hasExplicitTimeout;
        (void)targetTimeoutSec;

        // 跨版本兼容：iOS 17-27 为 requestSnapshotForElement:...，iOS 15-16 为 snapshotForElement:...
        SEL snapSel = NSSelectorFromString(@"requestSnapshotForElement:attributes:parameters:error:");
        if (![axClient respondsToSelector:snapSel]) {
            snapSel = NSSelectorFromString(@"snapshotForElement:attributes:parameters:error:");
        }
        SEL activeSel = NSSelectorFromString(@"activeForegroundApplications");
        if (![axClient respondsToSelector:activeSel]) {
            activeSel = NSSelectorFromString(@"activeApplications");
        }
        if (![axClient respondsToSelector:activeSel] || ![axClient respondsToSelector:snapSel]) {
            return @{
                @"ok": @NO,
                @"message": @"XCAXClient_iOS 缺少预期的抓树 selector",
                @"methods": [self inspectMethodsOfClassNamed:@"XCAXClient_iOS"]
            };
        }

        NSArray *attrs = [self cachedSnapshotAttributesForClient:axClient];

        // 构造默认参数并递归清洗非 NSSecureCoding 对象，防止 iOS 26 NSXPCEncoder 抛异常
        NSMutableDictionary *params = [NSMutableDictionary dictionary];
        SEL paramsSel = NSSelectorFromString(@"defaultParameters");
        if ([axClient respondsToSelector:paramsSel]) {
            @try {
                id defParams = ((id (*)(id, SEL))objc_msgSend)(axClient, paramsSel);
                id cleaned = [self sanitizeSecureCodingValue:defParams depth:0];
                if ([cleaned isKindOfClass:[NSDictionary class]]) {
                    [params addEntriesFromDictionary:(NSDictionary *)cleaned];
                }
            } @catch (NSException *ignored) {}
        }
        NSInteger depthLimit = MAX(1, maxDepth);
        NSInteger childLimit = (maxChildren > 0) ? MAX(8, maxChildren) : 80;
        sActiveMaxChildrenLimit = childLimit;
        params[@"maxDepth"] = @(depthLimit);
        if (maxChildren > 0) {
            params[@"maxChildren"] = @(childLimit);
        }
        NSDictionary *minimalParams = @{ @"maxDepth": @(depthLimit), @"maxChildren": @(childLimit) };
        (void)wantQuiescence;

        NSMutableArray *targets = [NSMutableArray array];
        NSMutableSet<NSNumber *> *seenPids = [NSMutableSet set];
        NSMutableArray<NSString *> *rawTargetClasses = [NSMutableArray array];
        void (^appendUniqueTarget)(id) = ^(id rawItem) {
            if (rawItem == nil) { return; }
            NSString *rawClsName = NSStringFromClass([rawItem class]) ?: @"?";
            id elem = [self resolveAccessibilityElementFromObject:rawItem];
            int pid = [self extractProcessIDFromObject:elem ?: rawItem];
            if (rawTargetClasses.count < 8) {
                [rawTargetClasses addObject:[NSString stringWithFormat:@"%@->%@(pid=%d)",
                    rawClsName,
                    elem ? (NSStringFromClass([elem class]) ?: @"?") : @"nil",
                    pid]];
            }
            if (elem == nil) { return; }
            if (pid > 0) {
                if ([seenPids containsObject:@(pid)]) { return; }
                [seenPids addObject:@(pid)];
            } else if ([targets containsObject:elem]) {
                return;
            }
            [targets addObject:elem];
        };

        // 优先收集 activeApplications（原生 XCAccessibilityElement），再补充 activeForegroundApplications（经 XCUIApplication->PID 安全转换）
        SEL allActiveSel = NSSelectorFromString(@"activeApplications");
        if ([axClient respondsToSelector:allActiveSel]) {
            @try {
                id allApps = ((id (*)(id, SEL))objc_msgSend)(axClient, allActiveSel);
                if ([allApps isKindOfClass:[NSArray class]]) {
                    for (id item in (NSArray *)allApps) { appendUniqueTarget(item); }
                }
            } @catch (NSException *ignored) {}
        }
        SEL fgActiveSel = NSSelectorFromString(@"activeForegroundApplications");
        if ([axClient respondsToSelector:fgActiveSel]) {
            @try {
                id fgApps = ((id (*)(id, SEL))objc_msgSend)(axClient, fgActiveSel);
                if ([fgApps isKindOfClass:[NSArray class]]) {
                    for (id item in (NSArray *)fgApps) { appendUniqueTarget(item); }
                }
            } @catch (NSException *ignored) {}
        }

        id sysApp = nil;
        int sysAppPid = -1;
        SEL sysSel = NSSelectorFromString(@"systemApplication");
        if ([axClient respondsToSelector:sysSel]) {
            @try {
                id rawSys = ((id (*)(id, SEL))objc_msgSend)(axClient, sysSel);
                sysApp = [self resolveAccessibilityElementFromObject:rawSys];
                if (sysApp != nil) {
                    sysAppPid = [self extractProcessIDFromObject:sysApp];
                }
            } @catch (NSException *ignored) {}
        }
        if (includeSpringBoard && sysApp != nil) {
            appendUniqueTarget(sysApp);
        }

        // 若前台目标列表仍为空（极端瞬态），使用当前进程 PID 构造 XCAccessibilityElement 保底
        if (targets.count == 0) {
            Class axElemClass = NSClassFromString(@"XCAccessibilityElement");
            SEL byPidSel = NSSelectorFromString(@"elementWithProcessIdentifier:");
            if (axElemClass != Nil && [axElemClass respondsToSelector:byPidSel]) {
                id selfElem = ((id (*)(id, SEL, int))objc_msgSend)(axElemClass, byPidSel, [self currentProcessID]);
                appendUniqueTarget(selfElem);
            }
        }

        NSMutableDictionary<NSString *, id> *localAXMap = [NSMutableDictionary dictionary];
        NSMutableArray<NSMutableDictionary<NSString *, id> *> *nodes = [NSMutableArray array];
        NSMutableArray<NSString *> *errors = [NSMutableArray array];
        NSInteger nodeLimit = MAX(10, maxNodes);

        for (NSUInteger idx = 0; idx < targets.count; idx++) {
            id axElem = targets[idx];
            int elemPid = [self extractProcessIDFromObject:axElem];
            BOOL isSpringBoardElem = (sysApp != nil && (axElem == sysApp || [axElem isEqual:sysApp] || (sysAppPid > 0 && elemPid == sysAppPid)));

            id snapshot = nil;
            NSError *err = nil;
            @try {
                snapshot = ((id (*)(id, SEL, id, id, id, NSError * __autoreleasing *))objc_msgSend)(
                    axClient, snapSel, axElem, attrs, params, &err
                );
            } @catch (NSException *snapEx) {
                [errors addObject:[NSString stringWithFormat:@"target[%lu] %@: %@", (unsigned long)idx, snapEx.name, snapEx.reason ?: @""]];
                snapshot = nil;
            }
            // 若默认参数集报错或抛异常，自动降级用极简参数重试一次
            if (snapshot == nil) {
                err = nil;
                @try {
                    snapshot = ((id (*)(id, SEL, id, id, id, NSError * __autoreleasing *))objc_msgSend)(
                        axClient, snapSel, axElem, attrs, minimalParams, &err
                    );
                } @catch (NSException *snapEx2) {
                    [errors addObject:[NSString stringWithFormat:@"retry[%lu] %@: %@", (unsigned long)idx, snapEx2.name, snapEx2.reason ?: @""]];
                }
            }
            if (err != nil) {
                NSString *errDesc = err.localizedDescription ?: [err description];
                [errors addObject:errDesc];
                [self checkAndMarkAuthorizationLost:errDesc];
            }
            if (snapshot != nil) {
                NSString *procName = isSpringBoardElem
                    ? @"SpringBoard"
                    : [NSString stringWithFormat:@"ActiveApp_%lu", (unsigned long)idx];
                // 为 SpringBoard 独立预留 120 个保底节点配额，防止业务 App 长列表耗尽 nodeLimit 导致系统权限弹窗漏抓
                NSInteger effectiveMaxNodes = isSpringBoardElem ? MAX(nodeLimit, (NSInteger)nodes.count + 120) : nodeLimit;
                [self collectSnapshot:snapshot
                            parentUid:@""
                                depth:0
                             maxDepth:depthLimit
                             maxNodes:effectiveMaxNodes
                          processName:procName
                            axMapInto:localAXMap
                                 into:nodes];
            }
        }

        if (nodes.count > 0) {
            NSMutableArray<NSString *> *orderedUIDs = [NSMutableArray arrayWithCapacity:nodes.count];
            NSString *firstNonSBProc = nil;
            for (NSDictionary *nd in nodes) {
                NSString *u = nd[@"uid"];
                if ([u isKindOfClass:[NSString class]] && u.length > 0) {
                    [orderedUIDs addObject:u];
                }
                if (firstNonSBProc == nil) {
                    NSString *p = nd[@"process"];
                    if ([p isKindOfClass:[NSString class]] && p.length > 0 && ![p isEqualToString:@"SpringBoard"]) {
                        firstNonSBProc = p;
                    }
                }
            }
            [self mergeAXElementsIntoRingCache:localAXMap orderedUIDs:orderedUIDs foregroundProcess:firstNonSBProc];
        }

        NSInteger costMs = (NSInteger)([[NSDate date] timeIntervalSinceDate:start] * 1000.0);
        // 判定是否为有效真实节点树（剔除 iOS 26 下 XCAXClient_iOS 返回的全空 Any(0x0) 假根壳，确保立刻切换 DaemonSessionXPC 真树通道！）
        BOOL hasSubstantialNode = (nodes.count > targets.count + 1);
        if (!hasSubstantialNode) {
            for (NSDictionary *nd in nodes) {
                NSString *t = [nd[@"type"] isKindOfClass:[NSString class]] ? nd[@"type"] : @"";
                double w = [nd[@"width"] doubleValue];
                double h = [nd[@"height"] doubleValue];
                NSString *lbl = [nd[@"label"] isKindOfClass:[NSString class]] ? nd[@"label"] : @"";
                NSString *ident = [nd[@"identifier"] isKindOfClass:[NSString class]] ? nd[@"identifier"] : @"";
                if (![t isEqualToString:@"Any"] && (w > 1.0 || h > 1.0 || lbl.length > 0 || ident.length > 0)) {
                    hasSubstantialNode = YES;
                    break;
                }
            }
        }
        if (nodes.count > 0 && hasSubstantialNode) {
            return @{
                @"ok": @YES,
                @"source": @"XCAXClient_iOS",
                @"costMs": @(costMs),
                @"targetCount": @(targets.count),
                @"nodeCount": @(nodes.count),
                @"errors": errors,
                @"nodes": nodes
            };
        }
        // 若 XCAXClient_iOS 返回空或仅空壳 Any 节点，切换路线 A：直接经 XCTRunnerDaemonSession XPC 抓全量节点树并缓存高速标记
        NSDictionary *fallback = [self dumpNodesViaDaemonSessionWithMaxDepth:depthLimit maxNodes:nodeLimit];
        if ([fallback[@"ok"] boolValue]) {
            sPreferDaemonSessionXPC = YES;
            return fallback;
        }
        return @{
            @"ok": @NO,
            @"source": @"XCAXClient_iOS+DaemonSession",
            @"costMs": @(costMs),
            @"targetCount": @(targets.count),
            @"targetClasses": rawTargetClasses,
            @"nodeCount": @0,
            @"errors": errors,
            @"fallback": fallback,
            @"nodes": @[]
        };
    } @catch (NSException *exception) {
        NSArray<NSString *> *stack = exception.callStackSymbols ?: @[];
        NSArray<NSString *> *topStack = (stack.count > 6) ? [stack subarrayWithRange:NSMakeRange(0, 6)] : stack;
        // 若 XCAXClient_iOS 抛异常，自动降级走路线 A：XCTRunnerDaemonSession XPC 直连抓树并缓存高速标记
        NSDictionary *fallback = [self dumpNodesViaDaemonSessionWithMaxDepth:MAX(1, maxDepth) maxNodes:MAX(10, maxNodes)];
        if ([fallback[@"ok"] boolValue]) {
            sPreferDaemonSessionXPC = YES;
            return fallback;
        }
        return @{
            @"ok": @NO,
            @"message": [NSString stringWithFormat:@"XCAXClient 异常 %@: %@", exception.name, exception.reason ?: @""],
            @"stack": topStack,
            @"fallback": fallback
        };
    } @finally {
        [sXCTestDriverLock unlock];
    }
    } // @autoreleasepool
}

/// 路线 A 兜底：不依赖 XCUIDevice.configuredForUITesting，直接经 XCTRunnerDaemonSession XPC 抓节点树
+ (NSDictionary<NSString *, id> *)dumpNodesViaDaemonSessionWithMaxDepth:(NSInteger)maxDepth
                                                               maxNodes:(NSInteger)maxNodes {
    NSDate *start = [NSDate date];
    @try {
        id session = [self sharedDaemonSession];
        if (session == nil) {
            return @{ @"ok": @NO, @"message": @"DaemonSession 不可用" };
        }

        // 1. 确保已应用零确认延迟与 6.0s 安全 AXTimeout（彻底防止 iOS 15 默认 2.0s 过早掐断 TikTok 18 层骨架快照导致 kAXErrorIPCTimeout）
        [self configureFastEventSynthesisAndTimeouts];
        if (!sAXSubsystemLoaded) {
            SEL loadAXSel = NSSelectorFromString(@"loadAccessibilityWithTimeout:reply:");
            if ([session respondsToSelector:loadAXSel]) {
                dispatch_semaphore_t semLoad = dispatch_semaphore_create(0);
                __block BOOL axLoadedOk = NO;
                void (^loadReply)(BOOL, NSError * _Nullable) = ^(BOOL loaded, NSError * _Nullable err) {
                    axLoadedOk = loaded || (err == nil);
                    dispatch_semaphore_signal(semLoad);
                };
                ((void (*)(id, SEL, NSTimeInterval, id))objc_msgSend)(session, loadAXSel, 5.0, loadReply);
                dispatch_semaphore_wait(semLoad, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
                if (axLoadedOk) { sAXSubsystemLoaded = YES; }
            }
        }

        // 2. 获取目标应用的 XCAccessibilityElement（100% 纯异步点选探针 + 已知活跃 PID 保底，严禁在后台 GCD 线程调用同步 activeApplications 触发 XCTWaiter 100% CPU 忙等！）
        NSMutableArray *rootElems = [NSMutableArray array];
        NSMutableSet<NSNumber *> *seenRootPids = [NSMutableSet set];
        Class axElemCls = NSClassFromString(@"XCAccessibilityElement");
        SEL byPidSel = NSSelectorFromString(@"elementWithProcessIdentifier:");
        void (^addRootElemUnique)(id) = ^(id candidate) {
            if (candidate == nil) { return; }
            int cPid = [self extractProcessIDFromObject:candidate];
            if (cPid > 0) {
                if ([seenRootPids containsObject:@(cPid)]) { return; }
                [seenRootPids addObject:@(cPid)];
            } else if ([rootElems containsObject:candidate]) {
                return;
            }
            [rootElems addObject:candidate];
        };

        SEL elemAtPtSel = NSSelectorFromString(@"requestElementAtPoint:reply:");
        if ([session respondsToSelector:elemAtPtSel]) {
            CGSize screenSize = [self currentCachedScreenSizePt];
            CGFloat sw = MAX(320.0, screenSize.width);
            CGFloat sh = MAX(480.0, screenSize.height);
            CGPoint probePoints[2] = {
                CGPointMake(sw * 0.50, sh * 0.50),
                CGPointMake(sw * 0.50, sh * 0.24)
            };
            for (int pi = 0; pi < 2; pi++) {
                dispatch_semaphore_t semPt = dispatch_semaphore_create(0);
                __block id hitElem = nil;
                void (^ptReply)(id _Nullable, NSError * _Nullable) = ^(id _Nullable elem, NSError * _Nullable err) {
                    hitElem = elem;
                    dispatch_semaphore_signal(semPt);
                };
                ((void (*)(id, SEL, CGPoint, id))objc_msgSend)(session, elemAtPtSel, probePoints[pi], ptReply);
                NSTimeInterval ptWait = (pi == 0) ? 1.2 : 0.8;
                dispatch_semaphore_wait(semPt, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ptWait * NSEC_PER_SEC)));
                if (hitElem != nil) {
                    int targetPid = [self extractProcessIDFromObject:hitElem];
                    if (targetPid > 0 && axElemCls != Nil && [axElemCls respondsToSelector:byPidSel]) {
                        id appElem = ((id (*)(id, SEL, int))objc_msgSend)(axElemCls, byPidSel, targetPid);
                        addRootElemUnique(appElem);
                        // 若首点已明确命中非 SpringBoard 的业务前台 App，无需再发第二次点选探针
                        [sAXElementCacheLock lock];
                        NSString *knownBid = sPidToBundleIDMap[@(targetPid)];
                        [sAXElementCacheLock unlock];
                        if (pi == 0 && targetPid != [self currentProcessID] &&
                            ![knownBid isEqualToString:@"com.apple.springboard"]) {
                            break;
                        }
                    } else {
                        addRootElemUnique([self resolveAccessibilityElementFromObject:hitElem]);
                        break;
                    }
                }
            }
        }

        // 补充最近一次确认存活的前台业务进程 PID 作为次级保底（防止探针点恰好落在无响应浮层空洞）
        [sAXElementCacheLock lock];
        int lastFgPid = sLastKnownForegroundPID;
        [sAXElementCacheLock unlock];
        if (lastFgPid > 0 && kill((pid_t)lastFgPid, 0) == 0 && axElemCls != Nil && [axElemCls respondsToSelector:byPidSel]) {
            id cachedFgElem = ((id (*)(id, SEL, int))objc_msgSend)(axElemCls, byPidSel, lastFgPid);
            addRootElemUnique(cachedFgElem);
        }

        if (rootElems.count == 0 && axElemCls != Nil) {
            if (sIsHostAppForegroundActive && [axElemCls respondsToSelector:byPidSel]) {
                id selfElem = ((id (*)(id, SEL, int))objc_msgSend)(axElemCls, byPidSel, [self currentProcessID]);
                addRootElemUnique(selfElem);
            }
            SEL devElemSel = NSSelectorFromString(@"deviceElement");
            if ([axElemCls respondsToSelector:devElemSel]) {
                id devElem = ((id (*)(id, SEL))objc_msgSend)(axElemCls, devElemSel);
                addRootElemUnique(devElem);
            }
            if (rootElems.count == 0 && [axElemCls respondsToSelector:byPidSel]) {
                id selfElem = ((id (*)(id, SEL, int))objc_msgSend)(axElemCls, byPidSel, [self currentProcessID]);
                addRootElemUnique(selfElem);
            }
        }

        // 3. 经 DaemonSession XPC 拉取 XCElementSnapshot（支持两阶段视口焦点深挖，彻底解决 TikTok 离屏预加载视频 Cell 导致的指数级超时）
        SEL reqSnapSel = NSSelectorFromString(@"requestSnapshotForElement:attributes:parameters:reply:");
        if (![session respondsToSelector:reqSnapSel]) {
            reqSnapSel = NSSelectorFromString(@"fetchSnapshotForElement:attributes:parameters:reply:");
        }
        if (![session respondsToSelector:reqSnapSel]) {
            reqSnapSel = NSSelectorFromString(@"snapshotForElement:attributes:parameters:reply:");
        }
        if (![session respondsToSelector:reqSnapSel]) {
            return @{ @"ok": @NO, @"unsupportedSelector": @YES, @"message": @"DaemonSession 不响应任何 snapshot reply selector" };
        }

        NSArray *attrs = [self cachedSnapshotAttributesForClient:[self sharedAXClient]];

        [self ensureAXCacheInitialized];
        NSMutableDictionary<NSString *, id> *localAXMap = [NSMutableDictionary dictionary];
        NSMutableArray<NSMutableDictionary<NSString *, id> *> *nodes = [NSMutableArray array];
        NSMutableArray<NSString *> *errors = [NSMutableArray array];

        NSInteger reqDepth = MAX(1, maxDepth);
        NSInteger reqNodes = MAX(10, maxNodes);
        NSInteger childCap = MAX(8, sActiveMaxChildrenLimit);

        id (^fetchSnap)(id, NSInteger, NSTimeInterval) = ^id(id targetElem, NSInteger depthParam, NSTimeInterval waitSec) {
            if (targetElem == nil) { return nil; }
            NSDictionary *reqParams = @{
                @"maxDepth": @(MAX(1, depthParam)),
                @"maxChildren": @(childCap)
            };
            dispatch_semaphore_t semSnap = dispatch_semaphore_create(0);
            __block id snapOut = nil;
            __block NSError *errOut = nil;
            void (^snapReply)(id _Nullable, NSError * _Nullable) = ^(id _Nullable snap, NSError * _Nullable err) {
                snapOut = snap;
                errOut = err;
                dispatch_semaphore_signal(semSnap);
            };
            ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(session, reqSnapSel, targetElem, attrs, reqParams, snapReply);
            long w = dispatch_semaphore_wait(semSnap, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitSec * NSEC_PER_SEC)));
            if (w != 0) {
                [errors addObject:[NSString stringWithFormat:@"snapshot(depth=%ld) 超时(>%.1fs)", (long)depthParam, waitSec]];
                return nil;
            }
            if (errOut != nil) {
                NSString *ed = errOut.localizedDescription ?: [errOut description];
                [errors addObject:ed];
                [self checkAndMarkAuthorizationLost:ed];
            }
            return snapOut;
        };

        const NSInteger kStage1BaseDepth = 18;
        SEL snapChildrenSel = NSSelectorFromString(@"children");
        NSSet<NSString *> *leafAtomicTypes = [NSSet setWithArray:@[
            @"StaticText", @"Image", @"Icon", @"ActivityIndicator",
            @"ProgressIndicator", @"PageIndicator", @"Switch", @"Slider", @"Key"
        ]];
        NSSet<NSString *> *focusContainerTypes = [NSSet setWithArray:@[
            @"Cell", @"CollectionView", @"Table", @"ScrollView", @"WebView"
        ]];

        for (id elem in rootElems) {
            NSInteger stage1Depth = MIN(reqDepth, kStage1BaseDepth);
            id snapResult = fetchSnap(elem, stage1Depth, 6.2);
            if (snapResult == nil && stage1Depth > 16) {
                // TikTok 首页 d=16 (TTKFeedTableViewService) 仅需 ~55ms，降级到 16 层可跳过离屏 Cell 瞬间拿到骨架容器
                stage1Depth = 16;
                snapResult = fetchSnap(elem, stage1Depth, 3.0);
            }
            if (snapResult == nil && stage1Depth > 12) {
                stage1Depth = 12;
                snapResult = fetchSnap(elem, stage1Depth, 2.2);
            }
            if (snapResult == nil) {
                continue;
            }

            [self collectSnapshot:snapResult
                        parentUid:@""
                            depth:0
                         maxDepth:stage1Depth
                         maxNodes:reqNodes
                      processName:@"DaemonSessionApp"
                        axMapInto:localAXMap
                             into:nodes];

            // 第二阶段：视口焦点容器二次深挖（剔除 y=-667 / y=+667 离屏预加载视频 Cell，仅对屏幕可视区内的容器穿透深层业务子树）
            if (reqDepth > stage1Depth && (NSInteger)nodes.count < reqNodes) {
                CGSize scrSz = [self currentActiveForegroundScreenSizePt];
                CGRect screenRect = CGRectMake(0.0, 0.0, MAX(280.0, scrSz.width), MAX(280.0, scrSz.height));
                CGFloat screenArea = screenRect.size.width * screenRect.size.height;

                NSInteger observedMaxDepth = 0;
                for (NSDictionary *nd in nodes) {
                    NSInteger d = [nd[@"depth"] integerValue];
                    if (d > observedMaxDepth) { observedMaxDepth = d; }
                }

                // 仅当 Stage 1 确实触及深度上限（如 TikTok 首页在 d=17 截断）时才触发屏内焦点深挖；浅页面 0 次额外 XPC
                if (observedMaxDepth >= stage1Depth - 1) {
                    NSMutableArray<NSDictionary *> *stage1Candidates = [NSMutableArray array];
                    for (NSMutableDictionary<NSString *, id> *nd in nodes) {
                        NSInteger d = [nd[@"depth"] integerValue];
                        if (d < observedMaxDepth - 1) { continue; }
                        NSArray *chArr = nd[@"childUids"];
                        if ([chArr isKindOfClass:[NSArray class]] && chArr.count > 0) { continue; }
                        NSString *t = [nd[@"type"] isKindOfClass:[NSString class]] ? nd[@"type"] : @"";
                        if ([leafAtomicTypes containsObject:t]) { continue; }
                        NSString *u = [nd[@"uid"] isKindOfClass:[NSString class]] ? nd[@"uid"] : @"";
                        if (u.length == 0 || localAXMap[u] == nil) { continue; }

                        CGRect nr = CGRectMake([nd[@"x"] doubleValue], [nd[@"y"] doubleValue], [nd[@"width"] doubleValue], [nd[@"height"] doubleValue]);
                        CGRect inter = CGRectIntersection(screenRect, nr);
                        if (CGRectIsNull(inter) || CGRectIsEmpty(inter) || inter.size.width < 40.0 || inter.size.height < 40.0) {
                            continue;
                        }
                        CGFloat interArea = inter.size.width * inter.size.height;
                        if (interArea < screenArea * 0.05) { continue; }

                        double score = (double)interArea * ([focusContainerTypes containsObject:t] ? 2.5 : 1.0);
                        [stage1Candidates addObject:@{ @"node": nd, @"score": @(score) }];
                    }

                    [stage1Candidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                        double sa = [a[@"score"] doubleValue];
                        double sb = [b[@"score"] doubleValue];
                        return (sa < sb) ? NSOrderedDescending : ((sa > sb) ? NSOrderedAscending : NSOrderedSame);
                    }];

                    NSUInteger maxDrill = MIN((NSUInteger)2, stage1Candidates.count);
                    for (NSUInteger ci = 0; ci < maxDrill; ci++) {
                        if ((NSInteger)nodes.count >= reqNodes || [[NSDate date] timeIntervalSinceDate:start] > 8.0) {
                            break;
                        }
                        NSMutableDictionary<NSString *, id> *cNode = stage1Candidates[ci][@"node"];
                        NSString *cUid = cNode[@"uid"];
                        NSInteger cDepth = [cNode[@"depth"] integerValue];
                        NSString *cProc = [cNode[@"process"] isKindOfClass:[NSString class]] ? cNode[@"process"] : @"DaemonSessionApp";
                        id cAxElem = localAXMap[cUid];
                        NSInteger fullRemain = MIN(12, reqDepth - cDepth);
                        if (fullRemain <= 0 || cAxElem == nil) { continue; }

                        NSUInteger beforeDrillIdx = nodes.count;
                        NSInteger usedStep = fullRemain;
                        BOOL usedFallbackHalf = NO;
                        // 首选对单个可见容器一次性穿透 12 层（总深度达 29 层，完整覆盖所有小图标、点赞/评论/收藏/分享/作者/文案）
                        id subSnap = fetchSnap(cAxElem, usedStep + 1, 4.5);
                        if (subSnap == nil && fullRemain > 5) {
                            // 极端复杂视图超时自适应拆半推进（5 层 + 5 层）
                            usedStep = 5;
                            usedFallbackHalf = YES;
                            subSnap = fetchSnap(cAxElem, usedStep + 1, 2.8);
                        }
                        if (subSnap != nil && [subSnap respondsToSelector:snapChildrenSel]) {
                            id rawChildren = ((id (*)(id, SEL))objc_msgSend)(subSnap, snapChildrenSel);
                            if ([rawChildren isKindOfClass:[NSArray class]]) {
                                NSMutableArray<NSString *> *cChildUids = cNode[@"childUids"];
                                NSInteger visited = 0;
                                for (id ch in (NSArray *)rawChildren) {
                                    if ((NSInteger)nodes.count >= reqNodes || visited >= childCap) { break; }
                                    visited++;
                                    NSString *chUid = [self collectSnapshot:ch
                                                                  parentUid:cUid
                                                                      depth:cDepth + 1
                                                                   maxDepth:cDepth + usedStep
                                                                   maxNodes:reqNodes
                                                                processName:cProc
                                                                  axMapInto:localAXMap
                                                                       into:nodes];
                                    if (chUid.length > 0) {
                                        [cChildUids addObject:chUid];
                                    }
                                }
                            }
                        }

                        // 若走了拆半降级且尚未达到请求深度，对屏内未展开的下半段容器再补抓 1 次
                        if (usedFallbackHalf && nodes.count > beforeDrillIdx && (cDepth + usedStep) < reqDepth && (NSInteger)nodes.count < reqNodes) {
                            NSInteger subMaxD = 0;
                            for (NSUInteger ni = beforeDrillIdx; ni < nodes.count; ni++) {
                                NSInteger d2 = [nodes[ni][@"depth"] integerValue];
                                if (d2 > subMaxD) { subMaxD = d2; }
                            }
                            if (subMaxD >= cDepth + usedStep - 1) {
                                NSInteger drilled2 = 0;
                                NSUInteger snapCount = nodes.count;
                                for (NSUInteger ni = beforeDrillIdx; ni < snapCount && drilled2 < 4; ni++) {
                                    if ((NSInteger)nodes.count >= reqNodes || [[NSDate date] timeIntervalSinceDate:start] > 5.5) { break; }
                                    NSMutableDictionary<NSString *, id> *nd2 = nodes[ni];
                                    NSInteger d2 = [nd2[@"depth"] integerValue];
                                    if (d2 < subMaxD - 1) { continue; }
                                    NSArray *ch2 = nd2[@"childUids"];
                                    if ([ch2 isKindOfClass:[NSArray class]] && ch2.count > 0) { continue; }
                                    NSString *t2 = [nd2[@"type"] isKindOfClass:[NSString class]] ? nd2[@"type"] : @"";
                                    if ([leafAtomicTypes containsObject:t2]) { continue; }
                                    NSString *u2 = [nd2[@"uid"] isKindOfClass:[NSString class]] ? nd2[@"uid"] : @"";
                                    id ax2 = (u2.length > 0) ? localAXMap[u2] : nil;
                                    if (ax2 == nil) { continue; }
                                    CGRect nr2 = CGRectMake([nd2[@"x"] doubleValue], [nd2[@"y"] doubleValue], [nd2[@"width"] doubleValue], [nd2[@"height"] doubleValue]);
                                    CGRect inter2 = CGRectIntersection(screenRect, nr2);
                                    if (CGRectIsNull(inter2) || CGRectIsEmpty(inter2) || inter2.size.width < 16.0 || inter2.size.height < 16.0) { continue; }
                                    NSInteger step2 = MIN(6, reqDepth - d2);
                                    if (step2 <= 0) { continue; }
                                    drilled2++;
                                    id subSnap2 = fetchSnap(ax2, step2 + 1, 1.5);
                                    if (subSnap2 != nil && [subSnap2 respondsToSelector:snapChildrenSel]) {
                                        id rawCh2 = ((id (*)(id, SEL))objc_msgSend)(subSnap2, snapChildrenSel);
                                        if ([rawCh2 isKindOfClass:[NSArray class]]) {
                                            NSMutableArray<NSString *> *cChildUids2 = nd2[@"childUids"];
                                            NSInteger vis2 = 0;
                                            for (id chItem in (NSArray *)rawCh2) {
                                                if ((NSInteger)nodes.count >= reqNodes || vis2 >= childCap) { break; }
                                                vis2++;
                                                NSString *chUid2 = [self collectSnapshot:chItem
                                                                               parentUid:u2
                                                                                   depth:d2 + 1
                                                                                maxDepth:d2 + step2
                                                                                maxNodes:reqNodes
                                                                             processName:cProc
                                                                               axMapInto:localAXMap
                                                                                    into:nodes];
                                                if (chUid2.length > 0) {
                                                    [cChildUids2 addObject:chUid2];
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if (nodes.count > 0) {
                NSMutableArray<NSString *> *orderedUIDs = [NSMutableArray arrayWithCapacity:nodes.count];
                NSString *firstNonSBProc = nil;
                for (NSDictionary *nd in nodes) {
                    NSString *u = nd[@"uid"];
                    if ([u isKindOfClass:[NSString class]] && u.length > 0) {
                        [orderedUIDs addObject:u];
                    }
                    if (firstNonSBProc == nil) {
                        NSString *p = nd[@"process"];
                        if ([p isKindOfClass:[NSString class]] && p.length > 0 && ![p isEqualToString:@"SpringBoard"]) {
                            firstNonSBProc = p;
                        }
                    }
                }
                [self mergeAXElementsIntoRingCache:localAXMap orderedUIDs:orderedUIDs foregroundProcess:firstNonSBProc];
                break;
            }
        }

        NSInteger costMs = (NSInteger)([[NSDate date] timeIntervalSinceDate:start] * 1000.0);
        return @{
            @"ok": @(nodes.count > 0),
            @"source": @"DaemonSessionXPC",
            @"costMs": @(costMs),
            @"rootCount": @(rootElems.count),
            @"nodeCount": @(nodes.count),
            @"errors": errors,
            @"nodes": nodes
        };
    } @catch (NSException *exception) {
        return @{
            @"ok": @NO,
            @"source": @"DaemonSessionXPC",
            @"message": [NSString stringWithFormat:@"DaemonSession 异常 %@: %@", exception.name, exception.reason ?: @""]
        };
    }
}

/// 生成节点唯一几何+语义去重签名（消除浅骨架与多点网格局部快照对同一控件的重复收录）
+ (NSString *)dedupSignatureForNodeDict:(NSDictionary<NSString *, id> *)nd {
    NSString *t = [nd[@"type"] isKindOfClass:[NSString class]] ? nd[@"type"] : @"";
    NSString *ident = [nd[@"identifier"] isKindOfClass:[NSString class]] ? nd[@"identifier"] : @"";
    NSString *lbl = [nd[@"label"] isKindOfClass:[NSString class]] ? nd[@"label"] : @"";
    NSString *ttl = [nd[@"title"] isKindOfClass:[NSString class]] ? nd[@"title"] : @"";
    NSString *val = [nd[@"value"] isKindOfClass:[NSString class]] ? nd[@"value"] : @"";
    long rx = llround([nd[@"x"] doubleValue]);
    long ry = llround([nd[@"y"] doubleValue]);
    long rw = llround([nd[@"width"] doubleValue]);
    long rh = llround([nd[@"height"] doubleValue]);
    return [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%ld,%ld,%ld,%ld", t, ident, lbl, ttl, val, rx, ry, rw, rh];
}

/// 判断节点矩形是否归属于目标查询范围（兼顾中心包含容差与 >=45% 面积交集，完美适配苹果 7 16:9 与 16 Pro Max 19.5:9 跨机型比例微偏）
+ (BOOL)nodeFrame:(CGRect)nr matchesTargetRegion:(CGRect)targetRect screenRect:(CGRect)screenRect {
    if (CGRectIsEmpty(nr) || nr.size.width <= 0.5 || nr.size.height <= 0.5) {
        return NO;
    }
    CGFloat screenArea = MAX(1.0, screenRect.size.width * screenRect.size.height);
    CGFloat nodeArea = nr.size.width * nr.size.height;
    CGFloat targetArea = MAX(1.0, targetRect.size.width * targetRect.size.height);
    // 剔除占满全屏 >=88% 且远大于目标范围的透明背景外框壳
    if (nodeArea >= screenArea * 0.88 && targetArea < screenArea * 0.82) {
        return NO;
    }
    CGRect tolRect = CGRectInset(targetRect, -5.0, -5.0);
    if (CGRectContainsRect(tolRect, nr)) {
        return YES;
    }
    CGPoint center = CGPointMake(CGRectGetMidX(nr), CGRectGetMidY(nr));
    if (CGRectContainsPoint(tolRect, center) && nodeArea <= targetArea * 2.6) {
        return YES;
    }
    CGRect inter = CGRectIntersection(tolRect, nr);
    if (!CGRectIsNull(inter) && !CGRectIsEmpty(inter)) {
        CGFloat interArea = inter.size.width * inter.size.height;
        if (interArea >= nodeArea * 0.45 && nodeArea <= targetArea * 2.6) {
            return YES;
        }
    }
    return NO;
}

+ (NSDictionary<NSString *, id> *)dumpNodesAtPoints:(NSArray<NSArray<NSNumber *> *> *)points
                                      maxLocalDepth:(NSInteger)maxLocalDepth {
    [self ensureAXCacheInitialized];
    if (![points isKindOfClass:[NSArray class]] || points.count == 0) {
        return @{ @"ok": @NO, @"nodeCount": @0, @"nodes": @[], @"pointHits": @[], @"message": @"坐标列表不能为空" };
    }
    [sXCTestDriverLock lock];
    @autoreleasepool {
    NSDate *start = [NSDate date];
    @try {
        [self configureFastEventSynthesisAndTimeouts];
        id session = [self sharedDaemonSession];
        if (session == nil) {
            return @{ @"ok": @NO, @"nodeCount": @0, @"nodes": @[], @"pointHits": @[], @"message": @"DaemonSession 尚未激活" };
        }
        if (!sAXSubsystemLoaded) {
            SEL loadAXSel = NSSelectorFromString(@"loadAccessibilityWithTimeout:reply:");
            if ([session respondsToSelector:loadAXSel]) {
                dispatch_semaphore_t semLoad = dispatch_semaphore_create(0);
                __block BOOL axOk = NO;
                ((void (*)(id, SEL, NSTimeInterval, id))objc_msgSend)(session, loadAXSel, 4.0, ^(BOOL loaded, NSError * _Nullable err) {
                    axOk = loaded || (err == nil);
                    dispatch_semaphore_signal(semLoad);
                });
                dispatch_semaphore_wait(semLoad, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)));
                if (axOk) { sAXSubsystemLoaded = YES; }
            }
        }

        SEL elemAtPtSel = NSSelectorFromString(@"requestElementAtPoint:reply:");
        SEL reqSnapSel = NSSelectorFromString(@"requestSnapshotForElement:attributes:parameters:reply:");
        if (![session respondsToSelector:reqSnapSel]) {
            reqSnapSel = NSSelectorFromString(@"fetchSnapshotForElement:attributes:parameters:reply:");
        }
        if (![session respondsToSelector:reqSnapSel]) {
            reqSnapSel = NSSelectorFromString(@"snapshotForElement:attributes:parameters:reply:");
        }
        if (![session respondsToSelector:elemAtPtSel] || ![session respondsToSelector:reqSnapSel]) {
            return @{ @"ok": @NO, @"nodeCount": @0, @"nodes": @[], @"pointHits": @[], @"message": @"DaemonSession 不支持坐标元素探针" };
        }

        CGSize scrSz = [self currentActiveForegroundScreenSizePt];
        CGFloat screenW = MAX(280.0, scrSz.width);
        CGFloat screenH = MAX(280.0, scrSz.height);
        CGFloat screenArea = screenW * screenH;
        NSArray *attrs = [self cachedSnapshotAttributesForClient:[self sharedAXClient]];
        NSInteger safeDepth = MAX(2, MIN(5, maxLocalDepth > 0 ? maxLocalDepth : 4));

        NSMutableDictionary<NSString *, id> *localAXMap = [NSMutableDictionary dictionary];
        NSMutableArray<NSMutableDictionary<NSString *, id> *> *nodes = [NSMutableArray array];
        NSMutableDictionary<NSString *, NSDictionary *> *nodeBySig = [NSMutableDictionary dictionary];
        NSMutableDictionary<id, NSArray<NSDictionary *> *> *subtreeByElem = [NSMutableDictionary dictionary];
        NSMutableArray<NSDictionary *> *pointHits = [NSMutableArray arrayWithCapacity:points.count];
        NSMutableArray<NSString *> *errors = [NSMutableArray array];

        NSUInteger maxPts = MIN((NSUInteger)36, points.count);
        for (NSUInteger i = 0; i < maxPts; i++) {
            NSArray<NSNumber *> *pair = points[i];
            if (![pair isKindOfClass:[NSArray class]] || pair.count < 2) { continue; }
            double rawX = [pair[0] doubleValue];
            double rawY = [pair[1] doubleValue];
            if (!isfinite(rawX) || !isfinite(rawY)) { continue; }

            // 自动识别 0~1 跨机型归一化比例坐标与逻辑 pt 坐标
            BOOL isNorm = (rawX >= 0.0 && rawX <= 1.0 && rawY >= 0.0 && rawY <= 1.0 && !(rawX == 0.0 && rawY == 0.0));
            CGFloat px = isNorm ? (CGFloat)(rawX * screenW) : (CGFloat)rawX;
            CGFloat py = isNorm ? (CGFloat)(rawY * screenH) : (CGFloat)rawY;
            px = MAX(1.0, MIN(screenW - 1.0, px));
            py = MAX(1.0, MIN(screenH - 1.0, py));

            dispatch_semaphore_t semPt = dispatch_semaphore_create(0);
            __block id hitElem = nil;
            __block NSError *ptErr = nil;
            ((void (*)(id, SEL, CGPoint, id))objc_msgSend)(session, elemAtPtSel, CGPointMake(px, py), ^(id _Nullable elem, NSError * _Nullable err) {
                hitElem = elem;
                ptErr = err;
                dispatch_semaphore_signal(semPt);
            });
            long wPt = dispatch_semaphore_wait(semPt, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)));
            if (wPt != 0 || hitElem == nil) {
                if (ptErr != nil) {
                    NSString *ed = ptErr.localizedDescription ?: [ptErr description];
                    [errors addObject:ed];
                    [self checkAndMarkAuthorizationLost:ed];
                }
                [pointHits addObject:@{
                    @"index": @(i),
                    @"x": @(round(px * 10.0) / 10.0),
                    @"y": @(round(py * 10.0) / 10.0),
                    @"hit": @NO,
                    @"nodeUid": @""
                }];
                continue;
            }

            NSArray<NSDictionary *> *elemNodes = subtreeByElem[hitElem];
            if (elemNodes == nil) {
                int elemPid = [self extractProcessIDFromObject:hitElem];
                NSString *procLabel = @"DaemonSessionApp";
                if (elemPid > 0) {
                    [sAXElementCacheLock lock];
                    NSString *knownBid = sPidToBundleIDMap[@(elemPid)];
                    [sAXElementCacheLock unlock];
                    if (knownBid.length > 0) { procLabel = knownBid; }
                }

                NSDictionary *reqParams = @{ @"maxDepth": @(safeDepth), @"maxChildren": @30 };
                dispatch_semaphore_t semSnap = dispatch_semaphore_create(0);
                __block id snapOut = nil;
                __block NSError *snapErr = nil;
                ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(session, reqSnapSel, hitElem, attrs, reqParams, ^(id _Nullable snap, NSError * _Nullable err) {
                    snapOut = snap;
                    snapErr = err;
                    dispatch_semaphore_signal(semSnap);
                });
                long wSnap = dispatch_semaphore_wait(semSnap, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.85 * NSEC_PER_SEC)));
                NSMutableArray<NSMutableDictionary<NSString *, id> *> *tempList = [NSMutableArray array];
                NSMutableDictionary<NSString *, id> *tempAX = [NSMutableDictionary dictionary];
                if (wSnap == 0 && snapOut != nil) {
                    [self collectSnapshot:snapOut
                                parentUid:@""
                                    depth:0
                                 maxDepth:safeDepth
                                 maxNodes:80
                              processName:procLabel
                                axMapInto:tempAX
                                     into:tempList];
                } else if (snapErr != nil) {
                    NSString *ed = snapErr.localizedDescription ?: [snapErr description];
                    [errors addObject:ed];
                    [self checkAndMarkAuthorizationLost:ed];
                }

                NSMutableArray<NSDictionary *> *mergedForElem = [NSMutableArray arrayWithCapacity:tempList.count];
                for (NSMutableDictionary<NSString *, id> *nd in tempList) {
                    NSString *sig = [self dedupSignatureForNodeDict:nd];
                    NSDictionary *existing = nodeBySig[sig];
                    if (existing != nil) {
                        [mergedForElem addObject:existing];
                    } else {
                        nd[@"childUids"] = [NSMutableArray array];
                        nd[@"parentUid"] = @"";
                        nodeBySig[sig] = nd;
                        [nodes addObject:nd];
                        NSString *u = nd[@"uid"];
                        if (u.length > 0 && tempAX[u] != nil) {
                            localAXMap[u] = tempAX[u];
                        }
                        [mergedForElem addObject:nd];
                    }
                }
                elemNodes = mergedForElem;
                if ([hitElem conformsToProtocol:@protocol(NSCopying)]) {
                    subtreeByElem[hitElem] = elemNodes;
                }
            }

            // 在命中的局部节点中挑选包住 (px, py) 的最佳语义控件（优先有 id/label/title/value 或非 Other 控件）
            NSDictionary *bestSem = nil;
            double bestSemArea = DBL_MAX;
            NSDictionary *bestAny = nil;
            double bestAnyArea = DBL_MAX;
            for (NSDictionary *nd in elemNodes) {
                CGRect nr = CGRectMake([nd[@"x"] doubleValue], [nd[@"y"] doubleValue], [nd[@"width"] doubleValue], [nd[@"height"] doubleValue]);
                if (CGRectIsEmpty(nr) || nr.size.width <= 0.5 || nr.size.height <= 0.5) { continue; }
                double area = nr.size.width * nr.size.height;
                if (area >= screenArea * 0.90 && elemNodes.count > 1) { continue; }
                CGRect hitBox = CGRectInset(nr, -4.0, -4.0);
                if (!CGRectContainsPoint(hitBox, CGPointMake(px, py)) && elemNodes.count > 1) { continue; }
                if (area <= bestAnyArea) {
                    bestAnyArea = area;
                    bestAny = nd;
                }
                NSString *t = [nd[@"type"] isKindOfClass:[NSString class]] ? nd[@"type"] : @"";
                NSString *ident = [nd[@"identifier"] isKindOfClass:[NSString class]] ? nd[@"identifier"] : @"";
                NSString *lbl = [nd[@"label"] isKindOfClass:[NSString class]] ? nd[@"label"] : @"";
                NSString *ttl = [nd[@"title"] isKindOfClass:[NSString class]] ? nd[@"title"] : @"";
                NSString *val = [nd[@"value"] isKindOfClass:[NSString class]] ? nd[@"value"] : @"";
                BOOL hasSem = (ident.length > 0 || lbl.length > 0 || ttl.length > 0 || val.length > 0 ||
                               (![t isEqualToString:@"Other"] && ![t isEqualToString:@"Application"] && ![t isEqualToString:@"Window"]));
                if (hasSem && area <= bestSemArea) {
                    bestSemArea = area;
                    bestSem = nd;
                }
            }
            NSDictionary *chosen = bestSem ?: (bestAny ?: elemNodes.firstObject);
            if (chosen != nil) {
                NSString *cUid = [chosen[@"uid"] isKindOfClass:[NSString class]] ? chosen[@"uid"] : @"";
                NSString *cType = [chosen[@"type"] isKindOfClass:[NSString class]] ? chosen[@"type"] : @"";
                NSString *cLbl = [chosen[@"label"] isKindOfClass:[NSString class]] ? chosen[@"label"] : @"";
                NSString *cTxt = [chosen[@"text"] isKindOfClass:[NSString class]] ? chosen[@"text"] : cLbl;
                NSString *cId = [chosen[@"identifier"] isKindOfClass:[NSString class]] ? chosen[@"identifier"] : @"";
                [pointHits addObject:@{
                    @"index": @(i),
                    @"x": @(round(px * 10.0) / 10.0),
                    @"y": @(round(py * 10.0) / 10.0),
                    @"hit": @YES,
                    @"matched": @YES,
                    @"nodeUid": cUid,
                    @"uid": cUid,
                    @"type": cType,
                    @"label": cLbl,
                    @"text": cTxt,
                    @"identifier": cId,
                    @"node": chosen
                }];
            } else {
                [pointHits addObject:@{
                    @"index": @(i),
                    @"x": @(round(px * 10.0) / 10.0),
                    @"y": @(round(py * 10.0) / 10.0),
                    @"hit": @NO,
                    @"matched": @NO,
                    @"nodeUid": @"",
                    @"uid": @""
                }];
            }
        }

        if (nodes.count > 0) {
            NSMutableArray<NSString *> *orderedUIDs = [NSMutableArray arrayWithCapacity:nodes.count];
            for (NSDictionary *nd in nodes) {
                NSString *u = nd[@"uid"];
                if ([u isKindOfClass:[NSString class]] && u.length > 0) {
                    [orderedUIDs addObject:u];
                }
            }
            [self mergeAXElementsIntoRingCache:localAXMap orderedUIDs:orderedUIDs foregroundProcess:nil];
        }

        NSInteger costMs = (NSInteger)([[NSDate date] timeIntervalSinceDate:start] * 1000.0);
        return @{
            @"ok": @(nodes.count > 0),
            @"source": @"DaemonSessionPointsXPC",
            @"costMs": @(costMs),
            @"nodeCount": @(nodes.count),
            @"pointHits": pointHits,
            @"errors": errors,
            @"nodes": nodes
        };
    } @catch (NSException *exception) {
        return @{
            @"ok": @NO,
            @"nodeCount": @0,
            @"nodes": @[],
            @"pointHits": @[],
            @"message": [NSString stringWithFormat:@"多坐标识节点异常 %@: %@", exception.name, exception.reason ?: @""]
        };
    } @finally {
        [sXCTestDriverLock unlock];
    }
    } // @autoreleasepool
}

+ (NSDictionary<NSString *, id> *)dumpNodesInRegionX:(double)rx
                                                   y:(double)ry
                                               width:(double)rw
                                              height:(double)rh
                                            maxNodes:(NSInteger)maxNodes {
    [self ensureAXCacheInitialized];
    [sXCTestDriverLock lock];
    @autoreleasepool {
    NSDate *start = [NSDate date];
    @try {
        [self configureFastEventSynthesisAndTimeouts];
        id session = [self sharedDaemonSession];
        if (session == nil) {
            return @{ @"ok": @NO, @"nodeCount": @0, @"nodes": @[], @"message": @"DaemonSession 尚未激活" };
        }
        if (!sAXSubsystemLoaded) {
            SEL loadAXSel = NSSelectorFromString(@"loadAccessibilityWithTimeout:reply:");
            if ([session respondsToSelector:loadAXSel]) {
                dispatch_semaphore_t semLoad = dispatch_semaphore_create(0);
                __block BOOL axOk = NO;
                ((void (*)(id, SEL, NSTimeInterval, id))objc_msgSend)(session, loadAXSel, 4.0, ^(BOOL loaded, NSError * _Nullable err) {
                    axOk = loaded || (err == nil);
                    dispatch_semaphore_signal(semLoad);
                });
                dispatch_semaphore_wait(semLoad, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)));
                if (axOk) { sAXSubsystemLoaded = YES; }
            }
        }

        SEL elemAtPtSel = NSSelectorFromString(@"requestElementAtPoint:reply:");
        SEL reqSnapSel = NSSelectorFromString(@"requestSnapshotForElement:attributes:parameters:reply:");
        if (![session respondsToSelector:reqSnapSel]) {
            reqSnapSel = NSSelectorFromString(@"fetchSnapshotForElement:attributes:parameters:reply:");
        }
        if (![session respondsToSelector:reqSnapSel]) {
            reqSnapSel = NSSelectorFromString(@"snapshotForElement:attributes:parameters:reply:");
        }
        if (![session respondsToSelector:elemAtPtSel] || ![session respondsToSelector:reqSnapSel]) {
            return @{ @"ok": @NO, @"nodeCount": @0, @"nodes": @[], @"message": @"DaemonSession 不支持区域探针" };
        }

        CGSize scrSz = [self currentActiveForegroundScreenSizePt];
        CGFloat screenW = MAX(280.0, scrSz.width);
        CGFloat screenH = MAX(280.0, scrSz.height);
        CGRect screenRect = CGRectMake(0.0, 0.0, screenW, screenH);
        CGFloat screenArea = screenW * screenH;

        // 自动识别 0~1 跨机型归一化比例范围与逻辑 pt 范围
        BOOL isNormalized = (rx >= 0.0 && ry >= 0.0 && rw > 0.0 && rh > 0.0 &&
                             rx <= 1.02 && ry <= 1.02 && rw <= 1.05 && rh <= 1.05 &&
                             (rx + rw) <= 1.15 && (ry + rh) <= 1.15);
        CGFloat xPt = isNormalized ? (CGFloat)(rx * screenW) : (CGFloat)rx;
        CGFloat yPt = isNormalized ? (CGFloat)(ry * screenH) : (CGFloat)ry;
        CGFloat wPt = isNormalized ? (CGFloat)(rw * screenW) : (CGFloat)rw;
        CGFloat hPt = isNormalized ? (CGFloat)(rh * screenH) : (CGFloat)rh;

        CGRect targetRect = CGRectIntersection(screenRect, CGRectMake(xPt, yPt, MAX(8.0, wPt), MAX(8.0, hPt)));
        if (CGRectIsNull(targetRect) || CGRectIsEmpty(targetRect)) {
            return @{ @"ok": @NO, @"nodeCount": @0, @"nodes": @[], @"message": @"指定区域超出屏幕有效范围" };
        }

        NSInteger nodeCap = MAX(20, MIN(600, maxNodes > 0 ? maxNodes : 260));
        NSArray *attrs = [self cachedSnapshotAttributesForClient:[self sharedAXClient]];
        NSMutableDictionary<NSString *, id> *localAXMap = [NSMutableDictionary dictionary];
        NSMutableArray<NSMutableDictionary<NSString *, id> *> *nodes = [NSMutableArray array];
        NSMutableSet<NSString *> *seenSignatures = [NSMutableSet set];
        NSMutableSet *visitedAXElems = [NSMutableSet set];
        NSMutableArray<NSString *> *errors = [NSMutableArray array];

        void (^harvestMatchingNodes)(NSArray<NSMutableDictionary<NSString *, id> *> *, NSDictionary<NSString *, id> *) =
            ^(NSArray<NSMutableDictionary<NSString *, id> *> *candidates, NSDictionary<NSString *, id> *candAXMap) {
            for (NSMutableDictionary<NSString *, id> *nd in candidates) {
                if ((NSInteger)nodes.count >= nodeCap) { break; }
                CGRect nr = CGRectMake([nd[@"x"] doubleValue], [nd[@"y"] doubleValue], [nd[@"width"] doubleValue], [nd[@"height"] doubleValue]);
                if (![self nodeFrame:nr matchesTargetRegion:targetRect screenRect:screenRect]) {
                    continue;
                }
                NSString *sig = [self dedupSignatureForNodeDict:nd];
                if ([seenSignatures containsObject:sig]) { continue; }
                [seenSignatures addObject:sig];
                nd[@"parentUid"] = @"";
                nd[@"childUids"] = [NSMutableArray array];
                [nodes addObject:nd];
                NSString *u = nd[@"uid"];
                if (u.length > 0 && candAXMap[u] != nil) {
                    localAXMap[u] = candAXMap[u];
                }
            }
        };

        // 1. 生成覆盖目标矩形的自适应高密度采样点（先取中心点再均匀铺开，步长 ~28-34pt，总点数 6~30 个）
        NSMutableArray<NSValue *> *gridPoints = [NSMutableArray array];
        CGPoint centerPt = CGPointMake(CGRectGetMidX(targetRect), CGRectGetMidY(targetRect));
        [gridPoints addObject:[NSValue valueWithCGPoint:centerPt]];

        NSInteger cols = MAX(2, MIN(5, (NSInteger)ceil(targetRect.size.width / 32.0) + 1));
        NSInteger rows = MAX(2, MIN(7, (NSInteger)ceil(targetRect.size.height / 34.0) + 1));
        while (cols * rows > 30 && rows > 3) { rows--; }
        CGFloat padX = MIN(10.0, targetRect.size.width * 0.14);
        CGFloat padY = MIN(10.0, targetRect.size.height * 0.12);
        CGFloat x0 = targetRect.origin.x + padX;
        CGFloat x1 = MAX(x0, CGRectGetMaxX(targetRect) - padX);
        CGFloat y0 = targetRect.origin.y + padY;
        CGFloat y1 = MAX(y0, CGRectGetMaxY(targetRect) - padY);

        for (NSInteger r = 0; r < rows; r++) {
            CGFloat py = (rows == 1) ? CGRectGetMidY(targetRect) : (y0 + (y1 - y0) * ((CGFloat)r / (CGFloat)(rows - 1)));
            py = MAX(1.0, MIN(screenH - 1.0, py));
            for (NSInteger c = 0; c < cols; c++) {
                CGFloat px = (cols == 1) ? CGRectGetMidX(targetRect) : (x0 + (x1 - x0) * ((CGFloat)c / (CGFloat)(cols - 1)));
                px = MAX(1.0, MIN(screenW - 1.0, px));
                [gridPoints addObject:[NSValue valueWithCGPoint:CGPointMake(px, py)]];
            }
        }

        int detectedAppPid = 0;
        for (NSValue *ptVal in gridPoints) {
            if ((NSInteger)nodes.count >= nodeCap || [[NSDate date] timeIntervalSinceDate:start] > 2.6) {
                break;
            }
            CGPoint pt = [ptVal CGPointValue];
            dispatch_semaphore_t semPt = dispatch_semaphore_create(0);
            __block id hitElem = nil;
            ((void (*)(id, SEL, CGPoint, id))objc_msgSend)(session, elemAtPtSel, pt, ^(id _Nullable elem, NSError * _Nullable err) {
                hitElem = elem;
                dispatch_semaphore_signal(semPt);
            });
            long wPt = dispatch_semaphore_wait(semPt, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)));
            if (wPt != 0 || hitElem == nil) { continue; }

            if ([visitedAXElems containsObject:hitElem]) {
                continue;
            }
            if ([hitElem conformsToProtocol:@protocol(NSCopying)]) {
                [visitedAXElems addObject:hitElem];
            }

            int elemPid = [self extractProcessIDFromObject:hitElem];
            if (detectedAppPid == 0 && elemPid > 0 && elemPid != [self currentProcessID]) {
                detectedAppPid = elemPid;
            }
            NSString *procLabel = @"DaemonSessionApp";
            if (elemPid > 0) {
                [sAXElementCacheLock lock];
                NSString *knownBid = sPidToBundleIDMap[@(elemPid)];
                [sAXElementCacheLock unlock];
                if (knownBid.length > 0) { procLabel = knownBid; }
            }

            // 对局部命中元素拉取 4 层微快照（仅数十毫秒，若打在全屏背景容器上第 1 次即标记去重不再重复发 XPC）
            NSDictionary *localParams = @{ @"maxDepth": @4, @"maxChildren": @32 };
            dispatch_semaphore_t semSnap = dispatch_semaphore_create(0);
            __block id snapOut = nil;
            __block NSError *snapErr = nil;
            ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(session, reqSnapSel, hitElem, attrs, localParams, ^(id _Nullable snap, NSError * _Nullable err) {
                snapOut = snap;
                snapErr = err;
                dispatch_semaphore_signal(semSnap);
            });
            long wSnap = dispatch_semaphore_wait(semSnap, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.75 * NSEC_PER_SEC)));
            if (wSnap == 0 && snapOut != nil) {
                NSMutableArray<NSMutableDictionary<NSString *, id> *> *tempNodes = [NSMutableArray array];
                NSMutableDictionary<NSString *, id> *tempAX = [NSMutableDictionary dictionary];
                [self collectSnapshot:snapOut
                            parentUid:@""
                                depth:0
                             maxDepth:4
                             maxNodes:90
                          processName:procLabel
                            axMapInto:tempAX
                                 into:tempNodes];
                // 若该命中元素自身不是全屏大背景，但下面可能还有第 5 层文字/数字且尚未触顶，过滤收录框内全部控件
                if (tempNodes.count > 0) {
                    NSDictionary *rootNd = tempNodes.firstObject;
                    double rootArea = [rootNd[@"width"] doubleValue] * [rootNd[@"height"] doubleValue];
                    if (rootArea < screenArea * 0.88) {
                        harvestMatchingNodes(tempNodes, tempAX);
                    } else {
                        // 即使命中大容器，也顺手收录其前 4 层里恰好落在目标框内的小按钮
                        harvestMatchingNodes(tempNodes, tempAX);
                    }
                }
            } else if (snapErr != nil) {
                NSString *ed = snapErr.localizedDescription ?: [snapErr description];
                [errors addObject:ed];
                [self checkAndMarkAuthorizationLost:ed];
            }
        }

        // 2. 补充 ~50ms 极速 15 层浅层布局快扫（补齐顶栏/底栏或未被网格点直接打中的静态文本标签，0.7s 短超时绝不卡死）
        if ((NSInteger)nodes.count < nodeCap && [[NSDate date] timeIntervalSinceDate:start] < 2.2) {
            int appPid = detectedAppPid;
            if (appPid <= 0) {
                [sAXElementCacheLock lock];
                appPid = sLastKnownForegroundPID;
                [sAXElementCacheLock unlock];
            }
            Class axElemCls = NSClassFromString(@"XCAccessibilityElement");
            SEL byPidSel = NSSelectorFromString(@"elementWithProcessIdentifier:");
            if (appPid > 0 && axElemCls != Nil && [axElemCls respondsToSelector:byPidSel]) {
                id appElem = ((id (*)(id, SEL, int))objc_msgSend)(axElemCls, byPidSel, appPid);
                if (appElem != nil) {
                    NSDictionary *shallowParams = @{ @"maxDepth": @15, @"maxChildren": @40 };
                    dispatch_semaphore_t semSh = dispatch_semaphore_create(0);
                    __block id shSnap = nil;
                    ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(session, reqSnapSel, appElem, attrs, shallowParams, ^(id _Nullable snap, NSError * _Nullable err) {
                        shSnap = snap;
                        dispatch_semaphore_signal(semSh);
                    });
                    long wSh = dispatch_semaphore_wait(semSh, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.70 * NSEC_PER_SEC)));
                    if (wSh == 0 && shSnap != nil) {
                        NSMutableArray<NSMutableDictionary<NSString *, id> *> *shNodes = [NSMutableArray array];
                        NSMutableDictionary<NSString *, id> *shAX = [NSMutableDictionary dictionary];
                        [self collectSnapshot:shSnap
                                    parentUid:@""
                                        depth:0
                                     maxDepth:15
                                     maxNodes:220
                                  processName:@"DaemonSessionApp"
                                    axMapInto:shAX
                                         into:shNodes];
                        harvestMatchingNodes(shNodes, shAX);
                    }
                }
            }
        }

        // 按阅读顺序 (y 优先 -> x 次之 -> 面积从大到小) 整理区域节点，方便在 Web 工作台直观浏览
        [nodes sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double ay = [a[@"y"] doubleValue], by = [b[@"y"] doubleValue];
            if (fabs(ay - by) > 6.0) { return (ay < by) ? NSOrderedAscending : NSOrderedDescending; }
            double ax = [a[@"x"] doubleValue], bx = [b[@"x"] doubleValue];
            if (fabs(ax - bx) > 6.0) { return (ax < bx) ? NSOrderedAscending : NSOrderedDescending; }
            double aa = [a[@"width"] doubleValue] * [a[@"height"] doubleValue];
            double ba = [b[@"width"] doubleValue] * [b[@"height"] doubleValue];
            return (aa > ba) ? NSOrderedAscending : ((aa < ba) ? NSOrderedDescending : NSOrderedSame);
        }];

        if (nodes.count > 0) {
            NSMutableArray<NSString *> *orderedUIDs = [NSMutableArray arrayWithCapacity:nodes.count];
            for (NSDictionary *nd in nodes) {
                NSString *u = nd[@"uid"];
                if ([u isKindOfClass:[NSString class]] && u.length > 0) {
                    [orderedUIDs addObject:u];
                }
            }
            [self mergeAXElementsIntoRingCache:localAXMap orderedUIDs:orderedUIDs foregroundProcess:nil];
        }

        NSInteger costMs = (NSInteger)([[NSDate date] timeIntervalSinceDate:start] * 1000.0);
        return @{
            @"ok": @(nodes.count > 0),
            @"source": @"DaemonSessionRegionXPC",
            @"costMs": @(costMs),
            @"region": @[
                @(round(targetRect.origin.x * 10.0) / 10.0),
                @(round(targetRect.origin.y * 10.0) / 10.0),
                @(round(targetRect.size.width * 10.0) / 10.0),
                @(round(targetRect.size.height * 10.0) / 10.0)
            ],
            @"sampledPoints": @(gridPoints.count),
            @"uniqueElements": @(visitedAXElems.count),
            @"nodeCount": @(nodes.count),
            @"errors": errors,
            @"nodes": nodes
        };
    } @catch (NSException *exception) {
        return @{
            @"ok": @NO,
            @"nodeCount": @0,
            @"nodes": @[],
            @"message": [NSString stringWithFormat:@"范围抓节点异常 %@: %@", exception.name, exception.reason ?: @""]
        };
    } @finally {
        [sXCTestDriverLock unlock];
    }
    } // @autoreleasepool
}

/// 统一派发 XCSynthesizedEventRecord：优先 record.synthesizeWithError:，失败则回退 XCUIDevice.eventSynthesizer 或 daemonSession.synthesizeEvent:completion:
+ (BOOL)dispatchSynthesizedRecord:(id)record
                 expectedDuration:(NSTimeInterval)expectedDuration
                         errorOut:(NSString * _Nonnull * _Nonnull)errorOut {
    [self ensureAXCacheInitialized];
    [sXCTestDriverLock lock];
    @try {
        // 确保每次派发手势前已关闭 iOS 15 默认 5.0 秒隐式确认等待
        [self configureFastEventSynthesisAndTimeouts];
        SEL synthSel = NSSelectorFromString(@"synthesizeWithError:");
        if ([record respondsToSelector:synthSel]) {
            NSError *err = nil;
            BOOL ok = ((BOOL (*)(id, SEL, NSError * __autoreleasing *))objc_msgSend)(record, synthSel, &err);
            if (ok) {
                *errorOut = @"";
                return YES;
            }
            *errorOut = err ? (err.localizedDescription ?: [err description]) : @"synthesizeWithError 返回 NO";
            // 仅在明确未实现/无授权瞬态以外不重复派发事件，避免一次点击被双发
            NSString *lowerErr = [*errorOut lowercaseString];
            BOOL safeToRetryAlt = ([lowerErr containsString:@"unrecognized selector"] ||
                                   [lowerErr containsString:@"not supported"] ||
                                   [lowerErr containsString:@"not implemented"] ||
                                   [lowerErr containsString:@"no event synthesizer"]);
            if (!safeToRetryAlt) {
                return NO;
            }
        }

        NSTimeInterval waitTimeout = MAX(5.0, expectedDuration + 4.0);
        SEL sessSynthSel = NSSelectorFromString(@"synthesizeEvent:completion:");

        // 回退路径 1：XCUIDevice.sharedDevice.eventSynthesizer (iOS 17-27)
        id dev = [self sharedXCUIDevice];
        SEL evSynthPropSel = NSSelectorFromString(@"eventSynthesizer");
        if (dev != nil && [dev respondsToSelector:evSynthPropSel]) {
            id evSynth = ((id (*)(id, SEL))objc_msgSend)(dev, evSynthPropSel);
            if (evSynth != nil && [evSynth respondsToSelector:sessSynthSel]) {
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block BOOL cbOk = NO;
                __block NSString *cbErr = @"";
                void (^completion)(BOOL, NSError * _Nullable) = ^(BOOL res, NSError * _Nullable err) {
                    cbOk = res && (err == nil);
                    cbErr = err ? (err.localizedDescription ?: [err description]) : @"";
                    dispatch_semaphore_signal(sem);
                };
                NSInteger argCnt = [self expectedCompletionBlockArgCountForTarget:evSynth selector:sessSynthSel];
                if (argCnt == 2) {
                    ((void (*)(id, SEL, id, id))objc_msgSend)(evSynth, sessSynthSel, record, completion);
                } else if (argCnt == 1) {
                    void (^completion1)(NSError * _Nullable) = ^(NSError * _Nullable err) {
                        cbOk = (err == nil);
                        cbErr = err ? (err.localizedDescription ?: [err description]) : @"";
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id, id))objc_msgSend)(evSynth, sessSynthSel, record, completion1);
                } else {
                    // 未知协议编码时仅读取单寄存器返回值，杜绝 ARM64 脏 x2 寄存器风险
                    void (^completionSafe)(uintptr_t) = ^(uintptr_t a1) {
                        cbOk = (a1 == 0 || a1 == 1);
                        cbErr = cbOk ? @"" : @"eventSynthesizer 返回非成功状态";
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id, id))objc_msgSend)(evSynth, sessSynthSel, record, completionSafe);
                }
                long evWait = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitTimeout * NSEC_PER_SEC)));
                if (evWait == 0) {
                    if (cbOk) {
                        *errorOut = @"";
                        return YES;
                    }
                    if (cbErr.length > 0) {
                        *errorOut = cbErr;
                        [self checkAndMarkAuthorizationLost:cbErr];
                    }
                } else {
                    // 超时直接返回，严禁穿透回退路径导致同一手势双发
                    *errorOut = @"eventSynthesizer synthesizeEvent:completion: 等待超时";
                    return NO;
                }
            }
        }

        // 回退路径 2：经由 XCTRunnerDaemonSession.synthesizeEvent:completion:（自适应参数签名）
        id session = [self sharedDaemonSession];
        if (session != nil && [session respondsToSelector:sessSynthSel]) {
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL callbackOk = NO;
            __block NSString *callbackErr = @"";
            NSInteger sArgCnt = [self expectedCompletionBlockArgCountForTarget:session selector:sessSynthSel];
            if (sArgCnt == 2) {
                void (^completion2)(BOOL, NSError * _Nullable) = ^(BOOL res, NSError * _Nullable err) {
                    callbackOk = res && (err == nil);
                    callbackErr = err ? (err.localizedDescription ?: [err description]) : @"";
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id))objc_msgSend)(session, sessSynthSel, record, completion2);
            } else if (sArgCnt == 1) {
                void (^completion1)(NSError * _Nullable) = ^(NSError * _Nullable err) {
                    callbackOk = (err == nil);
                    callbackErr = err ? (err.localizedDescription ?: [err description]) : @"";
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id))objc_msgSend)(session, sessSynthSel, record, completion1);
            } else {
                void (^completionSafe)(uintptr_t) = ^(uintptr_t a1) {
                    callbackOk = (a1 == 0 || a1 == 1);
                    callbackErr = callbackOk ? @"" : @"DaemonSession 返回非成功状态";
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id))objc_msgSend)(session, sessSynthSel, record, completionSafe);
            }
            long waitRes = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitTimeout * NSEC_PER_SEC)));
            if (waitRes == 0) {
                *errorOut = callbackErr;
                [self checkAndMarkAuthorizationLost:callbackErr];
                return callbackOk;
            }
            *errorOut = @"synthesizeEvent:completion: 等待超时";
        }
        return NO;
    } @finally {
        [sXCTestDriverLock unlock];
    }
}

+ (NSDictionary<NSString *, id> *)synthesizeTapAtX:(double)x
                                                 y:(double)y
                                        durationMs:(NSInteger)durationMs {
    @autoreleasepool {
    @try {
        Class pathCls = NSClassFromString(@"XCPointerEventPath");
        Class recCls = NSClassFromString(@"XCSynthesizedEventRecord");
        if (pathCls == Nil || recCls == Nil) {
            return @{ @"ok": @NO, @"message": @"XCPointerEventPath 或 XCSynthesizedEventRecord 未加载" };
        }

        SEL initTouchSel = NSSelectorFromString(@"initForTouchAtPoint:offset:");
        SEL liftSel = NSSelectorFromString(@"liftUpAtOffset:");
        SEL addPathSel = NSSelectorFromString(@"addPointerEventPath:");

        if (![pathCls instancesRespondToSelector:initTouchSel] ||
            ![pathCls instancesRespondToSelector:liftSel] ||
            ![recCls instancesRespondToSelector:addPathSel]) {
            return @{
                @"ok": @NO,
                @"message": @"触控合成类缺少预期 selector",
                @"pathMethods": [self inspectMethodsOfClassNamed:@"XCPointerEventPath"],
                @"recordMethods": [self inspectMethodsOfClassNamed:@"XCSynthesizedEventRecord"]
            };
        }

        CGPoint pt = CGPointMake((CGFloat)x, (CGFloat)y);
        NSTimeInterval holdSec = MAX(0.02, (double)durationMs / 1000.0);

        id path = ((id (*)(id, SEL, CGPoint, NSTimeInterval))objc_msgSend)([pathCls alloc], initTouchSel, pt, 0.0);
        ((void (*)(id, SEL, NSTimeInterval))objc_msgSend)(path, liftSel, holdSec);

        id record = nil;
        SEL initNameSel = NSSelectorFromString(@"initWithName:interfaceOrientation:");
        if ([recCls instancesRespondToSelector:initNameSel]) {
            record = ((id (*)(id, SEL, NSString *, NSInteger))objc_msgSend)(
                [recCls alloc], initNameSel, @"iAutoJS-Tap", [self currentCachedOrientation]
            );
        } else {
            record = [[recCls alloc] init];
        }
        ((void (*)(id, SEL, id))objc_msgSend)(record, addPathSel, path);

        NSString *errMsg = @"";
        BOOL ok = [self dispatchSynthesizedRecord:record expectedDuration:holdSec errorOut:&errMsg];
        return @{
            @"ok": @(ok),
            @"x": @(x),
            @"y": @(y),
            @"durationMs": @(durationMs),
            @"error": errMsg
        };
    } @catch (NSException *exception) {
        return @{
            @"ok": @NO,
            @"message": [NSString stringWithFormat:@"捕获异常 %@: %@", exception.name, exception.reason ?: @""]
        };
    }
    } // @autoreleasepool
}

+ (NSDictionary<NSString *, id> *)synthesizeSwipeFromX:(double)x1
                                                    y1:(double)y1
                                                   toX:(double)x2
                                                    y2:(double)y2
                                            durationMs:(NSInteger)durationMs {
    @autoreleasepool {
    @try {
        Class pathCls = NSClassFromString(@"XCPointerEventPath");
        Class recCls = NSClassFromString(@"XCSynthesizedEventRecord");
        if (pathCls == Nil || recCls == Nil) {
            return @{ @"ok": @NO, @"message": @"XCPointerEventPath 或 XCSynthesizedEventRecord 未加载" };
        }

        SEL initTouchSel = NSSelectorFromString(@"initForTouchAtPoint:offset:");
        SEL moveSel = NSSelectorFromString(@"moveToPoint:atOffset:");
        SEL liftSel = NSSelectorFromString(@"liftUpAtOffset:");
        SEL addPathSel = NSSelectorFromString(@"addPointerEventPath:");

        if (![pathCls instancesRespondToSelector:initTouchSel] ||
            ![pathCls instancesRespondToSelector:moveSel] ||
            ![pathCls instancesRespondToSelector:liftSel] ||
            ![recCls instancesRespondToSelector:addPathSel]) {
            return @{ @"ok": @NO, @"message": @"滑动合成缺少预期 selector" };
        }

        NSTimeInterval totalSec = MAX(0.08, (double)durationMs / 1000.0);
        NSInteger steps = 16;
        id path = ((id (*)(id, SEL, CGPoint, NSTimeInterval))objc_msgSend)(
            [pathCls alloc], initTouchSel, CGPointMake((CGFloat)x1, (CGFloat)y1), 0.0
        );
        // 计算轻微拟人二阶贝塞尔控制点（避免完全笔直的机械轨迹）
        double dx = x2 - x1;
        double dy = y2 - y1;
        double dist = hypot(dx, dy);
        double normalOffset = (dist > 30.0) ? (((arc4random_uniform(100) / 100.0) - 0.5) * MIN(18.0, dist * 0.06)) : 0.0;
        double nx = (dist > 1.0) ? (-dy / dist) : 0.0;
        double ny = (dist > 1.0) ? (dx / dist) : 0.0;
        double cx = (x1 + x2) * 0.5 + nx * normalOffset;
        double cy = (y1 + y2) * 0.5 + ny * normalOffset;

        for (NSInteger i = 1; i <= steps; i++) {
            double t = (double)i / (double)steps;
            double ease = t * t * (3.0 - 2.0 * t);
            double inv = 1.0 - ease;
            double bx = inv * inv * x1 + 2.0 * inv * ease * cx + ease * ease * x2;
            double by = inv * inv * y1 + 2.0 * inv * ease * cy + ease * ease * y2;
            CGPoint p = CGPointMake((CGFloat)bx, (CGFloat)by);
            ((void (*)(id, SEL, CGPoint, NSTimeInterval))objc_msgSend)(path, moveSel, p, totalSec * t);
        }
        ((void (*)(id, SEL, NSTimeInterval))objc_msgSend)(path, liftSel, totalSec + 0.02);

        id record = nil;
        SEL initNameSel = NSSelectorFromString(@"initWithName:interfaceOrientation:");
        if ([recCls instancesRespondToSelector:initNameSel]) {
            record = ((id (*)(id, SEL, NSString *, NSInteger))objc_msgSend)(
                [recCls alloc], initNameSel, @"iAutoJS-Swipe", [self currentCachedOrientation]
            );
        } else {
            record = [[recCls alloc] init];
        }
        ((void (*)(id, SEL, id))objc_msgSend)(record, addPathSel, path);

        NSString *errMsg = @"";
        BOOL ok = [self dispatchSynthesizedRecord:record expectedDuration:totalSec errorOut:&errMsg];
        return @{
            @"ok": @(ok),
            @"error": errMsg
        };
    } @catch (NSException *exception) {
        return @{
            @"ok": @NO,
            @"message": [NSString stringWithFormat:@"捕获异常 %@: %@", exception.name, exception.reason ?: @""]
        };
    }
    } // @autoreleasepool
}

+ (NSDictionary<NSString *, id> *)synthesizeSwipePathWithPoints:(NSArray<NSArray<NSNumber *> *> *)points
                                                     durationMs:(NSInteger)durationMs {
    if (points.count < 2) {
        return @{ @"ok": @NO, @"message": @"轨迹点数量至少需要 2 个" };
    }
    @autoreleasepool {
    @try {
        Class pathCls = NSClassFromString(@"XCPointerEventPath");
        Class recCls = NSClassFromString(@"XCSynthesizedEventRecord");
        if (pathCls == Nil || recCls == Nil) {
            return @{ @"ok": @NO, @"message": @"XCPointerEventPath 或 XCSynthesizedEventRecord 未加载" };
        }

        SEL initTouchSel = NSSelectorFromString(@"initForTouchAtPoint:offset:");
        SEL moveSel = NSSelectorFromString(@"moveToPoint:atOffset:");
        SEL liftSel = NSSelectorFromString(@"liftUpAtOffset:");
        SEL addPathSel = NSSelectorFromString(@"addPointerEventPath:");

        if (![pathCls instancesRespondToSelector:initTouchSel] ||
            ![pathCls instancesRespondToSelector:moveSel] ||
            ![pathCls instancesRespondToSelector:liftSel] ||
            ![recCls instancesRespondToSelector:addPathSel]) {
            return @{ @"ok": @NO, @"message": @"轨迹合成缺少预期 selector" };
        }

        NSMutableArray<NSValue *> *cgPoints = [NSMutableArray arrayWithCapacity:points.count];
        NSMutableArray<NSNumber *> *explicitPausesSec = [NSMutableArray arrayWithCapacity:points.count];
        for (NSArray<NSNumber *> *pair in points) {
            if ([pair isKindOfClass:[NSArray class]] && pair.count >= 2) {
                CGPoint p = CGPointMake((CGFloat)[pair[0] doubleValue], (CGFloat)[pair[1] doubleValue]);
                [cgPoints addObject:[NSValue valueWithCGPoint:p]];
                double pauseSec = (pair.count >= 3) ? MAX(0.0, [pair[2] doubleValue] / 1000.0) : 0.0;
                [explicitPausesSec addObject:@(pauseSec)];
            }
        }
        if (cgPoints.count < 2) {
            return @{ @"ok": @NO, @"message": @"有效坐标点不足 2 个" };
        }

        // 为相邻重合悬停点（如全面屏底部上滑悬停呼出多任务）赋予等效 110pt 的时间权重，确保产生 ~260ms 真实驻留而非 0ms
        NSMutableArray<NSNumber *> *segWeights = [NSMutableArray arrayWithCapacity:cgPoints.count];
        double totalWeight = 0.0;
        for (NSUInteger i = 1; i < cgPoints.count; i++) {
            CGPoint a = [cgPoints[i - 1] CGPointValue];
            CGPoint b = [cgPoints[i] CGPointValue];
            double dist = hypot(b.x - a.x, b.y - a.y);
            double w = (dist < 0.8) ? 110.0 : dist;
            [segWeights addObject:@(w)];
            totalWeight += w;
        }
        if (totalWeight < 1.0) { totalWeight = 1.0; }

        NSTimeInterval moveBudgetSec = MAX(0.10, (double)durationMs / 1000.0);
        CGPoint p0 = [cgPoints[0] CGPointValue];
        id path = ((id (*)(id, SEL, CGPoint, NSTimeInterval))objc_msgSend)([pathCls alloc], initTouchSel, p0, 0.0);

        NSTimeInterval lastOffset = 0.0;
        double accWeight = 0.0;
        NSTimeInterval extraPauseAccum = [explicitPausesSec[0] doubleValue];
        if (extraPauseAccum > 0.005) {
            lastOffset += extraPauseAccum;
            ((void (*)(id, SEL, CGPoint, NSTimeInterval))objc_msgSend)(path, moveSel, p0, lastOffset);
        }

        for (NSUInteger i = 1; i < cgPoints.count; i++) {
            CGPoint a = [cgPoints[i - 1] CGPointValue];
            CGPoint b = [cgPoints[i] CGPointValue];
            double segLen = hypot(b.x - a.x, b.y - a.y);
            double segW = [segWeights[i - 1] doubleValue];
            NSInteger subSteps = (segLen < 0.8) ? 5 : MAX(1, (NSInteger)ceil(segLen / 10.0));
            for (NSInteger s = 1; s <= subSteps; s++) {
                double ratio = (double)s / (double)subSteps;
                // 原地悬停段加入 0.15pt 亚像素微颤，维持 iOS HID 手势识别器的驻留判定且时间戳严格单调递增
                CGFloat jitter = (segLen < 0.8 && (s % 2 == 1)) ? 0.15 : 0.0;
                CGPoint interp = CGPointMake(a.x + (b.x - a.x) * (CGFloat)ratio + jitter, a.y + (b.y - a.y) * (CGFloat)ratio);
                double curW = accWeight + segW * ratio;
                NSTimeInterval t = extraPauseAccum + moveBudgetSec * (curW / totalWeight);
                if (t <= lastOffset + 0.006) {
                    t = lastOffset + 0.006;
                }
                lastOffset = t;
                ((void (*)(id, SEL, CGPoint, NSTimeInterval))objc_msgSend)(path, moveSel, interp, t);
            }
            accWeight += segW;
            double ptPause = [explicitPausesSec[i] doubleValue];
            if (ptPause > 0.005) {
                extraPauseAccum += ptPause;
                lastOffset += ptPause;
                ((void (*)(id, SEL, CGPoint, NSTimeInterval))objc_msgSend)(path, moveSel, b, lastOffset);
            }
        }
        NSTimeInterval liftAt = lastOffset + 0.03;
        ((void (*)(id, SEL, NSTimeInterval))objc_msgSend)(path, liftSel, liftAt);

        id record = nil;
        SEL initNameSel = NSSelectorFromString(@"initWithName:interfaceOrientation:");
        if ([recCls instancesRespondToSelector:initNameSel]) {
            record = ((id (*)(id, SEL, NSString *, NSInteger))objc_msgSend)(
                [recCls alloc], initNameSel, @"iAutoJS-SwipePath", [self currentCachedOrientation]
            );
        } else {
            record = [[recCls alloc] init];
        }
        ((void (*)(id, SEL, id))objc_msgSend)(record, addPathSel, path);

        NSString *errMsg = @"";
        BOOL ok = [self dispatchSynthesizedRecord:record expectedDuration:liftAt errorOut:&errMsg];
        return @{ @"ok": @(ok), @"points": @(cgPoints.count), @"error": errMsg };
    } @catch (NSException *exception) {
        return @{ @"ok": @NO, @"message": exception.reason ?: exception.name };
    }
    } // @autoreleasepool
}

+ (NSDictionary<NSString *, id> *)synthesizeMultiTouchPaths:(NSArray<NSArray<NSArray<NSNumber *> *> *> *)paths
                                                 durationMs:(NSInteger)durationMs {
    @autoreleasepool {
    @try {
        if (paths.count == 0) {
            return @{ @"ok": @NO, @"message": @"多指手势路径不能为空" };
        }
        Class pathCls = NSClassFromString(@"XCPointerEventPath");
        Class recCls = NSClassFromString(@"XCSynthesizedEventRecord");
        if (pathCls == Nil || recCls == Nil) {
            return @{ @"ok": @NO, @"message": @"XCPointerEventPath 或 XCSynthesizedEventRecord 未加载" };
        }
        SEL initTouchSel = NSSelectorFromString(@"initForTouchAtPoint:offset:");
        SEL moveSel = NSSelectorFromString(@"moveToPoint:atOffset:");
        SEL liftSel = NSSelectorFromString(@"liftUpAtOffset:");
        SEL addPathSel = NSSelectorFromString(@"addPointerEventPath:");
        if (![pathCls instancesRespondToSelector:initTouchSel] ||
            ![pathCls instancesRespondToSelector:moveSel] ||
            ![pathCls instancesRespondToSelector:liftSel] ||
            ![recCls instancesRespondToSelector:addPathSel]) {
            return @{ @"ok": @NO, @"message": @"多指合成缺少预期 selector" };
        }

        id record = nil;
        SEL initNameSel = NSSelectorFromString(@"initWithName:interfaceOrientation:");
        if ([recCls instancesRespondToSelector:initNameSel]) {
            record = ((id (*)(id, SEL, NSString *, NSInteger))objc_msgSend)(
                [recCls alloc], initNameSel, @"iAutoJS-MultiTouch", [self currentCachedOrientation]
            );
        } else {
            record = [[recCls alloc] init];
        }

        NSTimeInterval budgetSec = MAX(0.12, (double)durationMs / 1000.0);
        NSTimeInterval maxLift = budgetSec + 0.03;
        NSUInteger addedCount = 0;

        for (NSArray<NSArray<NSNumber *> *> *fingerPts in paths) {
            if (![fingerPts isKindOfClass:[NSArray class]] || fingerPts.count < 2) { continue; }
            if (addedCount >= 5) { break; }
            NSMutableArray<NSValue *> *cgPts = [NSMutableArray arrayWithCapacity:fingerPts.count];
            for (NSArray<NSNumber *> *pair in fingerPts) {
                if ([pair isKindOfClass:[NSArray class]] && pair.count >= 2) {
                    double px = [pair[0] doubleValue];
                    double py = [pair[1] doubleValue];
                    if (isfinite(px) && isfinite(py)) {
                        [cgPts addObject:[NSValue valueWithCGPoint:CGPointMake((CGFloat)px, (CGFloat)py)]];
                    }
                }
            }
            if (cgPts.count < 2) { continue; }
            CGPoint p0 = [cgPts[0] CGPointValue];
            id pObj = ((id (*)(id, SEL, CGPoint, NSTimeInterval))objc_msgSend)([pathCls alloc], initTouchSel, p0, 0.0);
            NSUInteger segCount = cgPts.count - 1;
            NSTimeInterval lastT = 0.0;
            for (NSUInteger i = 1; i <= segCount; i++) {
                CGPoint target = [cgPts[i] CGPointValue];
                NSTimeInterval t = budgetSec * ((double)i / (double)segCount);
                if (t <= lastT + 0.008) { t = lastT + 0.008; }
                lastT = t;
                ((void (*)(id, SEL, CGPoint, NSTimeInterval))objc_msgSend)(pObj, moveSel, target, t);
            }
            NSTimeInterval liftAt = lastT + 0.03;
            if (liftAt > maxLift) { maxLift = liftAt; }
            ((void (*)(id, SEL, NSTimeInterval))objc_msgSend)(pObj, liftSel, liftAt);
            ((void (*)(id, SEL, id))objc_msgSend)(record, addPathSel, pObj);
            addedCount++;
        }

        if (addedCount == 0) {
            return @{ @"ok": @NO, @"message": @"没有有效的手指轨迹" };
        }
        NSString *errMsg = @"";
        BOOL ok = [self dispatchSynthesizedRecord:record expectedDuration:maxLift errorOut:&errMsg];
        return @{ @"ok": @(ok), @"fingers": @(addedCount), @"error": errMsg };
    } @catch (NSException *exception) {
        return @{ @"ok": @NO, @"message": exception.reason ?: exception.name };
    }
    } // @autoreleasepool
}

+ (NSDictionary<NSString *, id> *)performSemanticClickWithNodeUID:(NSString *)nodeUID {
    [self ensureAXCacheInitialized];
    [sXCTestDriverLock lock];
    @autoreleasepool {
    @try {
        id axElem = nil;
        [sAXElementCacheLock lock];
        axElem = sRecentAXElementMap[nodeUID];
        [sAXElementCacheLock unlock];

        if (axElem == nil) {
            return @{ @"ok": @NO, @"message": @"未找到节点无障碍句柄（请重新查询最新节点后再调用 performClick）" };
        }

        // kAXPressAction 在 iOS AXRuntime 中对应整型动作码 2010
        const int kAXPressActionCode = 2010;
        // 1. 首选经 XCTRunnerDaemonSession 异步 XPC + 信号量触发语义点击（0% CPU 休眠等待，彻底避免后台线程 XCTWaiter RunLoop 忙等）
        id session = [self sharedDaemonSession];
        SEL sessPerformSel = NSSelectorFromString(@"performAccessibilityAction:onElement:value:reply:");
        if (session != nil && [session respondsToSelector:sessPerformSel]) {
            Method sm = class_getInstanceMethod([session class], sessPerformSel);
            char sArgType[32] = {0};
            if (sm != NULL) {
                method_getArgumentType(sm, 2, sArgType, sizeof(sArgType));
            }
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL replyOk = NO;
            __block NSString *replyErr = @"";
            void (^replyBlock)(NSError * _Nullable) = ^(NSError * _Nullable err) {
                replyOk = (err == nil);
                replyErr = err ? (err.localizedDescription ?: [err description]) : @"";
                dispatch_semaphore_signal(sem);
            };
            if (sArgType[0] == '@') {
                ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(session, sessPerformSel, @(kAXPressActionCode), axElem, nil, replyBlock);
            } else {
                ((void (*)(id, SEL, int, id, id, id))objc_msgSend)(session, sessPerformSel, kAXPressActionCode, axElem, nil, replyBlock);
            }
            long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)));
            if (waited == 0) {
                [self checkAndMarkAuthorizationLost:replyErr];
                if (replyOk) {
                    return @{ @"ok": @YES, @"nodeUID": nodeUID, @"via": @"DaemonSession" };
                }
            }
        }

        // 2. 仅在主线程兜底尝试 XCAXClient_iOS
        if ([NSThread isMainThread]) {
            id axClient = [self sharedAXClient];
            SEL performSel = NSSelectorFromString(@"performAction:onElement:value:error:");
            if (axClient != nil && [axClient respondsToSelector:performSel]) {
                Method m = class_getInstanceMethod([axClient class], performSel);
                char argType[32] = {0};
                if (m != NULL) {
                    method_getArgumentType(m, 2, argType, sizeof(argType));
                }
                NSError *err = nil;
                BOOL ok = NO;
                if (argType[0] == '@') {
                    ok = ((BOOL (*)(id, SEL, id, id, id, NSError * __autoreleasing *))objc_msgSend)(
                        axClient, performSel, @(kAXPressActionCode), axElem, nil, &err
                    );
                } else {
                    ok = ((BOOL (*)(id, SEL, int, id, id, NSError * __autoreleasing *))objc_msgSend)(
                        axClient, performSel, kAXPressActionCode, axElem, nil, &err
                    );
                }
                if (ok) {
                    return @{ @"ok": @YES, @"nodeUID": nodeUID, @"via": @"XCAXClient_iOS" };
                }
            }
        }

        return @{ @"ok": @NO, @"nodeUID": nodeUID, @"message": @"AXPress 语义点击未被目标控件接受" };
    } @catch (NSException *exception) {
        return @{ @"ok": @NO, @"message": exception.reason ?: exception.name };
    } @finally {
        [sXCTestDriverLock unlock];
    }
    } // @autoreleasepool
}

+ (NSDictionary<NSString *, id> *)synthesizeInputText:(NSString *)text {
    if (text.length == 0) {
        return @{ @"ok": @YES, @"length": @0 };
    }
    @autoreleasepool {
    @try {
        Class pathCls = NSClassFromString(@"XCPointerEventPath");
        Class recCls = NSClassFromString(@"XCSynthesizedEventRecord");
        if (pathCls == Nil || recCls == Nil) {
            return @{ @"ok": @NO, @"message": @"XCPointerEventPath 或 XCSynthesizedEventRecord 未加载" };
        }

        SEL initTextSel = NSSelectorFromString(@"initForTextInput");
        SEL typeText4Sel = NSSelectorFromString(@"typeText:atOffset:typingSpeed:shouldRedact:");
        SEL typeText3Sel = NSSelectorFromString(@"typeText:atOffset:typingSpeed:");
        SEL addPathSel = NSSelectorFromString(@"addPointerEventPath:");

        BOOL has4Arg = [pathCls instancesRespondToSelector:typeText4Sel];
        BOOL has3Arg = [pathCls instancesRespondToSelector:typeText3Sel];
        if (![pathCls instancesRespondToSelector:initTextSel] ||
            (!has4Arg && !has3Arg) ||
            ![recCls instancesRespondToSelector:addPathSel]) {
            return @{ @"ok": @NO, @"message": @"当前系统 XCPointerEventPath 不支持 typeText 合成" };
        }

        id path = ((id (*)(id, SEL))objc_msgSend)([pathCls alloc], initTextSel);
        if (has4Arg) {
            ((void (*)(id, SEL, id, double, NSUInteger, BOOL))objc_msgSend)(path, typeText4Sel, text, 0.0, 60, NO);
        } else {
            // 兼容早期 iOS 15.x (iPhone 6s Plus / 7) 3 参数方法签名
            ((void (*)(id, SEL, id, double, NSUInteger))objc_msgSend)(path, typeText3Sel, text, 0.0, 60);
        }

        id record = nil;
        SEL initNameSel = NSSelectorFromString(@"initWithName:interfaceOrientation:");
        if ([recCls instancesRespondToSelector:initNameSel]) {
            record = ((id (*)(id, SEL, NSString *, NSInteger))objc_msgSend)(
                [recCls alloc], initNameSel, @"iAutoJS-TypeText", [self currentCachedOrientation]
            );
        } else {
            record = [[recCls alloc] init];
        }
        ((void (*)(id, SEL, id))objc_msgSend)(record, addPathSel, path);

        NSString *errMsg = @"";
        NSTimeInterval estDur = MAX(0.5, (double)text.length / 32.0);
        BOOL ok = [self dispatchSynthesizedRecord:record expectedDuration:estDur errorOut:&errMsg];
        return @{
            @"ok": @(ok),
            @"length": @(text.length),
            @"error": errMsg
        };
    } @catch (NSException *exception) {
        return @{ @"ok": @NO, @"message": exception.reason ?: exception.name };
    }
    } // @autoreleasepool
}

/// 纯异步 DaemonSession XPC + dispatch_semaphore 截屏引擎（0% CPU 内核级休眠等待，彻底根治后台 GCD 线程调用 XCUIScreen.screenshot 触发的 XCTWaiter CFRunLoop 100% CPU 忙等与 cpu_resource_fatal 强杀！）
+ (nullable id)requestDaemonScreenshotXCTImageWithUTI:(NSString *)uti
                                              quality:(double)quality
                                              timeout:(NSTimeInterval)timeoutSec
                                             errorOut:(NSString * _Nullable * _Nullable)errorOut {
    id session = [self sharedDaemonSession];
    if (session == nil) {
        if (errorOut != NULL) { *errorOut = @"DaemonSession 未初始化（驱动未激活）"; }
        return nil;
    }

    static SEL sMainScreenSel = NULL, sDisplayIDSel = NULL;
    static SEL sInitUtiSel = NULL, sInitQualSel = NULL, sInitReqSel = NULL;
    static SEL sReqWithRequestSel = NULL, sLegacyReqSel = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sMainScreenSel = NSSelectorFromString(@"mainScreen");
        sDisplayIDSel = NSSelectorFromString(@"displayID");
        sInitUtiSel = NSSelectorFromString(@"initWithUniformTypeIdentifier:compressionQuality:");
        sInitQualSel = NSSelectorFromString(@"initWithImageQuality:");
        sInitReqSel = NSSelectorFromString(@"initWithScreenID:rect:encoding:");
        sReqWithRequestSel = NSSelectorFromString(@"requestScreenshotWithRequest:withReply:");
        sLegacyReqSel = NSSelectorFromString(@"requestScreenshotOfScreenWithID:withRect:uti:compressionQuality:withReply:");
    });

    long long screenID = 1;
    Class screenCls = NSClassFromString(@"XCUIScreen");
    if (screenCls != Nil && [screenCls respondsToSelector:sMainScreenSel]) {
        @try {
            id mainScr = ((id (*)(id, SEL))objc_msgSend)(screenCls, sMainScreenSel);
            if (mainScr != nil && [mainScr respondsToSelector:sDisplayIDSel]) {
                Method dm = class_getInstanceMethod([mainScr class], sDisplayIDSel);
                char retType[16] = {0};
                if (dm != NULL) { method_getReturnType(dm, retType, sizeof(retType)); }
                if (retType[0] == 'i' || retType[0] == 'I') {
                    unsigned int did32 = ((unsigned int (*)(id, SEL))objc_msgSend)(mainScr, sDisplayIDSel);
                    if (did32 > 0) { screenID = (long long)did32; }
                } else {
                    long long did64 = ((long long (*)(id, SEL))objc_msgSend)(mainScr, sDisplayIDSel);
                    if (did64 > 0) { screenID = did64; }
                }
            }
        } @catch (NSException *ignored) {}
    }

    double safeQ = MAX(0.1, MIN(1.0, quality));
    NSString *targetUTI = (uti.length > 0) ? uti : @"public.jpeg";
    NSTimeInterval waitLimit = MAX(0.8, timeoutSec);

    // 路径 1：现代 iOS 15 ~ 27 通用 XCTScreenshotRequest + requestScreenshotWithRequest:withReply:
    Class encCls = NSClassFromString(@"XCTImageEncoding");
    Class reqCls = NSClassFromString(@"XCTScreenshotRequest");
    if ([session respondsToSelector:sReqWithRequestSel] && encCls != Nil && reqCls != Nil &&
        [reqCls instancesRespondToSelector:sInitReqSel]) {
        id encoding = nil;
        if ([encCls instancesRespondToSelector:sInitUtiSel]) {
            encoding = ((id (*)(id, SEL, id, double))objc_msgSend)([encCls alloc], sInitUtiSel, targetUTI, safeQ);
        } else if ([encCls instancesRespondToSelector:sInitQualSel]) {
            NSInteger qEnum = ([targetUTI containsString:@"png"]) ? 0 : ((safeQ <= 0.45) ? 2 : 1);
            encoding = ((id (*)(id, SEL, NSInteger))objc_msgSend)([encCls alloc], sInitQualSel, qEnum);
        }
        if (encoding != nil) {
            Method rm = class_getInstanceMethod(reqCls, sInitReqSel);
            char idArgType[16] = {0};
            if (rm != NULL) { method_getArgumentType(rm, 2, idArgType, sizeof(idArgType)); }

            id reqObj = nil;
            if (idArgType[0] == 'i' || idArgType[0] == 'I') {
                reqObj = ((id (*)(id, SEL, unsigned int, CGRect, id))objc_msgSend)(
                    [reqCls alloc], sInitReqSel, (unsigned int)screenID, CGRectNull, encoding
                );
            } else {
                reqObj = ((id (*)(id, SEL, long long, CGRect, id))objc_msgSend)(
                    [reqCls alloc], sInitReqSel, screenID, CGRectNull, encoding
                );
            }
            if (reqObj != nil) {
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block id outImg = nil;
                __block NSError *outErr = nil;
                void (^replyBlock)(id _Nullable, NSError * _Nullable) = ^(id _Nullable xctImg, NSError * _Nullable err) {
                    outImg = xctImg;
                    outErr = err;
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id))objc_msgSend)(session, sReqWithRequestSel, reqObj, replyBlock);
                long w = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitLimit * NSEC_PER_SEC)));
                if (w != 0) {
                    if (errorOut != NULL) { *errorOut = [NSString stringWithFormat:@"异步截屏超时 (>%.1fs)", waitLimit]; }
                    return nil;
                }
                if (outErr != nil) {
                    NSString *ed = outErr.localizedDescription ?: [outErr description];
                    if (errorOut != NULL) { *errorOut = ed; }
                    [self checkAndMarkAuthorizationLost:ed];
                }
                if (outImg != nil) {
                    return outImg;
                }
            }
        }
    }

    // 路径 2：早期异步 selector requestScreenshotOfScreenWithID:withRect:uti:compressionQuality:withReply:
    if ([session respondsToSelector:sLegacyReqSel]) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block id legacyDataOrImg = nil;
        __block NSError *legacyErr = nil;
        void (^legacyReply)(id _Nullable, NSError * _Nullable) = ^(id _Nullable resObj, NSError * _Nullable err) {
            legacyDataOrImg = resObj;
            legacyErr = err;
            dispatch_semaphore_signal(sem);
        };
        ((void (*)(id, SEL, long long, CGRect, id, double, id))objc_msgSend)(
            session, sLegacyReqSel, screenID, CGRectNull, targetUTI, safeQ, legacyReply
        );
        long w = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitLimit * NSEC_PER_SEC)));
        if (w == 0) {
            if (legacyErr != nil) {
                NSString *ed = legacyErr.localizedDescription ?: [legacyErr description];
                if (errorOut != NULL) { *errorOut = ed; }
                [self checkAndMarkAuthorizationLost:ed];
            }
            if (legacyDataOrImg != nil) {
                return legacyDataOrImg;
            }
        } else if (errorOut != NULL) {
            *errorOut = @"legacy 异步截屏超时";
            return nil;
        }
    }

    return nil;
}

+ (nullable UIImage *)captureScreenshotImage {
    [self ensureAXCacheInitialized];
    // 使用独立截屏锁，彻底解除与节点树遍历/长手势派发的互相阻塞
    [sScreenshotLock lock];
    @autoreleasepool {
    @try {
        static SEL sPlatformImgSel = NULL, sDataSel = NULL;
        static dispatch_once_t imgOnce;
        dispatch_once(&imgOnce, ^{
            sPlatformImgSel = NSSelectorFromString(@"platformImage");
            sDataSel = NSSelectorFromString(@"data");
        });

        NSString *xpcErr = @"";
        id xctImg = [self requestDaemonScreenshotXCTImageWithUTI:@"public.jpeg"
                                                         quality:0.88
                                                         timeout:2.8
                                                        errorOut:&xpcErr];
        if (xctImg != nil) {
            if ([xctImg isKindOfClass:[UIImage class]]) {
                [self setLastScreenshotErrorMessage:@""];
                return (UIImage *)xctImg;
            }
            if ([xctImg isKindOfClass:[NSData class]] && [(NSData *)xctImg length] > 0) {
                UIImage *decoded = [UIImage imageWithData:(NSData *)xctImg];
                if (decoded != nil) {
                    [self setLastScreenshotErrorMessage:@""];
                    return decoded;
                }
            }
            if ([xctImg respondsToSelector:sPlatformImgSel]) {
                id pImg = ((id (*)(id, SEL))objc_msgSend)(xctImg, sPlatformImgSel);
                if ([pImg isKindOfClass:[UIImage class]]) {
                    [self setLastScreenshotErrorMessage:@""];
                    return (UIImage *)pImg;
                }
            }
            if ([xctImg respondsToSelector:sDataSel]) {
                id rawData = ((id (*)(id, SEL))objc_msgSend)(xctImg, sDataSel);
                if ([rawData isKindOfClass:[NSData class]] && [(NSData *)rawData length] > 0) {
                    UIImage *decoded = [UIImage imageWithData:(NSData *)rawData];
                    if (decoded != nil) {
                        [self setLastScreenshotErrorMessage:@""];
                        return decoded;
                    }
                }
            }
        }

        [self setLastScreenshotErrorMessage:(xpcErr.length > 0 ? xpcErr : @"截屏返回空（可能处于锁屏、息屏或系统授权失效状态）")];
        return nil;
    } @catch (NSException *exc) {
        NSString *reason = exc.reason ?: exc.name ?: @"未知截屏异常";
        [self setLastScreenshotErrorMessage:[NSString stringWithFormat:@"截屏异常: %@", reason]];
        [self checkAndMarkAuthorizationLost:reason];
        return nil;
    } @finally {
        [sScreenshotLock unlock];
    }
    } // @autoreleasepool
}

+ (nullable NSData *)captureScreenshotJPEGWithQuality:(double)quality
                                                error:(NSError * _Nullable * _Nullable)error {
    __block NSData *jpegOut = nil;
    __block NSError *errOut = nil;
    @autoreleasepool {
        CGFloat q = (CGFloat)MAX(0.1, MIN(1.0, quality));
        [self ensureAXCacheInitialized];
        [sScreenshotLock lock];
        NSString *xpcErr = @"";
        @try {
            static SEL sDataSel = NULL, sPlatformImgSel = NULL;
            static dispatch_once_t encOnce;
            dispatch_once(&encOnce, ^{
                sDataSel = NSSelectorFromString(@"data");
                sPlatformImgSel = NSSelectorFromString(@"platformImage");
            });

            id xctImg = [self requestDaemonScreenshotXCTImageWithUTI:@"public.jpeg"
                                                             quality:(double)q
                                                             timeout:2.8
                                                            errorOut:&xpcErr];
            if (xctImg != nil) {
                NSData *candidateData = nil;
                if ([xctImg isKindOfClass:[NSData class]]) {
                    candidateData = (NSData *)xctImg;
                } else if ([xctImg respondsToSelector:sDataSel]) {
                    id rawData = ((id (*)(id, SEL))objc_msgSend)(xctImg, sDataSel);
                    if ([rawData isKindOfClass:[NSData class]]) {
                        candidateData = (NSData *)rawData;
                    }
                }
                if (candidateData != nil && candidateData.length > 512) {
                    const unsigned char *b = (const unsigned char *)candidateData.bytes;
                    if (b != NULL && b[0] == 0xFF && b[1] == 0xD8) {
                        jpegOut = candidateData;
                        [self setLastScreenshotErrorMessage:@""];
                    } else {
                        UIImage *decoded = [UIImage imageWithData:candidateData];
                        if (decoded != nil) {
                            jpegOut = UIImageJPEGRepresentation(decoded, q);
                            if (jpegOut != nil) { [self setLastScreenshotErrorMessage:@""]; }
                        }
                    }
                }
                if (jpegOut == nil && [xctImg respondsToSelector:sPlatformImgSel]) {
                    id pImg = ((id (*)(id, SEL))objc_msgSend)(xctImg, sPlatformImgSel);
                    if ([pImg isKindOfClass:[UIImage class]]) {
                        jpegOut = UIImageJPEGRepresentation((UIImage *)pImg, q);
                        if (jpegOut != nil) { [self setLastScreenshotErrorMessage:@""]; }
                    }
                }
            }
        } @catch (NSException *exc) {
            xpcErr = exc.reason ?: exc.name ?: @"截屏异常";
            [self checkAndMarkAuthorizationLost:xpcErr];
            jpegOut = nil;
        } @finally {
            [sScreenshotLock unlock];
        }

        if (jpegOut == nil) {
            NSString *detail = xpcErr.length > 0 ? xpcErr : [self lastScreenshotErrorMessage];
            if (detail.length == 0) { detail = @"截屏失败（请确认手机已解锁且驱动已激活）"; }
            [self setLastScreenshotErrorMessage:detail];
            errOut = [NSError errorWithDomain:@"iAutoJS"
                                         code:503
                                     userInfo:@{ NSLocalizedDescriptionKey: detail }];
        }
    }
    if (jpegOut == nil && error != NULL && errOut != nil) {
        *error = errOut;
    }
    return jpegOut;
}

/// 从遵循的 ObjC 协议 Extended Type Encoding 中精确反射 completion block 的参数个数（1=(NSError*), 2=(BOOL, NSError*)），彻底杜绝跨签名读 ARM64 x2 脏寄存器
+ (NSInteger)expectedCompletionBlockArgCountForTarget:(nullable id)target selector:(SEL)sel {
    if (target == nil || sel == NULL) { return 0; }
    Class cur = [target class];
    while (cur != Nil) {
        unsigned int pCount = 0;
        Protocol * __unsafe_unretained *protos = class_copyProtocolList(cur, &pCount);
        if (protos != NULL) {
            for (unsigned int i = 0; i < pCount; i++) {
                for (int req = 0; req <= 1; req++) {
                    struct objc_method_description desc = protocol_getMethodDescription(protos[i], sel, req == 1, YES);
                    if (desc.types != NULL) {
                        const char *blkSig = strstr(desc.types, "@?<");
                        if (blkSig != NULL) {
                            const char *afterBlockSelf = strstr(blkSig + 3, "@?");
                            if (afterBlockSelf != NULL) {
                                char firstParam = afterBlockSelf[2];
                                free(protos);
                                if (firstParam == 'B' || firstParam == 'c') { return 2; }
                                if (firstParam == '@') { return 1; }
                            }
                        }
                    }
                }
            }
            free(protos);
        }
        cur = class_getSuperclass(cur);
    }
    return 0;
}

+ (void)invalidateForegroundInfoMicroCache {
    [self ensureAXCacheInitialized];
    [sAXElementCacheLock lock];
    sCachedForegroundInfo = nil;
    sCachedForegroundInfoTime = 0;
    [sAXElementCacheLock unlock];
}

+ (NSDictionary<NSString *, id> *)launchApplicationWithBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) {
        return @{ @"ok": @NO, @"message": @"bundleID 不能为空" };
    }
    [self ensureAXCacheInitialized];
    [self invalidateForegroundInfoMicroCache];
    [sXCTestDriverLock lock];
    @try {
        id session = [self sharedDaemonSession];
        SEL launchSel = NSSelectorFromString(@"launchApplicationWithPath:bundleID:arguments:environment:completion:");
        if (session != nil && [session respondsToSelector:launchSel]) {
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL ok = NO;
            __block NSString *errMsg = @"";
            NSInteger argCnt = [self expectedCompletionBlockArgCountForTarget:session selector:launchSel];
            if (argCnt == 2) {
                void (^completion2)(BOOL, NSError * _Nullable) = ^(BOOL launched, NSError * _Nullable err) {
                    ok = launched && (err == nil);
                    errMsg = err ? (err.localizedDescription ?: [err description]) : @"";
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id, id, id, id))objc_msgSend)(session, launchSel, nil, bundleID, @[], @{}, completion2);
            } else if (argCnt == 1) {
                void (^completion1)(NSError * _Nullable) = ^(NSError * _Nullable err) {
                    ok = (err == nil);
                    errMsg = err ? (err.localizedDescription ?: [err description]) : @"";
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id, id, id, id))objc_msgSend)(session, launchSel, nil, bundleID, @[], @{}, completion1);
            } else {
                void (^completionSafe)(uintptr_t) = ^(uintptr_t a1) {
                    ok = (a1 == 0 || a1 == 1);
                    errMsg = ok ? @"" : @"launchApplication 返回非成功状态";
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id, id, id, id))objc_msgSend)(session, launchSel, nil, bundleID, @[], @{}, completionSafe);
            }
            long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)));
            if (waited != 0) {
                return @{ @"ok": @NO, @"message": @"启动应用等待超时 (>8s)" };
            }
            if (ok) {
                [sAXElementCacheLock lock];
                sLastForegroundSummary = bundleID;
                sPendingLaunchedBundleID = bundleID;
                sPendingLaunchedTime = CFAbsoluteTimeGetCurrent();
                [sAXElementCacheLock unlock];
                [self recordKnownBundleID:bundleID forPID:0 appName:nil];
            } else {
                [self checkAndMarkAuthorizationLost:errMsg];
            }
            return @{ @"ok": @(ok), @"bundleID": bundleID, @"error": errMsg };
        }

        // 兜底：通过 LSApplicationWorkspace 安全启动（严禁在非 XCTestCase 进程实例化 XCUIApplication，否则 iOS 15 会触发 XCTKVOExpectation SIGABRT 闪退）
        Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
        SEL defWsSel = NSSelectorFromString(@"defaultWorkspace");
        SEL openAppSel = NSSelectorFromString(@"openApplicationWithBundleID:");
        if (wsCls != Nil && [wsCls respondsToSelector:defWsSel]) {
            id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, defWsSel);
            if (ws != nil && [ws respondsToSelector:openAppSel]) {
                BOOL lsOk = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, openAppSel, bundleID);
                if (lsOk) {
                    [sAXElementCacheLock lock];
                    sLastForegroundSummary = bundleID;
                    sPendingLaunchedBundleID = bundleID;
                    sPendingLaunchedTime = CFAbsoluteTimeGetCurrent();
                    [sAXElementCacheLock unlock];
                    [self recordKnownBundleID:bundleID forPID:0 appName:nil];
                    return @{ @"ok": @YES, @"bundleID": bundleID, @"via": @"LSApplicationWorkspace" };
                }
            }
        }

        return @{ @"ok": @NO, @"message": @"DaemonSession 未就绪或不支持 launchApplication" };
    } @catch (NSException *exception) {
        return @{ @"ok": @NO, @"message": exception.reason ?: exception.name };
    } @finally {
        [sXCTestDriverLock unlock];
    }
}

+ (NSDictionary<NSString *, id> *)terminateApplicationWithBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) {
        return @{ @"ok": @NO, @"message": @"bundleID 不能为空" };
    }
    [self ensureAXCacheInitialized];
    [self invalidateForegroundInfoMicroCache];
    int knownPid = [self latestKnownPIDForBundleID:bundleID];
    [sXCTestDriverLock lock];
    @try {
        id session = [self sharedDaemonSession];
        SEL sessTermSel = NSSelectorFromString(@"terminateApplicationWithBundleID:pid:completion:");
        if (session != nil && [session respondsToSelector:sessTermSel]) {
            NSArray<NSNumber *> *pidAttempts = (knownPid > 0) ? @[ @(knownPid), @0 ] : @[ @0 ];
            NSString *lastErrMsg = @"";
            for (NSNumber *pidNum in pidAttempts) {
                int targetPid = [pidNum intValue];
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block BOOL ok = NO;
                __block NSString *errStr = @"";
                NSInteger argCnt = [self expectedCompletionBlockArgCountForTarget:session selector:sessTermSel];
                if (argCnt == 2) {
                    void (^completion2)(BOOL, NSError * _Nullable) = ^(BOOL terminated, NSError * _Nullable err) {
                        ok = terminated && (err == nil);
                        errStr = err ? (err.localizedDescription ?: [err description]) : @"";
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id, int, id))objc_msgSend)(session, sessTermSel, bundleID, targetPid, completion2);
                } else if (argCnt == 1) {
                    void (^completion1)(NSError * _Nullable) = ^(NSError * _Nullable err) {
                        ok = (err == nil);
                        errStr = err ? (err.localizedDescription ?: [err description]) : @"";
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id, int, id))objc_msgSend)(session, sessTermSel, bundleID, targetPid, completion1);
                } else {
                    void (^completionSafe)(uintptr_t) = ^(uintptr_t a1) {
                        ok = (a1 == 0 || a1 == 1);
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id, int, id))objc_msgSend)(session, sessTermSel, bundleID, targetPid, completionSafe);
                }
                long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)));
                lastErrMsg = errStr;
                if (waited == 0) {
                    NSString *lowerErr = [errStr lowercaseString];
                    BOOL alreadyStopped = ([lowerErr containsString:@"not running"] ||
                                           [lowerErr containsString:@"no running"] ||
                                           [lowerErr containsString:@"not found"] ||
                                           [lowerErr containsString:@"does not exist"]);
                    if (ok || alreadyStopped) {
                        if (knownPid > 0) {
                            [sAXElementCacheLock lock];
                            [sPidToBundleIDMap removeObjectForKey:@(knownPid)];
                            [sPidToAppNameMap removeObjectForKey:@(knownPid)];
                            [sAXElementCacheLock unlock];
                        }
                        return @{
                            @"ok": @YES,
                            @"bundleID": bundleID,
                            @"alreadyStopped": @(alreadyStopped && !ok),
                            @"via": @"DaemonSession"
                        };
                    }
                }
            }
            return @{
                @"ok": @NO,
                @"bundleID": bundleID,
                @"message": lastErrMsg.length > 0 ? lastErrMsg : @"终止应用未成功（应用可能本来未在运行）"
            };
        }

        return @{ @"ok": @NO, @"bundleID": bundleID, @"message": @"DaemonSession 未就绪或不支持 terminateApplication" };
    } @catch (NSException *exception) {
        return @{ @"ok": @NO, @"message": exception.reason ?: exception.name };
    } @finally {
        [sXCTestDriverLock unlock];
    }
}

+ (NSDictionary<NSString *, id> *)openURLString:(NSString *)urlString {
    if (urlString.length == 0) {
        return @{ @"ok": @NO, @"message": @"URL 不能为空" };
    }
    NSURL *url = [NSURL URLWithString:urlString];
    if (url == nil) {
        // 兼容 iOS 15-16 对含中文或空格 URL 未自动百分号编码
        NSString *encoded = [urlString stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        if (encoded.length > 0) {
            url = [NSURL URLWithString:encoded];
        }
    }
    if (url == nil) {
        return @{ @"ok": @NO, @"message": @"URL 格式无效" };
    }
    [self ensureAXCacheInitialized];
    [self invalidateForegroundInfoMicroCache];
    [sXCTestDriverLock lock];
    __block BOOL lockHeld = YES;
    @try {
        id session = [self sharedDaemonSession];
        SEL openSel = NSSelectorFromString(@"openDefaultApplicationForURL:completion:");
        if (session != nil && [session respondsToSelector:openSel]) {
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL ok = NO;
            NSInteger argCnt = [self expectedCompletionBlockArgCountForTarget:session selector:openSel];
            if (argCnt == 2) {
                void (^completion2)(BOOL, NSError * _Nullable) = ^(BOOL opened, NSError * _Nullable err) {
                    ok = opened && (err == nil);
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id))objc_msgSend)(session, openSel, url, completion2);
            } else if (argCnt == 1) {
                void (^completion1)(NSError * _Nullable) = ^(NSError * _Nullable err) {
                    ok = (err == nil);
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id))objc_msgSend)(session, openSel, url, completion1);
            } else {
                // 未知签名时同时兼容 (NSError * == nil) 与 (BOOL == YES)，防止把成功误判失败导致重复拉起三次
                void (^completionSafe)(uintptr_t) = ^(uintptr_t a1) {
                    ok = (a1 == 0 || a1 == 1);
                    dispatch_semaphore_signal(sem);
                };
                ((void (*)(id, SEL, id, id))objc_msgSend)(session, openSel, url, completionSafe);
            }
            long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)));
            if (waited == 0 && ok) {
                return @{ @"ok": @YES, @"url": urlString, @"via": @"DaemonSession" };
            }
        }

        // 2. 尝试 LSApplicationWorkspace 后台直跳 DeepLink（无需当前 App 处于前台）
        Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
        SEL defWsSel = NSSelectorFromString(@"defaultWorkspace");
        SEL lsOpenSel = NSSelectorFromString(@"openURL:");
        if (wsCls != Nil && [wsCls respondsToSelector:defWsSel]) {
            id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, defWsSel);
            if (ws != nil && [ws respondsToSelector:lsOpenSel]) {
                BOOL lsOk = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, lsOpenSel, url);
                if (lsOk) {
                    return @{ @"ok": @YES, @"url": urlString, @"via": @"LSApplicationWorkspace" };
                }
            }
        }

        // 3. 兜底走 UIApplication.openURL（先释放驱动锁再处理主线程，消除主线程自死锁风险）
        [sXCTestDriverLock unlock];
        lockHeld = NO;
        __block BOOL uiOpened = NO;
        if ([NSThread isMainThread]) {
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
            uiOpened = YES;
        } else {
            dispatch_semaphore_t uiSem = dispatch_semaphore_create(0);
            dispatch_async(dispatch_get_main_queue(), ^{
                [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
                    uiOpened = success;
                    dispatch_semaphore_signal(uiSem);
                }];
            });
            dispatch_semaphore_wait(uiSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)));
        }
        [sXCTestDriverLock lock];
        lockHeld = YES;
        return @{ @"ok": @(uiOpened), @"url": urlString, @"via": @"UIApplication" };
    } @catch (NSException *exception) {
        return @{ @"ok": @NO, @"message": exception.reason ?: exception.name };
    } @finally {
        if (lockHeld) {
            [sXCTestDriverLock unlock];
        }
    }
}

+ (NSString *)mapAppLabelToKnownBundleID:(NSString *)label {
    if (label.length == 0) { return @""; }
    static NSDictionary<NSString *, NSString *> *sKnownApps = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sKnownApps = @{
            @"tiktok": @"com.zhiliaoapp.musically",
            @"tiktok studio": @"com.zhiliaoapp.musically.creator",
            @"shadowrocket": @"com.liguangming.Shadowrocket",
            @"小火箭": @"com.liguangming.Shadowrocket",
            @"quantumult x": @"com.crossutility.quantumult-x",
            @"stash": @"ws.stash.app.mac",
            @"loon": @"com.ruikq.decar",
            @"sing-box": @"io.nekohasekai.sfavt",
            @"v2box": @"dev.hexasoftware.v2box",
            @"streisand": @"io.streisand.app",
            @"karing": @"com.nebula.karing",
            @"settings": @"com.apple.Preferences",
            @"设置": @"com.apple.Preferences",
            @"การตั้งค่า": @"com.apple.Preferences",
            @"safari": @"com.apple.mobilesafari",
            @"safari浏览器": @"com.apple.mobilesafari",
            @"photos": @"com.apple.mobileslideshow",
            @"照片": @"com.apple.mobileslideshow",
            @"รูปภาพ": @"com.apple.mobileslideshow",
            @"app store": @"com.apple.AppStore",
            @"testflight": @"com.apple.TestFlight",
            @"camera": @"com.apple.camera",
            @"相机": @"com.apple.camera",
            @"กล้อง": @"com.apple.camera",
            @"files": @"com.apple.DocumentsApp",
            @"文件": @"com.apple.DocumentsApp",
            @"shortcuts": @"com.apple.shortcuts",
            @"快捷指令": @"com.apple.shortcuts",
            @"instagram": @"com.burbn.instagram",
            @"threads": @"com.burbn.barcelona",
            @"youtube": @"com.google.ios.youtube",
            @"facebook": @"com.facebook.Facebook",
            @"whatsapp": @"net.whatsapp.WhatsApp",
            @"telegram": @"ph.telegra.Telegraph",
            @"x": @"com.atebits.Tweetie2",
            @"twitter": @"com.atebits.Tweetie2",
            @"snapchat": @"com.toyopagroup.picaboo",
            @"discord": @"com.hammerandchisel.discord",
            @"line": @"jp.naver.line",
            @"gmail": @"com.google.Gmail",
            @"chrome": @"com.google.chrome.ios",
            @"capcut": @"com.lemon.lvoverseas",
            @"lemon8": @"com.bd.nproject",
            @"springboard": @"com.apple.springboard",
            @"主屏幕": @"com.apple.springboard"
        };
    });
    if ([label containsString:@"."] && ![label containsString:@" "]) {
        return label;
    }
    NSString *hit = sKnownApps[[[label stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString]];
    // 若手机仅安装了亚太版 TikTok (Trill) 而未装全球版 (musically)，自动精准归属到 Trill
    if ([hit isEqualToString:@"com.zhiliaoapp.musically"]) {
        [self ensureAXCacheInitialized];
        [sAXElementCacheLock lock];
        BOOL trillKnown = [sKnownInstalledBundleIDs containsObject:@"com.ss.iphone.ugc.trill"] &&
                          ![sKnownInstalledBundleIDs containsObject:@"com.zhiliaoapp.musically"];
        [sAXElementCacheLock unlock];
        if (trillKnown) {
            return @"com.ss.iphone.ugc.Trill";
        }
    }
    return hit ?: @"";
}

+ (NSDictionary<NSString *, id> *)foregroundApplicationInfo {
    @autoreleasepool {
    [self ensureAXCacheInitialized];
    NSString *selfBid = [[NSBundle mainBundle] bundleIdentifier] ?: @"com.iautojs.runner";

    // 1. 宿主 App 自身处于前台活跃态时 0ms 直接返回，零 XPC 开销
    if (sIsHostAppForegroundActive) {
        NSDictionary *selfInfo = @{ @"bundleId": selfBid, @"name": @"iAutoJS", @"pid": @([self currentProcessID]) };
        [sAXElementCacheLock lock];
        sCachedForegroundInfo = selfInfo;
        sCachedForegroundInfoTime = CFAbsoluteTimeGetCurrent();
        [sAXElementCacheLock unlock];
        return selfInfo;
    }

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [sAXElementCacheLock lock];
    NSDictionary<NSString *, id> *recentInfo = (sCachedForegroundInfo != nil && (now - sCachedForegroundInfoTime) < 0.65) ? sCachedForegroundInfo : nil;
    [sAXElementCacheLock unlock];
    if (recentInfo != nil) {
        return recentInfo;
    }

    // 2. 纯异步无锁 DaemonSession 点选 + PID 规范符反查（严禁调用同步 XCAXClient_iOS.activeApplications 引发后台 GCD 线程 100% CPU 忙等，且不争抢 sXCTestDriverLock 绝不阻塞 /api/nodes！）
    @try {
        id session = [self sharedDaemonSession];
        SEL elemAtPtSel = NSSelectorFromString(@"requestElementAtPoint:reply:");
        if (session != nil && [session respondsToSelector:elemAtPtSel]) {
            CGSize screenSize = [self currentCachedScreenSizePt];
            CGPoint probePt = CGPointMake(MAX(320.0, screenSize.width) * 0.50, MAX(480.0, screenSize.height) * 0.50);
            dispatch_semaphore_t semPt = dispatch_semaphore_create(0);
            __block id hitElem = nil;
            void (^ptReply)(id _Nullable, NSError * _Nullable) = ^(id _Nullable elem, NSError * _Nullable err) {
                hitElem = elem;
                dispatch_semaphore_signal(semPt);
            };
            ((void (*)(id, SEL, CGPoint, id))objc_msgSend)(session, elemAtPtSel, probePt, ptReply);
            long wPt = dispatch_semaphore_wait(semPt, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)));

            if (wPt == 0 && hitElem != nil) {
                int pid = [self extractProcessIDFromObject:hitElem];
                if (pid == [self currentProcessID]) {
                    NSDictionary *selfInfo = @{ @"bundleId": selfBid, @"name": @"iAutoJS", @"pid": @(pid) };
                    [sAXElementCacheLock lock];
                    sCachedForegroundInfo = selfInfo;
                    sCachedForegroundInfoTime = CFAbsoluteTimeGetCurrent();
                    [sAXElementCacheLock unlock];
                    return selfInfo;
                }

                // A. 命中 sPidToBundleIDMap 内存缓存时 0.01ms 直接返回
                if (pid > 0) {
                    [sAXElementCacheLock lock];
                    NSString *cachedPidBid = sPidToBundleIDMap[@(pid)];
                    NSString *cachedPidName = sPidToAppNameMap[@(pid)];
                    [sAXElementCacheLock unlock];
                    if (cachedPidBid.length > 0 && [cachedPidBid containsString:@"."]) {
                        if (![cachedPidBid isEqualToString:@"com.apple.springboard"]) {
                            [sAXElementCacheLock lock];
                            sLastKnownForegroundPID = pid;
                            [sAXElementCacheLock unlock];
                        }
                        NSDictionary *fastInfo = @{
                            @"bundleId": cachedPidBid,
                            @"name": (cachedPidName.length > 0) ? cachedPidName : cachedPidBid,
                            @"pid": @(pid)
                        };
                        [sAXElementCacheLock lock];
                        sCachedForegroundInfo = fastInfo;
                        sCachedForegroundInfoTime = CFAbsoluteTimeGetCurrent();
                        sLastForegroundSummary = cachedPidBid;
                        [sAXElementCacheLock unlock];
                        return fastInfo;
                    }
                }

                NSString *foundBid = @"";
                NSString *foundLabel = @"";

                // B. 优先走 DaemonSession 原生异步 requestApplicationSpecifierForPID:reply: 精确反查任意未知 App 包名
                SEL specSel = NSSelectorFromString(@"requestApplicationSpecifierForPID:reply:");
                if (pid > 0 && [session respondsToSelector:specSel]) {
                    dispatch_semaphore_t semSpec = dispatch_semaphore_create(0);
                    __block id specObj = nil;
                    void (^specReply)(id _Nullable, NSError * _Nullable) = ^(id _Nullable spec, NSError * _Nullable err) {
                        specObj = spec;
                        dispatch_semaphore_signal(semSpec);
                    };
                    ((void (*)(id, SEL, int, id))objc_msgSend)(session, specSel, pid, specReply);
                    long wSpec = dispatch_semaphore_wait(semSpec, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)));
                    if (wSpec == 0 && specObj != nil) {
                        for (NSString *prop in @[@"bundleID", @"bundleIdentifier"]) {
                            SEL pSel = NSSelectorFromString(prop);
                            if ([specObj respondsToSelector:pSel]) {
                                id val = ((id (*)(id, SEL))objc_msgSend)(specObj, pSel);
                                if ([val isKindOfClass:[NSString class]] && [(NSString *)val length] > 0) {
                                    foundBid = (NSString *)val;
                                    break;
                                }
                            }
                        }
                    }
                }

                // C. 若未获取到 specifier，经异步 requestSnapshotForElement 拉取 1 层根节点读取 identifier / label
                if (foundBid.length == 0 && pid > 0) {
                    Class axElemCls = NSClassFromString(@"XCAccessibilityElement");
                    SEL byPidSel = NSSelectorFromString(@"elementWithProcessIdentifier:");
                    id appElem = (axElemCls != Nil && [axElemCls respondsToSelector:byPidSel])
                        ? ((id (*)(id, SEL, int))objc_msgSend)(axElemCls, byPidSel, pid)
                        : [self resolveAccessibilityElementFromObject:hitElem];
                    SEL reqSnapSel = NSSelectorFromString(@"requestSnapshotForElement:attributes:parameters:reply:");
                    if (![session respondsToSelector:reqSnapSel]) {
                        reqSnapSel = NSSelectorFromString(@"fetchSnapshotForElement:attributes:parameters:reply:");
                    }
                    if (![session respondsToSelector:reqSnapSel]) {
                        reqSnapSel = NSSelectorFromString(@"snapshotForElement:attributes:parameters:reply:");
                    }
                    if (appElem != nil && [session respondsToSelector:reqSnapSel]) {
                        NSArray *attrs = [self cachedSnapshotAttributesForClient:[self sharedAXClient]];
                        NSDictionary *params = @{ @"maxDepth": @1, @"maxChildren": @1 };
                        dispatch_semaphore_t sem1 = dispatch_semaphore_create(0);
                        __block id rootSnap = nil;
                        void (^reply1)(id _Nullable, NSError * _Nullable) = ^(id _Nullable s, NSError * _Nullable e) {
                            rootSnap = s;
                            dispatch_semaphore_signal(sem1);
                        };
                        ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(session, reqSnapSel, appElem, attrs, params, reply1);
                        dispatch_semaphore_wait(sem1, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)));
                        if (rootSnap != nil) {
                            SEL idSel = NSSelectorFromString(@"identifier");
                            SEL lblSel = NSSelectorFromString(@"label");
                            if ([rootSnap respondsToSelector:idSel]) {
                                id iv = ((id (*)(id, SEL))objc_msgSend)(rootSnap, idSel);
                                if ([iv isKindOfClass:[NSString class]]) { foundBid = iv; }
                            }
                            if ([rootSnap respondsToSelector:lblSel]) {
                                id lv = ((id (*)(id, SEL))objc_msgSend)(rootSnap, lblSel);
                                if ([lv isKindOfClass:[NSString class]]) { foundLabel = lv; }
                            }
                        }
                    }
                }

                if (foundBid.length == 0 || ![foundBid containsString:@"."]) {
                    NSString *mapped = [self mapAppLabelToKnownBundleID:(foundBid.length > 0 ? foundBid : foundLabel)];
                    if (mapped.length > 0) { foundBid = mapped; }
                }

                [sAXElementCacheLock lock];
                NSString *pendingBid = (sPendingLaunchedBundleID.length > 0 && (CFAbsoluteTimeGetCurrent() - sPendingLaunchedTime) < 8.0)
                    ? sPendingLaunchedBundleID
                    : @"";
                NSString *cached = sLastForegroundSummary;
                [sAXElementCacheLock unlock];

                if ((foundBid.length == 0 || ![foundBid containsString:@"."]) && pendingBid.length > 0 && pid > 0) {
                    foundBid = pendingBid;
                }
                if (foundBid.length > 0 && [foundBid containsString:@"."]) {
                    [self recordKnownBundleID:foundBid forPID:pid appName:(foundLabel.length > 0 ? foundLabel : foundBid)];
                    [sAXElementCacheLock lock];
                    if (![foundBid isEqualToString:@"com.apple.springboard"] && pid > 0) {
                        sLastKnownForegroundPID = pid;
                    }
                    sLastForegroundSummary = foundBid;
                    if ([sPendingLaunchedBundleID caseInsensitiveCompare:foundBid] == NSOrderedSame) {
                        sPendingLaunchedBundleID = @"";
                    }
                    [sAXElementCacheLock unlock];
                } else if (foundBid.length == 0 && [cached containsString:@"."]) {
                    foundBid = cached;
                }
                if (foundBid.length == 0) {
                    foundBid = foundLabel.length > 0 ? foundLabel : (pid > 0 ? [NSString stringWithFormat:@"pid.%d", pid] : @"com.apple.springboard");
                }
                NSDictionary *outInfo = @{
                    @"bundleId": foundBid,
                    @"name": foundLabel.length > 0 ? foundLabel : foundBid,
                    @"pid": @(pid)
                };
                [sAXElementCacheLock lock];
                sCachedForegroundInfo = outInfo;
                sCachedForegroundInfoTime = CFAbsoluteTimeGetCurrent();
                [sAXElementCacheLock unlock];
                return outInfo;
            }
        }
    } @catch (NSException *ignored) {}

    [sAXElementCacheLock lock];
    NSString *fallback = sLastForegroundSummary;
    int fallbackPid = sLastKnownForegroundPID > 0 ? sLastKnownForegroundPID : [self currentProcessID];
    [sAXElementCacheLock unlock];
    NSString *resolved = fallback.length > 0 ? fallback : selfBid;
    return @{ @"bundleId": resolved, @"name": resolved, @"pid": @(fallbackPid) };
    } // @autoreleasepool
}

+ (NSString *)foregroundApplicationSummary {
    NSDictionary *info = [self foregroundApplicationInfo];
    return info[@"bundleId"] ?: @"com.iautojs.runner";
}

+ (NSDictionary<NSString *, id> *)pressHardwareButtonNamed:(NSString *)buttonName {
    [self ensureAXCacheInitialized];
    [self invalidateForegroundInfoMicroCache];
    NSString *lower = [[buttonName ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];

    // 映射标准 IOHIDUsageTables Consumer Page (0x0C) 硬件按键码与 XCUIDeviceButton 枚举
    unsigned int hidPage = 0x0C;
    unsigned int hidUsage = 0;
    NSInteger btnCode = 0;
    NSInteger repeatCount = 1;
    BOOL isLockButton = NO;

    if ([lower isEqualToString:@"home"]) {
        hidUsage = 0x40; // kHIDUsage_Csmr_Menu (Home)
        btnCode = 1;
    } else if ([lower isEqualToString:@"double_home"] || [lower isEqualToString:@"appswitcher"]) {
        hidUsage = 0x40;
        btnCode = 1;
        repeatCount = 2;
    } else if ([lower isEqualToString:@"volumeup"] || [lower isEqualToString:@"volume_up"]) {
        hidUsage = 0xE9; // kHIDUsage_Csmr_VolumeIncrement
        btnCode = 2;
    } else if ([lower isEqualToString:@"volumedown"] || [lower isEqualToString:@"volume_down"]) {
        hidUsage = 0xEA; // kHIDUsage_Csmr_VolumeDecrement
        btnCode = 3;
    } else if ([lower isEqualToString:@"lock"]) {
        hidUsage = 0x30; // kHIDUsage_Csmr_Power
        btnCode = 4;
        isLockButton = YES;
    } else {
        return @{ @"ok": @NO, @"button": lower, @"message": [NSString stringWithFormat:@"不支持的物理按键名: %@", buttonName] };
    }

    // 通道 1：首选免主线程 HID 直发 (XCDeviceEvent + XCTRunnerDaemonSession.performDeviceEvent:completion:)
    // 彻底避免后台线程调用 XCUIDevice.pressButton: 触发 "runActivityNamed:inScope must be called from the main thread." 异常
    [sXCTestDriverLock lock];
    __block BOOL lockHeld = YES;
    @try {
        [self configureFastEventSynthesisAndTimeouts];
        Class evCls = NSClassFromString(@"XCDeviceEvent");
        id session = [self sharedDaemonSession];
        SEL createEvSel = NSSelectorFromString(@"deviceEventWithPage:usage:duration:");
        SEL perfEvSel = NSSelectorFromString(@"performDeviceEvent:completion:");
        if (evCls != Nil && [evCls respondsToSelector:createEvSel] &&
            session != nil && [session respondsToSelector:perfEvSel]) {
            NSInteger argCnt = [self expectedCompletionBlockArgCountForTarget:session selector:perfEvSel];
            BOOL allSentOk = YES;
            NSString *lastHidErr = @"";

            for (NSInteger rep = 0; rep < repeatCount; rep++) {
                if (rep > 0) {
                    [NSThread sleepForTimeInterval:0.055];
                }
                NSTimeInterval holdDur = (repeatCount > 1) ? 0.04 : 0.05;
                id devEv = ((id (*)(id, SEL, unsigned int, unsigned int, double))objc_msgSend)(
                    evCls, createEvSel, hidPage, hidUsage, holdDur
                );
                if (devEv == nil) {
                    allSentOk = NO;
                    break;
                }
                dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                __block BOOL stepOk = NO;
                __block NSString *stepErr = @"";
                if (argCnt == 2) {
                    void (^comp2)(BOOL, NSError * _Nullable) = ^(BOOL res, NSError * _Nullable err) {
                        stepOk = res && (err == nil);
                        stepErr = err ? (err.localizedDescription ?: [err description]) : @"";
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id, id))objc_msgSend)(session, perfEvSel, devEv, comp2);
                } else if (argCnt == 1) {
                    void (^comp1)(NSError * _Nullable) = ^(NSError * _Nullable err) {
                        stepOk = (err == nil);
                        stepErr = err ? (err.localizedDescription ?: [err description]) : @"";
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id, id))objc_msgSend)(session, perfEvSel, devEv, comp1);
                } else {
                    void (^compSafe)(uintptr_t) = ^(uintptr_t a1) {
                        stepOk = (a1 == 0 || a1 == 1);
                        stepErr = stepOk ? @"" : @"performDeviceEvent 返回非成功状态";
                        dispatch_semaphore_signal(sem);
                    };
                    ((void (*)(id, SEL, id, id))objc_msgSend)(session, perfEvSel, devEv, compSafe);
                }
                long waited = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)));
                if (waited != 0 || !stepOk) {
                    allSentOk = NO;
                    lastHidErr = (waited != 0) ? @"performDeviceEvent 等待超时" : stepErr;
                    break;
                }
            }
            if (allSentOk) {
                return @{ @"ok": @YES, @"button": lower, @"via": @"DaemonSessionHID" };
            }
            [self checkAndMarkAuthorizationLost:lastHidErr];
        }

        // 通道 2：先释放驱动锁再切主线程调用 XCUIDevice.sharedDevice（满足 XCTContext 主线程要求且杜绝死锁）
        [sXCTestDriverLock unlock];
        lockHeld = NO;

        __block BOOL mainOk = NO;
        __block NSString *mainErr = @"";
        void (^pressOnMain)(void) = ^{
            @try {
                id dev = [self sharedXCUIDevice];
                if (dev == nil) {
                    mainErr = @"XCUIDevice.sharedDevice 不可用";
                    return;
                }
                if (isLockButton) {
                    SEL lockSel = NSSelectorFromString(@"pressLockButton");
                    SEL silentSel = NSSelectorFromString(@"_silentPressButton:");
                    if ([dev respondsToSelector:lockSel]) {
                        ((void (*)(id, SEL))objc_msgSend)(dev, lockSel);
                        mainOk = YES;
                    } else if ([dev respondsToSelector:silentSel]) {
                        ((void (*)(id, SEL, NSInteger))objc_msgSend)(dev, silentSel, 4);
                        mainOk = YES;
                    } else {
                        mainErr = @"当前系统 XCUIDevice 不支持锁屏键合成";
                    }
                    return;
                }
                SEL pressSel = NSSelectorFromString(@"pressButton:");
                if ([dev respondsToSelector:pressSel]) {
                    for (NSInteger rep = 0; rep < repeatCount; rep++) {
                        ((void (*)(id, SEL, NSInteger))objc_msgSend)(dev, pressSel, btnCode);
                    }
                    mainOk = YES;
                } else {
                    mainErr = @"XCUIDevice 不响应 pressButton:";
                }
            } @catch (NSException *ex) {
                mainErr = ex.reason ?: ex.name ?: @"XCUIDevice 按键异常";
            }
        };

        if ([NSThread isMainThread]) {
            pressOnMain();
        } else {
            dispatch_semaphore_t mainSem = dispatch_semaphore_create(0);
            dispatch_async(dispatch_get_main_queue(), ^{
                pressOnMain();
                dispatch_semaphore_signal(mainSem);
            });
            long mw = dispatch_semaphore_wait(mainSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)));
            if (mw != 0) {
                mainErr = @"主线程物理按键派发超时";
            }
        }
        return @{ @"ok": @(mainOk), @"button": lower, @"via": @"XCUIDeviceMain", @"error": mainErr };
    } @catch (NSException *exception) {
        return @{ @"ok": @NO, @"message": exception.reason ?: exception.name };
    } @finally {
        if (lockHeld) {
            [sXCTestDriverLock unlock];
        }
    }
}

+ (NSDictionary<NSString *, id> *)autoStashPictureInPictureToRightMiddle {
    [self ensureAXCacheInitialized];
    @autoreleasepool {
    @try {
        CGSize screenSz = [self currentActiveForegroundScreenSizePt];
        CGFloat screenW = (screenSz.width >= 240.0) ? screenSz.width : 375.0;
        CGFloat screenH = (screenSz.height >= 240.0) ? screenSz.height : 667.0;
        CGFloat targetMidY = round(screenH * 0.50);

        // 全系 iOS 15 ~ 27 统一走纯异步 XPC 截屏 + 1/4 低内存缩采样（<0.8MB）双特征视觉定位：
        // 彻底废除后台线程调用同步 XCAXClient_iOS.activeApplications / systemApplication，杜绝切入 TikTok 瞬间锁死 sXCTestDriverLock 或触发 100% CPU 忙等！
        CGRect bestPiPRect = CGRectNull;
        if (CGRectIsNull(bestPiPRect)) {
            UIImage *shot = [self captureScreenshotImage];
            CGImageRef cgImg = shot.CGImage;
            if (cgImg != NULL) {
                size_t rawW = CGImageGetWidth(cgImg);
                size_t rawH = CGImageGetHeight(cgImg);
                BOOL imgPortrait = (rawH >= rawW);
                BOOL scrPortrait = (screenH >= screenW);
                if (rawW >= 200 && rawH >= 200 && imgPortrait == scrPortrait) {
                    size_t sampleW = MAX((size_t)96, rawW / 4);
                    size_t sampleH = MAX((size_t)96, rawH / 4);
                    uint8_t *rawBuf = (uint8_t *)calloc(sampleW * sampleH * 4, sizeof(uint8_t));
                    if (rawBuf != NULL) {
                        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                        CGContextRef bmp = CGBitmapContextCreate(
                            rawBuf, sampleW, sampleH, 8, sampleW * 4, cs,
                            kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
                        );
                        CGColorSpaceRelease(cs);
                        if (bmp != NULL) {
                            CGContextSetInterpolationQuality(bmp, kCGInterpolationLow);
                            CGContextDrawImage(bmp, CGRectMake(0, 0, sampleW, sampleH), cgImg);
                            CGContextRelease(bmp);

                            void (^pixelAtPt)(CGFloat, CGFloat, int *, int *, int *) = ^(CGFloat pxPt, CGFloat pyPt, int *rOut, int *gOut, int *bOut) {
                                NSInteger ix = (NSInteger)llround((pxPt / screenW) * (CGFloat)(sampleW - 1));
                                NSInteger iy = (NSInteger)llround((pyPt / screenH) * (CGFloat)(sampleH - 1));
                                ix = MAX(0, MIN((NSInteger)sampleW - 1, ix));
                                iy = MAX(0, MIN((NSInteger)sampleH - 1, iy));
                                size_t off = ((size_t)iy * sampleW + (size_t)ix) * 4;
                                *rOut = rawBuf[off];
                                *gOut = rawBuf[off + 1];
                                *bOut = rawBuf[off + 2];
                            };

                            // 1) 检测右侧中间是否已经存在贴边隐藏的深灰色小把手
                            NSInteger tabHits = 0;
                            for (NSInteger dy = -36; dy <= 36; dy += 12) {
                                int r1 = 0, g1 = 0, b1 = 0, r2 = 0, g2 = 0, b2 = 0;
                                pixelAtPt(screenW - 8.0, targetMidY + (CGFloat)dy, &r1, &g1, &b1);
                                pixelAtPt(screenW - 42.0, targetMidY + (CGFloat)dy, &r2, &g2, &b2);
                                BOOL isDarkTab = (r1 >= 22 && r1 <= 78 && g1 >= 22 && g1 <= 78 && b1 >= 24 && b1 <= 82 && abs(r1 - g1) <= 10);
                                BOOL outsideDiff = (abs(r2 - r1) + abs(g2 - g1) + abs(b2 - b1)) >= 55;
                                if (isDarkTab && outsideDiff) { tabHits++; }
                            }
                            if (tabHits >= 6) {
                                free(rawBuf);
                                return @{ @"ok": @YES, @"alreadyStashed": @YES, @"via": @"vision_right_tab" };
                            }

                            // 2) 检测四个标准画中画角落（严格双特征：顶部状态栏灰/绿条带 + 主画布深蓝黑 R:8~22 G:12~30 B:20~42，避免误触暗色视频）
                            BOOL isNotch = (screenH / MAX(1.0, screenW)) > 1.90;
                            CGFloat safeTop = isNotch ? 62.0 : 28.0;
                            CGFloat safeBottom = isNotch ? 94.0 : 56.0;
                            CGFloat pipW = MIN(270.0, round(screenW * 0.69));
                            CGFloat pipH = round(pipW * (160.0 / 440.0));

                            CGRect candidates[4] = {
                                CGRectMake(12.0, safeTop, pipW, pipH),
                                CGRectMake(screenW - 12.0 - pipW, safeTop, pipW, pipH),
                                CGRectMake(12.0, screenH - safeBottom - pipH, pipW, pipH),
                                CGRectMake(screenW - 12.0 - pipW, screenH - safeBottom - pipH, pipW, pipH)
                            };

                            NSInteger bestScore = 0;
                            NSInteger bestIdx = -1;
                            for (NSInteger ci = 0; ci < 4; ci++) {
                                CGRect cr = candidates[ci];
                                NSInteger bodyScore = 0;
                                NSInteger headerScore = 0;
                                for (NSInteger gx = 1; gx <= 5; gx++) {
                                    // 顶部栏采样 (y ≈ 13%)
                                    CGFloat hx = cr.origin.x + cr.size.width * ((CGFloat)gx / 6.0);
                                    CGFloat hy = cr.origin.y + cr.size.height * 0.13;
                                    int hr = 0, hg = 0, hb = 0;
                                    pixelAtPt(hx, hy, &hr, &hg, &hb);
                                    BOOL isHeaderGray = (hr >= 20 && hr <= 44 && hg >= 28 && hg <= 54 && hb >= 40 && hb <= 70 && hb > hr + 5);
                                    BOOL isHeaderGreen = (hr >= 12 && hr <= 36 && hg >= 66 && hg <= 98 && hb >= 32 && hb <= 60 && hg > hr + 35);
                                    if (isHeaderGray || isHeaderGreen) { headerScore++; }

                                    for (NSInteger gy = 1; gy <= 3; gy++) {
                                        CGFloat sx = cr.origin.x + cr.size.width * ((CGFloat)gx / 6.0);
                                        CGFloat sy = cr.origin.y + cr.size.height * (0.35 + 0.55 * ((CGFloat)gy / 4.0));
                                        int pr = 0, pg = 0, pb = 0;
                                        pixelAtPt(sx, sy, &pr, &pg, &pb);
                                        if (pr >= 7 && pr <= 25 && pg >= 11 && pg <= 33 && pb >= 18 && pb <= 46 && pb >= pr + 6) {
                                            bodyScore++;
                                        }
                                    }
                                }
                                if (headerScore >= 3 && bodyScore >= 10 && (headerScore * 3 + bodyScore) > bestScore) {
                                    bestScore = headerScore * 3 + bodyScore;
                                    bestIdx = ci;
                                }
                            }
                            free(rawBuf);
                            if (bestIdx >= 0) {
                                bestPiPRect = candidates[bestIdx];
                            }
                        } else {
                            free(rawBuf);
                        }
                    }
                }
            }
        }

        if (CGRectIsNull(bestPiPRect)) {
            return @{ @"ok": @NO, @"message": @"未在系统浮层或四角截图中定位到画中画悬浮窗" };
        }

        // 检查是否已经处于右侧贴边缩小态（小把手宽度通常 <= 56pt 且紧贴屏幕右边缘）
        BOOL isRightStashed = (bestPiPRect.size.width <= 58.0 && CGRectGetMaxX(bestPiPRect) >= screenW - 14.0) ||
                              (bestPiPRect.origin.x >= screenW - 58.0);
        if (isRightStashed) {
            CGFloat curMidY = CGRectGetMidY(bestPiPRect);
            if (fabs(curMidY - targetMidY) <= 68.0) {
                return @{
                    @"ok": @YES,
                    @"alreadyStashed": @YES,
                    @"x": @(bestPiPRect.origin.x),
                    @"y": @(bestPiPRect.origin.y)
                };
            }
            // 已在右侧缩小但高度不在中间：贴着右边缘平滑垂直移到正中间
            CGFloat grabX = MIN(screenW - 6.0, MAX(screenW - 26.0, CGRectGetMidX(bestPiPRect)));
            NSArray *adjustPts = @[
                @[ @(grabX), @(curMidY), @(40) ],
                @[ @(grabX), @(targetMidY), @(25) ]
            ];
            return [self synthesizeSwipePathWithPoints:adjustPts durationMs:200];
        }

        CGFloat startX = MIN(screenW - 18.0, MAX(18.0, CGRectGetMidX(bestPiPRect)));
        CGFloat startY = MIN(screenH - 24.0, MAX(28.0, CGRectGetMidY(bestPiPRect)));
        // 真机实测验证：160ms 单段高速滑动直达 (screenW - 1.0, screenH * 0.50) 可一步到位将任意角落的 PiP 推入右侧正中间并触发系统自动缩小为小把手
        NSDictionary *swipeRes = [self synthesizeSwipeFromX:startX
                                                         y1:startY
                                                        toX:(screenW - 1.0)
                                                         y2:targetMidY
                                                 durationMs:160];
        BOOL ok = [swipeRes[@"ok"] boolValue];
        return @{
            @"ok": @(ok),
            @"alreadyStashed": @NO,
            @"fromX": @(startX),
            @"fromY": @(startY),
            @"targetY": @(targetMidY),
            @"error": swipeRes[@"error"] ?: @""
        };
    } @catch (NSException *exception) {
        return @{ @"ok": @NO, @"message": exception.reason ?: exception.name };
    }
    } // @autoreleasepool
}

/// 映射常见第三方 App 的专属 URL Scheme（需与 Info.plist LSApplicationQueriesSchemes 对应，实现 iOS 15~27 零崩溃精准判装）
+ (nullable NSArray<NSString *> *)exclusiveURLSchemesForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) { return nil; }
    static NSDictionary<NSString *, NSArray<NSString *> *> *sSchemeMap = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sSchemeMap = @{
            @"com.zhiliaoapp.musically": @[@"snssdk1233://"],
            @"com.ss.iphone.ugc.trill": @[@"snssdk1180://"],
            @"com.zhiliaoapp.musically.creator": @[@"TikTokCreator://"],
            @"com.liguangming.shadowrocket": @[@"shadowrocket://"],
            @"com.crossutility.quantumult-x": @[@"quantumult-x://"],
            @"com.nssurge.inc.surge-ios": @[@"surge://"],
            @"ws.stash.app.mac": @[@"stash://"],
            @"com.ruikq.decar": @[@"loon://"],
            @"io.nekohasekai.sfavt": @[@"sing-box://"],
            @"dev.hexasoftware.v2box": @[@"v2box://"],
            @"io.streisand.app": @[@"streisand://"],
            @"com.nebula.karing": @[@"karing://"],
            @"com.burbn.instagram": @[@"instagram://"],
            @"com.burbn.barcelona": @[@"barcelona://"],
            @"com.google.ios.youtube": @[@"youtube://"],
            @"com.facebook.facebook": @[@"fb://"],
            @"com.facebook.messenger": @[@"fb-messenger://"],
            @"net.whatsapp.whatsapp": @[@"whatsapp://"],
            @"ph.telegra.telegraph": @[@"tg://"],
            @"com.atebits.tweetie2": @[@"twitter://"],
            @"com.toyopagroup.picaboo": @[@"snapchat://"],
            @"pinterest": @[@"pinterest://"],
            @"com.reddit.reddit": @[@"reddit://"],
            @"com.hammerandchisel.discord": @[@"discord://"],
            @"jp.naver.line": @[@"line://"],
            @"com.iwilab.kakaotalk": @[@"kakaotalk://"],
            @"com.lemon.lvoverseas": @[@"capcut://"],
            @"com.bd.nproject": @[@"lemon8://"],
            @"com.google.gmail": @[@"googlegmail://"],
            @"com.google.chrome.ios": @[@"googlechrome://"],
            @"com.apple.shortcuts": @[@"shortcuts://"],
            @"com.apple.mobileslideshow": @[@"photos-redirect://"]
        };
    });
    return sSchemeMap[[bundleID lowercaseString]];
}

+ (BOOL)isBuiltInSystemBundleID:(NSString *)bundleID {
    static NSSet<NSString *> *sCoreSystemApps = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sCoreSystemApps = [NSSet setWithArray:@[
            @"com.apple.preferences",
            @"com.apple.mobilesafari",
            @"com.apple.mobileslideshow",
            @"com.apple.appstore",
            @"com.apple.camera",
            @"com.apple.springboard",
            @"com.apple.mobilephone",
            @"com.apple.mobilesms",
            @"com.apple.mobiletimer",
            @"com.apple.documentsapp"
        ]];
    });
    return [sCoreSystemApps containsObject:[bundleID lowercaseString]];
}

+ (void)ensureCoreServicesLoadedOnce {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
    });
}

+ (BOOL)isApplicationInstalled:(NSString *)bundleID {
    if (bundleID.length == 0) { return NO; }
    NSString *selfBid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if ([bundleID caseInsensitiveCompare:selfBid] == NSOrderedSame) { return YES; }
    if ([self isBuiltInSystemBundleID:bundleID]) { return YES; }

    [self ensureAXCacheInitialized];
    NSString *lowerBid = [bundleID lowercaseString];
    [sAXElementCacheLock lock];
    BOOL knownCached = [sKnownInstalledBundleIDs containsObject:lowerBid];
    [sAXElementCacheLock unlock];
    if (knownCached) { return YES; }

    [self ensureCoreServicesLoadedOnce];

    @try {
        Class wsCls = NSClassFromString(@"LSApplicationWorkspace");
        SEL defSel = NSSelectorFromString(@"defaultWorkspace");
        SEL instSel = NSSelectorFromString(@"applicationIsInstalled:");
        if (wsCls != Nil && [wsCls respondsToSelector:defSel]) {
            id ws = ((id (*)(id, SEL))objc_msgSend)(wsCls, defSel);
            if (ws != nil && [ws respondsToSelector:instSel]) {
                if (((BOOL (*)(id, SEL, id))objc_msgSend)(ws, instSel, bundleID)) {
                    [self recordKnownBundleID:bundleID forPID:0 appName:nil];
                    return YES;
                }
            }
        }
    } @catch (NSException *ignored) {}

    @try {
        Class proxyCls = NSClassFromString(@"LSApplicationProxy");
        SEL proxySel = NSSelectorFromString(@"applicationProxyForIdentifier:");
        if (proxyCls != Nil && [proxyCls respondsToSelector:proxySel]) {
            id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyCls, proxySel, bundleID);
            if (proxy != nil) {
                SEL isInstSel = NSSelectorFromString(@"isInstalled");
                if ([proxy respondsToSelector:isInstSel] && ((BOOL (*)(id, SEL))objc_msgSend)(proxy, isInstSel)) {
                    [self recordKnownBundleID:bundleID forPID:0 appName:nil];
                    return YES;
                }
                SEL appStateSel = NSSelectorFromString(@"appState");
                if ([proxy respondsToSelector:appStateSel]) {
                    id appState = ((id (*)(id, SEL))objc_msgSend)(proxy, appStateSel);
                    if (appState != nil && [appState respondsToSelector:isInstSel] &&
                        ((BOOL (*)(id, SEL))objc_msgSend)(appState, isInstSel)) {
                        [self recordKnownBundleID:bundleID forPID:0 appName:nil];
                        return YES;
                    }
                }
                SEL bundleURLSel = NSSelectorFromString(@"bundleURL");
                if ([proxy respondsToSelector:bundleURLSel]) {
                    id bUrl = ((id (*)(id, SEL))objc_msgSend)(proxy, bundleURLSel);
                    if ([bUrl isKindOfClass:[NSURL class]] && [(NSURL *)bUrl path].length > 0) {
                        [self recordKnownBundleID:bundleID forPID:0 appName:nil];
                        return YES;
                    }
                }
            }
        }
    } @catch (NSException *ignored) {}

    // 检查是否当前正处于前台或已知活跃进程列表
    NSDictionary *fg = [self foregroundApplicationInfo];
    NSString *fgBid = [fg[@"bundleId"] isKindOfClass:[NSString class]] ? fg[@"bundleId"] : @"";
    if ([fgBid caseInsensitiveCompare:bundleID] == NSOrderedSame) {
        [self recordKnownBundleID:bundleID forPID:0 appName:nil];
        return YES;
    }
    if ([self latestKnownPIDForBundleID:bundleID] > 0) {
        return YES;
    }

    // 专属 URL Scheme 安全探测（切主线程调用 UIApplication.canOpenURL:，100% 兼容 iOS 15~27 沙盒且零崩溃）
    NSArray<NSString *> *schemes = [self exclusiveURLSchemesForBundleID:bundleID];
    if (schemes.count > 0) {
        __block BOOL canOpen = NO;
        void (^checkOnMain)(void) = ^{
            for (NSString *sc in schemes) {
                NSURL *u = [NSURL URLWithString:sc];
                if (u != nil && [[UIApplication sharedApplication] canOpenURL:u]) {
                    canOpen = YES;
                    break;
                }
            }
        };
        if ([NSThread isMainThread]) {
            checkOnMain();
        } else {
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            dispatch_async(dispatch_get_main_queue(), ^{
                checkOnMain();
                dispatch_semaphore_signal(sem);
            });
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));
        }
        if (canOpen) {
            [self recordKnownBundleID:bundleID forPID:0 appName:nil];
            return YES;
        }
    }
    return NO;
}

+ (NSDictionary<NSString *, id> *)applicationInfoForBundleID:(NSString *)bundleID {
    if (bundleID.length == 0) {
        return @{ @"installed": @NO, @"bundleId": @"", @"version": @"", @"buildVersion": @"", @"name": @"", @"state": @"unknown" };
    }
    [self ensureCoreServicesLoadedOnce];
    BOOL installed = [self isApplicationInstalled:bundleID];
    NSString *ver = @"";
    NSString *shortVer = @"";
    NSString *appName = @"";
    NSString *selfBid = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if ([bundleID caseInsensitiveCompare:selfBid] == NSOrderedSame) {
        NSDictionary *info = [[NSBundle mainBundle] infoDictionary] ?: @{};
        shortVer = [info[@"CFBundleShortVersionString"] isKindOfClass:[NSString class]] ? info[@"CFBundleShortVersionString"] : @"";
        ver = [info[@"CFBundleVersion"] isKindOfClass:[NSString class]] ? info[@"CFBundleVersion"] : @"";
        appName = @"iAutoJS";
    }
    @try {
        Class proxyCls = NSClassFromString(@"LSApplicationProxy");
        SEL proxySel = NSSelectorFromString(@"applicationProxyForIdentifier:");
        if (proxyCls != Nil && [proxyCls respondsToSelector:proxySel]) {
            id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyCls, proxySel, bundleID);
            if (proxy != nil) {
                SEL isInstSel = NSSelectorFromString(@"isInstalled");
                if ([proxy respondsToSelector:isInstSel] && ((BOOL (*)(id, SEL))objc_msgSend)(proxy, isInstSel)) {
                    installed = YES;
                }
                if (shortVer.length == 0) {
                    SEL svSel = NSSelectorFromString(@"shortVersionString");
                    if ([proxy respondsToSelector:svSel]) {
                        id sv = ((id (*)(id, SEL))objc_msgSend)(proxy, svSel);
                        if ([sv isKindOfClass:[NSString class]]) { shortVer = sv; }
                    }
                }
                if (ver.length == 0) {
                    SEL vSel = NSSelectorFromString(@"bundleVersion");
                    if ([proxy respondsToSelector:vSel]) {
                        id bv = ((id (*)(id, SEL))objc_msgSend)(proxy, vSel);
                        if ([bv isKindOfClass:[NSString class]]) { ver = bv; }
                    }
                }
                if (appName.length == 0) {
                    SEL nameSel = NSSelectorFromString(@"localizedName");
                    if ([proxy respondsToSelector:nameSel]) {
                        id nm = ((id (*)(id, SEL))objc_msgSend)(proxy, nameSel);
                        if ([nm isKindOfClass:[NSString class]]) { appName = nm; }
                    }
                }
            }
        }
    } @catch (NSException *ignored) {}

    // 严禁实例化 XCUIApplication（在 iOS 15 非 XCTestCase 进程会触发 XCTKVOExpectation SIGABRT 闪退！）
    NSString *stateStr = installed ? @"notRunning" : @"unknown";
    NSDictionary *fg = [self foregroundApplicationInfo];
    NSString *fgBid = [fg[@"bundleId"] isKindOfClass:[NSString class]] ? fg[@"bundleId"] : @"";
    if ([fgBid caseInsensitiveCompare:bundleID] == NSOrderedSame) {
        installed = YES;
        stateStr = @"foreground";
        if (appName.length == 0 && [fg[@"name"] isKindOfClass:[NSString class]]) {
            appName = fg[@"name"];
        }
    } else if ([bundleID caseInsensitiveCompare:selfBid] == NSOrderedSame) {
        installed = YES;
        stateStr = @"background";
    } else {
        int knownPid = [self latestKnownPIDForBundleID:bundleID];
        if (knownPid > 0) {
            installed = YES;
            stateStr = @"background";
            if (appName.length == 0) {
                [sAXElementCacheLock lock];
                NSString *cachedName = sPidToAppNameMap[@(knownPid)];
                [sAXElementCacheLock unlock];
                if (cachedName.length > 0) { appName = cachedName; }
            }
        }
    }
    return @{
        @"installed": @(installed),
        @"bundleId": bundleID,
        @"version": shortVer.length > 0 ? shortVer : ver,
        @"buildVersion": ver,
        @"name": appName,
        @"state": stateStr
    };
}

+ (BOOL)setDeviceOrientation:(NSInteger)orientation {
    if (orientation < 1 || orientation > 4) { return NO; }
    __block BOOL applied = NO;
    dispatch_block_t work = ^{
        @try {
            id dev = [self sharedXCUIDevice];
            SEL setOriSel = NSSelectorFromString(@"setOrientation:");
            if (dev != nil && [dev respondsToSelector:setOriSel]) {
                ((void (*)(id, SEL, NSInteger))objc_msgSend)(dev, setOriSel, orientation);
                applied = YES;
            }
        } @catch (NSException *ignored) {}
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
    if (applied) {
        [self ensureAXCacheInitialized];
        [sAXElementCacheLock lock];
        sCachedOrientation = orientation;
        [sAXElementCacheLock unlock];
    }
    return applied;
}

+ (BOOL)isDeviceScreenLocked {
    @try {
        NSDictionary *fg = [self foregroundApplicationInfo];
        NSString *fgBid = [fg[@"bundleId"] isKindOfClass:[NSString class]] ? fg[@"bundleId"] : @"";
        if ([fgBid isEqualToString:@"com.apple.springboard"]) {
            NSDictionary *snap = [self dumpForegroundNodesWithMaxDepth:6 maxNodes:60 maxChildren:25 includeSpringBoard:YES];
            NSArray *nodes = [snap[@"nodes"] isKindOfClass:[NSArray class]] ? snap[@"nodes"] : @[];
            for (NSDictionary *n in nodes) {
                NSString *nid = [n[@"identifier"] isKindOfClass:[NSString class]] ? [n[@"identifier"] lowercaseString] : @"";
                if ([nid containsString:@"cover-sheet"] || [nid containsString:@"lockscreen"] || [nid containsString:@"passcode"]) {
                    return YES;
                }
            }
        }
    } @catch (NSException *ignored) {}
    return NO;
}

+ (void *)resolveLibAccessibilitySymbol:(const char *)symbolName {
    if (symbolName == NULL) { return NULL; }
    void *sym = dlsym(RTLD_DEFAULT, symbolName);
    if (sym != NULL) { return sym; }
    static void *sLibAXHandle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sLibAXHandle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY | RTLD_LOCAL);
    });
    if (sLibAXHandle != NULL) {
        sym = dlsym(sLibAXHandle, symbolName);
    }
    return sym;
}

+ (BOOL)isAssistiveTouchEnabled {
    typedef uint8_t (*AXSBoolGetterFn)(void);
    AXSBoolGetterFn getter = (AXSBoolGetterFn)[self resolveLibAccessibilitySymbol:"_AXSAssistiveTouchEnabled"];
    if (getter != NULL) {
        return getter() != 0;
    }
    AXSBoolGetterFn uiGetter = (AXSBoolGetterFn)[self resolveLibAccessibilitySymbol:"_AXSAssistiveTouchScannerEnabled"];
    if (uiGetter != NULL && uiGetter() != 0) {
        return YES;
    }
    return UIAccessibilityIsAssistiveTouchRunning();
}

+ (BOOL)trySetAssistiveTouchDirect:(BOOL)enabled {
    if ([self isAssistiveTouchEnabled] == enabled) {
        return YES;
    }
    typedef void (*AXSBoolSetterFn)(uint8_t);
    uint8_t flag = enabled ? 1 : 0;
    AXSBoolSetterFn setFn = (AXSBoolSetterFn)[self resolveLibAccessibilitySymbol:"_AXSAssistiveTouchSetEnabled"];
    AXSBoolSetterFn setUIFn = (AXSBoolSetterFn)[self resolveLibAccessibilitySymbol:"_AXSAssistiveTouchSetUIEnabled"];
    if (setFn != NULL) {
        setFn(flag);
    }
    if (setUIFn != NULL) {
        setUIFn(flag);
    }
    if (setFn != NULL || setUIFn != NULL) {
        usleep(40000);
    }
    return [self isAssistiveTouchEnabled] == enabled;
}

@end
