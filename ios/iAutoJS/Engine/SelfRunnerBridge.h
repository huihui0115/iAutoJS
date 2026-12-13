//
//  SelfRunnerBridge.h
//  iAutoJS 跨版本 (iOS 15 - 27) Self-Runner 桥接：DDI 扫描、XCTest 加载、原生节点树与触控合成
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface SelfRunnerBridge : NSObject

/// 返回当前主 App 进程 PID
+ (int)currentProcessID;

/// 获取当前局域网 Wi-Fi (en0) IPv4 地址，未连接时返回 "127.0.0.1"
+ (NSString *)localWiFiIPAddress;

/// 读取并解析包内 embedded.mobileprovision 描述文件权限
+ (NSDictionary<NSString *, id> *)inspectEmbeddedProvisioning;

/// 扫描 iOS 15-16 (/Developer) 与 iOS 17-27 (/System/Developer) 框架及 usr/lib 路径
+ (NSArray<NSDictionary<NSString *, id> *> *)scanDeveloperDiskPaths;

/// 进程内设置 XCTestSessionIdentifier / XCTestManagerVariant 并按依赖顺序 dlopen XCTest 系列库
+ (NSDictionary<NSString *, id> *)probeSelfRunnerLoadWithSessionUUID:(nullable NSString *)sessionUUID
    NS_SWIFT_NAME(probeSelfRunnerLoad(sessionUUID:));

/// 探测 XCTRunnerDaemonSession.sharedSession 状态及关键私有类方法表
+ (NSDictionary<NSString *, id> *)probeDaemonSessionHandshake;

/// 显式请求开启系统自动化模式 (enableAutomationModeWithError:)，必要时会弹出密码确认框
+ (NSDictionary<NSString *, id> *)enableAutomationMode;

/// 通过 XCAXClient_iOS 直接拉取当前前台应用原生无障碍节点树（跳过空闲等待，含父子层级与 SpringBoard 合并）
+ (NSDictionary<NSString *, id> *)dumpForegroundNodesWithMaxDepth:(NSInteger)maxDepth
                                                       maxNodes:(NSInteger)maxNodes
                                             includeSpringBoard:(BOOL)includeSpringBoard
    NS_SWIFT_NAME(dumpForegroundNodes(maxDepth:maxNodes:includeSpringBoard:));

/// 通过无障碍语义动作 (AXPress / 2010) 直接触发指定快照节点的点击
+ (NSDictionary<NSString *, id> *)performSemanticClickWithNodeUID:(NSString *)nodeUID
    NS_SWIFT_NAME(performSemanticClick(nodeUID:));

/// 通过 XCPointerEventPath + XCSynthesizedEventRecord 在进程内合成物理点击
+ (NSDictionary<NSString *, id> *)synthesizeTapAtX:(double)x
                                                 y:(double)y
                                        durationMs:(NSInteger)durationMs
    NS_SWIFT_NAME(synthesizeTap(x:y:durationMs:));

/// 通过 XCPointerEventPath + XCSynthesizedEventRecord 在进程内合成拟人贝塞尔缓动滑动
+ (NSDictionary<NSString *, id> *)synthesizeSwipeFromX:(double)x1
                                                    y1:(double)y1
                                                   toX:(double)x2
                                                    y2:(double)y2
                                            durationMs:(NSInteger)durationMs
    NS_SWIFT_NAME(synthesizeSwipe(x1:y1:x2:y2:durationMs:));

/// 通过 XCPointerEventPath(initForTextInput) 在进程内向当前焦点输入框合成键盘文本输入（支持中英文与 Emoji）
+ (NSDictionary<NSString *, id> *)synthesizeInputText:(NSString *)text
    NS_SWIFT_NAME(synthesizeInputText(_:));

/// 反射列出指定私有类的全部实例方法与类方法（用于跨 iOS 大版本精准对齐私有 API）
+ (NSDictionary<NSString *, id> *)inspectMethodsOfClassNamed:(NSString *)className
    NS_SWIFT_NAME(inspectMethods(className:));

/// 通过 XCUIScreen.mainScreen 进程内零损耗获取屏幕 UIImage（供 Vision OCR 与多点找色直调）
+ (nullable UIImage *)captureScreenshotImage;

/// 通过 XCUIScreen.mainScreen 进程内截屏并返回 JPEG 数据
+ (nullable NSData *)captureScreenshotJPEGWithQuality:(double)quality
                                                error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(captureScreenshotJPEG(quality:));

/// 跨 App 启动任意已安装应用 (bundleId)
+ (NSDictionary<NSString *, id> *)launchApplicationWithBundleID:(NSString *)bundleID
    NS_SWIFT_NAME(launchApplication(bundleID:));

/// 跨 App 终止指定已运行应用 (bundleId)
+ (NSDictionary<NSString *, id> *)terminateApplicationWithBundleID:(NSString *)bundleID
    NS_SWIFT_NAME(terminateApplication(bundleID:));

/// 跨 App 打开任意 URL / URL Scheme (DeepLink)
+ (NSDictionary<NSString *, id> *)openURLString:(NSString *)urlString
    NS_SWIFT_NAME(openURL(_:));

/// 快速获取当前前台应用标识或摘要名
+ (NSString *)foregroundApplicationSummary;

/// 按下物理按键 ("home" | "volumeUp" | "volumeDown" | "lock")
+ (NSDictionary<NSString *, id> *)pressHardwareButtonNamed:(NSString *)buttonName
    NS_SWIFT_NAME(pressHardwareButton(named:));

@end

NS_ASSUME_NONNULL_END
