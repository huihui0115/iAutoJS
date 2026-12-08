//
//  SelfRunnerBridge.h
//  iAutoJS Stage 1 跨版本 (iOS 15 - 27) 运行时探测与 Self-Runner 桥接
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SelfRunnerBridge : NSObject

/// 返回当前主 App 进程 PID
+ (int)currentProcessID;

/// 获取当前局域网 Wi-Fi (en0) IPv4 地址，未连接时返回 "127.0.0.1"
+ (NSString *)localWiFiIPAddress;

/// 读取并解析包内 embedded.mobileprovision 描述文件权限（自检 get-task-allow / VPN 权限等）
+ (NSDictionary<NSString *, id> *)inspectEmbeddedProvisioning;

/// 扫描 iOS 15-16 (/Developer) 与 iOS 17-27 (/System/Developer 等) 候选开发者框架路径
+ (NSArray<NSDictionary<NSString *, id> *> *)scanDeveloperDiskPaths;

/// 尝试在进程内设置 XCTestSessionIdentifier 并 dlopen XCTest 相关框架，同时反射探测关键私有类
+ (NSDictionary<NSString *, id> *)probeSelfRunnerLoadWithSessionUUID:(nullable NSString *)sessionUUID;

/// 尝试触发 XCTRunnerDaemonSession.sharedSession 握手探测（建议先完成 dlopen 与外部激活授权）
+ (NSDictionary<NSString *, id> *)probeDaemonSessionHandshake;

@end

NS_ASSUME_NONNULL_END
