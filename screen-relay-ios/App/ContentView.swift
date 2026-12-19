//
//  ContentView.swift
//  ScreenRelay
//
//  界面只有一个按钮（系统广播选择器）+ 说明。
//  点按钮 → 系统弹「开始直播」→ 启动 ScreenRelayBroadcast 扩展 →
//  扩展把整机屏幕帧发到中继（host/port/token 编译期写死在扩展的 Info.plist 里）。
//

import SwiftUI
import ReplayKit

struct ContentView: View {

    @ObservedObject private var updateChecker = UpdateChecker.shared
    @Environment(\.scenePhase) private var scenePhase

    private var host: String {
        (Bundle.main.object(forInfoDictionaryKey: "SRPublicHost") as? String) ?? "home.szafx.icu"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("把本机屏幕实时发到家里的中继。\n接收端：另一台 iPhone 上的 Scrcpy Remote → Console →「iOS 屏幕」。")
                        .font(.footnote)
                }

                Section {
                    BroadcastPickerView()
                        .frame(height: 56)
                } footer: {
                    Text("点上面的按钮 → 系统弹窗「开始直播」→ 确认。\n之后切到任何 App，屏幕都会持续发送。\n停止：再点按钮选「停止」或点顶部红色状态条。")
                }

                Section("发送路径（自动）") {
                    Text("① 内置 Tailscale（优先）：进 tailnet 后发到 100.98.108.55:8912 —— 在家 WiFi 下走局域网直连，没有 IPv6 的网络也能用。")
                        .font(.footnote)
                    Text("② 直连中继（回退）：\(host):8912 —— tsnet 连不上时（约 25 秒）自动切换。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section("说明") {
                    Text("中继：\(host) · 此构建含内置 Tailscale（2026-12-17）")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("这是越狱/侧载用的未签名构建；广播扩展能不能跑取决于安装环境（LiveContainer 可能不支持扩展，需正常侧载安装）。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("ScreenRelay")
            // 热更新：有新版就弹窗 →「在 Safari 下载」→ 文件 App 里点开安装
            .alert("发现新版本 \(updateChecker.availableBuild)", isPresented: $updateChecker.showAlert) {
                Button("在 Safari 下载") { updateChecker.downloadNow() }
                Button("稍后", role: .cancel) { updateChecker.dismiss() }
            } message: {
                Text("当前构建 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?")。点「在 Safari 下载」后到「文件」里点开安装。")
            }
            .onAppear { updateChecker.checkForUpdate(force: true) }
            .onChange(of: scenePhase) { phase in
                if phase == .active { updateChecker.checkForUpdate() }
            }
        }
    }
}

/// 系统广播选择器（ReplayKit 官方组件）
struct BroadcastPickerView: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 320, height: 56))
        picker.preferredExtension = "com.mobile.screenrelay.broadcast"
        picker.showsMicrophoneButton = false
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
}
