//
//  Scrcpy_RemoteApp.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/5/24.
//

import SwiftUI
import ActivityKit
import WidgetKit

@main
struct Scrcpy_RemoteApp: App {
    @StateObject private var appSettings = AppSettings()
    @StateObject private var logManager = AppLogManager.shared
    @StateObject private var schemeManager = AppSchemeManagerV2.shared
    @StateObject private var updateManager = AppUpdateManager.shared
    /// 冷启动图标动画开关键（背景与系统启动帧相同 → 无缝过渡）
    @State private var showLaunchSplash = true

    init() {
        #if DEBUG
        // DEBUG-only: JSON-RPC harness at http://<device-ip>:6321/
        // (logs, view tree, sessions/actions CRUD; GET / for method help)
        DebugHarnessServer.shared.start()
        #endif
        // Wire up the silent-audio keep-alive observer (no-op until a
        // session connects). Required because SDL's default AVAudioSession
        // category is .ambient, which iOS immediately suspends in
        // background even with UIBackgroundModes=audio.
        BackgroundKeepAliveManager.shared.setup()

        // 投屏快捷条「重启 / 关机」的执行端（监听 ObjC 侧确认后的通知）
        _ = MirrorPowerCommand.shared
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
            MainContentView()
                .environmentObject(appSettings)
                .environmentObject(schemeManager)
                .onAppear {
                    // 确保在视图显示时应用主题
                    appSettings.applyTheme()
                    
                    // 初始化日志管理器
                    initializeLogManager()
                    
                    // 初始化 Live Activity 支持
                    initializeLiveActivitySupport()

                    // 后台扫一遍局域网找手机的 adb 端口。
                    // 扫一遍网段要 1~2 秒，放在这里预热，等用户点连接时直接命中缓存，
                    // 不会让连接多等；扫不到（不在同一 WiFi）也不影响，会自然落到 frp。
                    SessionNetworking.shared.warmUpLanDiscovery()

                    // 检查有没有新构建（CI 滚动 Release 一更新这里就会弹提示）
                    // ★ 冷启动强制拉一次清单：用户「重开 App」就是想看有没有新版，
                    //   不能被节流挡住（2026-10-07 实踩：上次检查跑在新构建发布前 90 秒，
                    //   之后重开 App 全被 1 小时节流挡下，一直不弹）。
                    AppUpdateManager.shared.checkForUpdate(force: true)
                }
                // 注册通知中心观察者，监听前后台切换
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    // 当应用变为前台激活状态时应用主题
                    appSettings.applyTheme()
                    
                    // 恢复日志记录（如果设置为启用）
                    if appSettings.loggingEnabled {
                        logManager.startLogging()
                    }

                    // 回前台顺带查一次更新（内部有 1 小时节流，不会频繁请求）
                    AppUpdateManager.shared.checkForUpdate()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                    // 当应用将要进入前台时应用主题
                    appSettings.applyTheme()
                }
                // 处理 URL scheme
                .onOpenURL { url in
                    print("📱 [App] Received URL: \(url)")
                    _ = schemeManager.handleURL(url)
                }
                // 显示 scheme 连接提示
                .alert("URL Scheme Connection",
                       isPresented: $schemeManager.shouldShowConnectionAlert) {
                    Button("OK") {
                        schemeManager.shouldShowConnectionAlert = false
                    }
                } message: {
                    Text(schemeManager.connectionMessage)
                }
                // 有新构建时弹更新提示；「立即更新」唤起 TrollStore 直接装。
                // 「Download in Safari」= 不走 scheme（这台手机上 apple-magnifier 会被系统
                // 「放大器」接走）：Safari 下 IPA →「文件」里点开 → 分享 → TrollStore 安装。
                .alert("Update Available",
                       isPresented: $updateManager.shouldShowUpdateAlert) {
                    Button("Update Now") {
                        updateManager.updateNow()
                    }
                    Button("Download in Safari") {
                        updateManager.downloadInSafari()
                    }
                    Button("Later", role: .cancel) {
                        updateManager.dismiss()
                    }
                } message: {
                    Text("A new build (\(updateManager.availableBuild)) is available. Update now?")
                }
                if showLaunchSplash {
                    LaunchSplashView()
                        .transition(.opacity)
                        .zIndex(100)
                }
            }
            .onAppear {
                // 冷启动图标动画：全屏渐变背景上，白色手机淡入 + 呼吸闪烁，
                // 1.6 秒后淡出进主界面（背景与系统启动帧同图 → 无缝衔接）
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                    withAnimation(.easeOut(duration: 0.35)) { showLaunchSplash = false }
                }
            }
        }
    }
    
    private func initializeLogManager() {
        // 同步日志管理器和设置的状态
        logManager.toggleLogging(appSettings.loggingEnabled)
    }
    
    private func initializeLiveActivitySupport() {
        // 检查 Live Activity 支持
        if #available(iOS 16.1, *) {
            let authInfo = ActivityAuthorizationInfo()
            print("🎭 [App] Live Activity authorization status: \(authInfo.areActivitiesEnabled)")
            
            // 清理任何遗留的 Live Activities
            Task {
                for activity in Activity<ScrcpyLiveActivityAttributes>.activities {
                    await activity.end(dismissalPolicy: .immediate)
                    print("🧹 [App] Cleaned up orphaned Live Activity: \(activity.id)")
                }
            }
        } else {
            print("ℹ️ [App] Live Activities not available on this iOS version")
        }
    }
}

// MARK: - 冷启动动画
/// 系统启动帧只显示**全屏渐变背景**（Launch Screen.storyboard 里的 LaunchBackdrop，
/// 竖屏纵向渐变，scaleToFill 铺满任何机型）；App 起来后这里接上同一张背景，
/// 白色手机**淡入 + 呼吸闪烁**，然后整体淡出进主界面 —— 无缝衔接。
struct LaunchSplashView: View {
    @State private var phoneVisible = false
    @State private var pulse = false

    var body: some View {
        ZStack {
            Image("LaunchBackdrop")
                .resizable()
                .scaledToFill()
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .clipped()
                .ignoresSafeArea()

            Image("AppLaunchGlyph")
                .resizable()
                .scaledToFit()
                .frame(width: 200, height: 200)
                // 内层：呼吸闪烁（白色机身 1.0 ↔ 0.15）
                .opacity(pulse ? 0.15 : 1.0)
                .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: pulse)
                // 外层：出现（淡入）
                .opacity(phoneVisible ? 1.0 : 0.0)
                .animation(.easeIn(duration: 0.5), value: phoneVisible)
        }
        .onAppear {
            phoneVisible = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { pulse = true }
        }
    }
}
