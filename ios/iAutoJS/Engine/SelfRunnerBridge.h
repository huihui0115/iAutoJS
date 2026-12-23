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

/// 同步更新主线程缓存的屏幕逻辑宽高、倍率与界面方向（供后台线程零阻塞读取与横竖屏触控合成）
+ (void)updateCachedScreenWidth:(double)widthPt
                         height:(double)heightPt
                          scale:(double)scale
                    orientation:(NSInteger)orientation
    NS_SWIFT_NAME(updateCachedScreen(width:height:scale:orientation:));

/// 清空已缓存的无障碍节点句柄映射（脚本停止时释放）
+ (void)clearCachedAXElements;

/// 裁剪无障碍节点句柄环形缓存至指定上限（运行期内存自愈使用，避免误清当前锁帧句柄）
+ (void)trimCachedAXElementsToLimit:(NSUInteger)limit
    NS_SWIFT_NAME(trimCachedAXElements(toLimit:));

/// 获取最近观测到的前台被测应用根窗口逻辑尺寸（自动感知前台横屏游戏/视频宽高）
+ (CGSize)currentActiveForegroundScreenSizePt;

/// 主动通知 libmalloc 释放空闲脏页物理内存回系统内核（防 2GB 老机型 Jetsam 强杀）
+ (void)relieveMemoryPressure;

/// 获取当前局域网 Wi-Fi (en0) IPv4 地址，未连接时返回 "127.0.0.1"
+ (NSString *)localWiFiIPAddress;

/// 获取本机全部活跃网卡的 IPv4/IPv6 地址集合以及 en0 Link-Local IPv6 地址（用于多机同局域网精准锁定本机 remoted 服务）
+ (NSDictionary<NSString *, id> *)localNetworkInterfaceAddresses;

/// 毫秒级检测当前系统 VPN 隧道连接状态（结合 CFNetwork __SCOPED__ 路由表与 utun/ppp/ipsec 接口）
+ (NSDictionary<NSString *, id> *)detectVPNStatus;

/// 获取设备当前剩余可用磁盘存储空间（单位：MB）
+ (double)freeDiskSpaceMB;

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

/// 重置无障碍子系统加载缓存（testmanagerd 重连或授权恢复后调用自愈）
+ (void)resetAXSubsystemState;

/// 消费并重置运行期检测到的 “Not authorized” 授权失效标志（供 Swift 层自动降级并重激活）
+ (BOOL)consumeAuthorizationLostFlag;

/// 获取最近一次截屏失败的详细诊断原因（供 HTTP 503 返回清晰错误）
+ (NSString *)lastScreenshotErrorMessage;

/// 通过 XCAXClient_iOS 直接拉取当前前台应用原生无障碍节点树（跳过空闲等待，含父子层级与 SpringBoard 合并）
+ (NSDictionary<NSString *, id> *)dumpForegroundNodesWithMaxDepth:(NSInteger)maxDepth
                                                       maxNodes:(NSInteger)maxNodes
                                             includeSpringBoard:(BOOL)includeSpringBoard
    NS_SWIFT_NAME(dumpForegroundNodes(maxDepth:maxNodes:includeSpringBoard:));

/// 带单层最大子节点裁剪的极速原生节点树拉取（专为 TikTok 超长信息流/评论列表与 A9/A10 老机型加速）
+ (NSDictionary<NSString *, id> *)dumpForegroundNodesWithMaxDepth:(NSInteger)maxDepth
                                                       maxNodes:(NSInteger)maxNodes
                                                    maxChildren:(NSInteger)maxChildren
                                             includeSpringBoard:(BOOL)includeSpringBoard
    NS_SWIFT_NAME(dumpForegroundNodes(maxDepth:maxNodes:maxChildren:includeSpringBoard:));

/// 框选范围原生极速节点抓取（基于区域自适应网格 requestElementAtPoint + 局部微快照，自动兼容 0~1 跨机型比例范围与逻辑 pt，彻底避开 TikTok 全屏深层遍历卡死）
+ (NSDictionary<NSString *, id> *)dumpNodesInRegionX:(double)rx
                                                   y:(double)ry
                                               width:(double)rw
                                              height:(double)rh
                                            maxNodes:(NSInteger)maxNodes
    NS_SWIFT_NAME(dumpNodesInRegion(x:y:width:height:maxNodes:));

/// 单坐标 / 多坐标批量原生极速节点识别（自动兼容 0~1 跨机型比例坐标与逻辑 pt，支持一次传入多个坐标点去重识别并一一映射命中控件）
+ (NSDictionary<NSString *, id> *)dumpNodesAtPoints:(NSArray<NSArray<NSNumber *> *> *)points
                                      maxLocalDepth:(NSInteger)maxLocalDepth
    NS_SWIFT_NAME(dumpNodes(atPoints:maxLocalDepth:));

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

/// 通过 XCPointerEventPath 合成任意多点连续自定义轨迹拖拽（用于过滑块拼图验证码或复杂手势）
+ (NSDictionary<NSString *, id> *)synthesizeSwipePathWithPoints:(NSArray<NSArray<NSNumber *> *> *)points
                                                     durationMs:(NSInteger)durationMs
    NS_SWIFT_NAME(synthesizeSwipePath(points:durationMs:));

/// 通过多条 XCPointerEventPath 并发合成双指缩放 / 多指协同手势
+ (NSDictionary<NSString *, id> *)synthesizeMultiTouchPaths:(NSArray<NSArray<NSArray<NSNumber *> *> *> *)paths
                                                 durationMs:(NSInteger)durationMs
    NS_SWIFT_NAME(synthesizeMultiTouch(paths:durationMs:));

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

/// 获取当前前台应用的精确结构化信息（包含标准 bundleId、名称与 PID）
+ (NSDictionary<NSString *, id> *)foregroundApplicationInfo;

/// 按下物理按键 ("home" | "volumeUp" | "volumeDown" | "lock")
+ (NSDictionary<NSString *, id> *)pressHardwareButtonNamed:(NSString *)buttonName
    NS_SWIFT_NAME(pressHardwareButton(named:));

/// 自动定位系统画中画 (PiP) 悬浮窗并将其拖动至屏幕右侧正中间后向右边缘推藏缩小为侧边小把手
+ (NSDictionary<NSString *, id> *)autoStashPictureInPictureToRightMiddle
    NS_SWIFT_NAME(autoStashPictureInPictureToRightMiddle());

/// 将 setDriverSettings 的 waitForQuiescence / snapshotTimeoutMs 真正透传至 XCAXClient_iOS 底层参数与 _setAXTimeout:
+ (void)applyAXDriverSettingsWaitForQuiescence:(BOOL)waitForQuiescence
                             snapshotTimeoutMs:(NSInteger)timeoutMs
    NS_SWIFT_NAME(applyAXDriverSettings(waitForQuiescence:snapshotTimeoutMs:));

/// 检测指定 Bundle ID 应用是否已安装 (基于 LSApplicationWorkspace)
+ (BOOL)isApplicationInstalled:(NSString *)bundleID
    NS_SWIFT_NAME(isApplicationInstalled(_:));

/// 查询指定应用安装状态、版本号与运行态 (基于 LSApplicationProxy + 前台探测)
+ (NSDictionary<NSString *, id> *)applicationInfoForBundleID:(NSString *)bundleID
    NS_SWIFT_NAME(applicationInfo(bundleID:));

/// 主动设置设备屏幕方向 (1=竖屏, 3=左横屏, 4=右横屏)
+ (BOOL)setDeviceOrientation:(NSInteger)orientation
    NS_SWIFT_NAME(setDeviceOrientation(_:));

/// 探测设备当前是否处于锁屏/息屏状态
+ (BOOL)isDeviceScreenLocked;

/// 毫秒级无感读取系统小白点 (AssistiveTouch / 辅助触控) 真实开启状态 (基于 libAccessibility _AXSAssistiveTouchEnabled)
+ (BOOL)isAssistiveTouchEnabled;

/// 尝试通过底层 libAccessibility 符号直接切换系统小白点状态（成功生效返回 YES，受沙盒拦截未生效返回 NO 以交由设置页 Switch 自动切换）
+ (BOOL)trySetAssistiveTouchDirect:(BOOL)enabled
    NS_SWIFT_NAME(trySetAssistiveTouchDirect(_:));

@end

NS_ASSUME_NONNULL_END
