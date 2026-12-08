//
//  SelfRunnerBridge.m
//  iAutoJS Stage 1 跨版本 (iOS 15 - 27) 运行时探测与 Self-Runner 桥接
//

#import "SelfRunnerBridge.h"

#import <arpa/inet.h>
#import <dlfcn.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

@implementation SelfRunnerBridge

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
                        // 若走 USB/以太网网卡 (en1/en2...) 则作为备选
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

+ (NSDictionary<NSString *, id> *)inspectEmbeddedProvisioning {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (path.length == 0) {
        return @{
            @"found": @NO,
            @"message": @"未找到 embedded.mobileprovision（模拟器或未签名包属正常）"
        };
    }

    NSData *rawData = [NSData dataWithContentsOfFile:path];
    if (rawData.length == 0) {
        return @{
            @"found": @YES,
            @"parsed": @NO,
            @"message": @"描述文件存在但无法读取内容"
        };
    }

    // 在 CMS DER 数据中定位 <plist ... </plist> XML 区间
    NSData *startTag = [@"<plist" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *endTag = [@"</plist>" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange startRange = [rawData rangeOfData:startTag options:0 range:NSMakeRange(0, rawData.length)];
    NSRange endRange = [rawData rangeOfData:endTag options:NSDataSearchBackwards range:NSMakeRange(0, rawData.length)];

    if (startRange.location == NSNotFound || endRange.location == NSNotFound || endRange.location <= startRange.location) {
        return @{
            @"found": @YES,
            @"parsed": @NO,
            @"message": @"未在描述文件中定位到 XML plist 区间"
        };
    }

    NSUInteger length = (endRange.location + endRange.length) - startRange.location;
    NSData *plistData = [rawData subdataWithRange:NSMakeRange(startRange.location, length)];

    NSError *error = nil;
    id obj = [NSPropertyListSerialization propertyListWithData:plistData
                                                       options:NSPropertyListImmutable
                                                        format:NULL
                                                         error:&error];
    if (![obj isKindOfClass:[NSDictionary class]]) {
        return @{
            @"found": @YES,
            @"parsed": @NO,
            @"message": error.localizedDescription ?: @"plist 解析失败"
        };
    }

    NSDictionary *plist = (NSDictionary *)obj;
    NSDictionary *ent = [plist[@"Entitlements"] isKindOfClass:[NSDictionary class]] ? plist[@"Entitlements"] : @{};
    NSDate *expDate = [plist[@"ExpirationDate"] isKindOfClass:[NSDate class]] ? plist[@"ExpirationDate"] : nil;

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *expStr = expDate ? [fmt stringFromDate:expDate] : @"未知";

    BOOL getTaskAllow = [ent[@"get-task-allow"] boolValue];
    BOOL hasNetExt = (ent[@"com.apple.developer.networking.networkextension"] != nil);
    BOOL hasAppGroups = (ent[@"com.apple.security.application-groups"] != nil);
    BOOL isEnterprise = [plist[@"ProvisionsAllDevices"] boolValue];

    return @{
        @"found": @YES,
        @"parsed": @YES,
        @"name": plist[@"Name"] ?: @"",
        @"teamName": plist[@"TeamName"] ?: @"",
        @"applicationIdentifier": ent[@"application-identifier"] ?: @"",
        @"expirationDate": expStr,
        @"getTaskAllow": @(getTaskAllow),
        @"hasNetworkExtension": @(hasNetExt),
        @"hasAppGroups": @(hasAppGroups),
        @"isEnterprise": @(isEnterprise),
        @"entitlementKeys": ent.allKeys ?: @[]
    };
}

+ (NSArray<NSString *> *)candidateFrameworkPaths {
    return @[
        // iOS 17 - 27 Personalized DDI / Cryptex 常见路径
        @"/System/Developer/Library/PrivateFrameworks/DTXConnectionServices.framework/DTXConnectionServices",
        @"/System/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework/XCTAutomationSupport",
        @"/System/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
        @"/System/Developer/Library/PrivateFrameworks/XCTestSupport.framework/XCTestSupport",
        @"/System/Developer/Library/Frameworks/XCTest.framework/XCTest",
        @"/System/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation",
        // iOS 15 - 16 传统 DeveloperDiskImage 路径
        @"/Developer/Library/PrivateFrameworks/DTXConnectionServices.framework/DTXConnectionServices",
        @"/Developer/Library/PrivateFrameworks/XCTAutomationSupport.framework/XCTAutomationSupport",
        @"/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
        @"/Developer/Library/Frameworks/XCTest.framework/XCTest",
        // App 包内 Frameworks 备选路径（若后续随包打包）
        [[[NSBundle mainBundle] privateFrameworksPath] stringByAppendingPathComponent:@"XCTest.framework/XCTest"] ?: @""
    ];
}

+ (NSArray<NSDictionary<NSString *, id> *> *)scanDeveloperDiskPaths {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary<NSString *, id> *> *results = [NSMutableArray array];

    // 先检查几个根目录
    NSArray<NSString *> *roots = @[
        @"/System/Developer",
        @"/System/Developer/Library",
        @"/Developer",
        @"/Developer/Library"
    ];
    for (NSString *root in roots) {
        BOOL isDir = NO;
        BOOL exists = [fm fileExistsAtPath:root isDirectory:&isDir];
        BOOL readable = [fm isReadableFileAtPath:root];
        [results addObject:@{
            @"kind": @"dir",
            @"path": root,
            @"exists": @(exists),
            @"isDir": @(isDir),
            @"readable": @(readable)
        }];
    }

    // 再检查具体框架二进制路径
    for (NSString *path in [self candidateFrameworkPaths]) {
        if (path.length == 0) { continue; }
        BOOL exists = [fm fileExistsAtPath:path];
        BOOL readable = [fm isReadableFileAtPath:path];
        [results addObject:@{
            @"kind": @"framework",
            @"path": path,
            @"exists": @(exists),
            @"readable": @(readable)
        }];
    }
    return results;
}

+ (NSDictionary<NSString *, id> *)probeSelfRunnerLoadWithSessionUUID:(nullable NSString *)sessionUUID {
    NSString *uuid = (sessionUUID.length > 0) ? sessionUUID : [[NSUUID UUID] UUIDString];

    // 在本进程内部主动写入 XCTestSessionIdentifier，避免外部启动时被 AMFI 剥离环境变量
    setenv("XCTestSessionIdentifier", uuid.UTF8String, 1);
    const char *readBack = getenv("XCTestSessionIdentifier");

    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSDictionary<NSString *, id> *> *loadLogs = [NSMutableArray array];
    NSInteger loadedCount = 0;

    for (NSString *path in [self candidateFrameworkPaths]) {
        if (path.length == 0) { continue; }
        BOOL exists = [fm fileExistsAtPath:path];
        // 即使 fileExistsAtPath 因 dyld shared cache 返回 NO，对核心 XCTest 路径仍尝试一次 dlopen
        BOOL shouldTry = exists || [path hasPrefix:@"/System/Developer/Library/Frameworks/XCTest"] || [path hasPrefix:@"/System/Developer/Library/PrivateFrameworks/XCTAutomationSupport"];
        if (!shouldTry) { continue; }

        dlerror(); // 清空旧错误
        void *handle = dlopen(path.UTF8String, RTLD_NOW | RTLD_GLOBAL);
        const char *err = dlerror();
        if (handle != NULL) {
            loadedCount += 1;
            [loadLogs addObject:@{
                @"path": path,
                @"exists": @(exists),
                @"loaded": @YES,
                @"error": @""
            }];
        } else {
            [loadLogs addObject:@{
                @"path": path,
                @"exists": @(exists),
                @"loaded": @NO,
                @"error": err ? [NSString stringWithUTF8String:err] : @"未知 dlopen 错误"
            }];
        }
    }

    // 反射探测跨版本关键私有类（不强依赖私有头文件）
    NSArray<NSString *> *targetClasses = @[
        @"XCTRunnerDaemonSession",
        @"XCAXClient_iOS",
        @"XCSynthesizedEventRecord",
        @"XCPointerEventPath",
        @"XCUIElementSnapshot",
        @"XCUIScreen",
        @"XCTestDriver",
        @"XCUIDevice"
    ];
    NSMutableDictionary<NSString *, NSNumber *> *classStatus = [NSMutableDictionary dictionary];
    for (NSString *clsName in targetClasses) {
        Class cls = NSClassFromString(clsName);
        classStatus[clsName] = @(cls != Nil);
    }

    return @{
        @"pid": @([self currentProcessID]),
        @"sessionUUID": uuid,
        @"envVerified": @(readBack != NULL && strcmp(readBack, uuid.UTF8String) == 0),
        @"loadedCount": @(loadedCount),
        @"loadLogs": loadLogs,
        @"classes": classStatus
    };
}

+ (NSDictionary<NSString *, id> *)probeDaemonSessionHandshake {
    Class sessionCls = NSClassFromString(@"XCTRunnerDaemonSession");
    if (sessionCls == Nil) {
        return @{
            @"ok": @NO,
            @"message": @"XCTRunnerDaemonSession 类未加载，请先执行「测试 dlopen XCTest」。"
        };
    }

    SEL sharedSel = NSSelectorFromString(@"sharedSession");
    if (![sessionCls respondsToSelector:sharedSel]) {
        return @{
            @"ok": @NO,
            @"message": @"XCTRunnerDaemonSession 不响应 sharedSession（可能在新系统改名）"
        };
    }

    @try {
        id session = ((id (*)(id, SEL))objc_msgSend)(sessionCls, sharedSel);
        if (session == nil) {
            return @{
                @"ok": @NO,
                @"message": @"sharedSession 返回 nil（通常说明尚未挂载 DDI 或尚未由激活器授权当前 PID）"
            };
        }

        // 检查常用 selector 兼容情况
        NSArray<NSString *> *selectors = @[
            @"daemonProxy",
            @"enableAutomationModeWithError:",
            @"hasStarted",
            @"supportsEventSynthesis",
            @"useLegacyEventCoordinateTransformationPath"
        ];
        NSMutableDictionary<NSString *, NSNumber *> *selStatus = [NSMutableDictionary dictionary];
        for (NSString *name in selectors) {
            selStatus[name] = @([session respondsToSelector:NSSelectorFromString(name)]);
        }

        // 检查 XCAXClient_iOS 的单例与关键节点方法
        Class axCls = NSClassFromString(@"XCAXClient_iOS");
        NSMutableDictionary<NSString *, NSNumber *> *axSelStatus = [NSMutableDictionary dictionary];
        if (axCls != Nil) {
            NSArray<NSString *> *axSelectors = @[
                @"activeApplications",
                @"systemApplication",
                @"defaultAttributes",
                @"snapshotForElement:attributes:parameters:error:",
                @"requestElementAtPoint:reply:"
            ];
            for (NSString *name in axSelectors) {
                axSelStatus[name] = @([axCls instancesRespondToSelector:NSSelectorFromString(name)]);
            }
        }

        return @{
            @"ok": @YES,
            @"message": @"已成功获取 XCTRunnerDaemonSession 实例！",
            @"sessionClass": NSStringFromClass([session class]) ?: @"",
            @"sessionDescription": [session description] ?: @"",
            @"sessionSelectors": selStatus,
            @"axClientLoaded": @(axCls != Nil),
            @"axClientSelectors": axSelStatus
        };
    } @catch (NSException *exception) {
        return @{
            @"ok": @NO,
            @"message": [NSString stringWithFormat:@"捕获异常 %@: %@", exception.name, exception.reason ?: @""]
        };
    }
}

@end
