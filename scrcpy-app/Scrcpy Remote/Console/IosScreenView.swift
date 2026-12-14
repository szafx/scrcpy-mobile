//
//  IosScreenView.swift
//  Scrcpy Remote
//
//  「iOS 屏幕」查看器 —— 2026-12-07
//  看另一台非越狱 iPhone（ScreenRelay 发送端）的屏幕。
//
//  链路：iPhone 发送端(ReplayKit 广播扩展) → 家里中继 tools/ios-screen-relay.py
//        (HTTP :8911, MJPEG) → 本页 WKWebView。
//  两条到达中继的路：
//    · 直连：http://home.szafx.icu:8911（家里公网 IPv6）
//    · 经 Tailscale：App 内置 tsnet 转发 127.0.0.1:2811x → 100.98.108.55:8911
//

import SwiftUI
import WebKit

struct IosScreenView: View {

    @AppStorage("iosScreen.host") private var host: String = "home.szafx.icu"
    @AppStorage("iosScreen.port") private var port: String = "8911"
    @AppStorage("iosScreen.token") private var token: String = ""
    @AppStorage("iosScreen.device") private var device: String = ""
    @AppStorage("iosScreen.useTailscale") private var useTailscale: Bool = false

    @State private var devices: [String] = []
    @State private var loadingDevices = false
    @State private var status: String = ""
    @State private var preparing = false
    @State private var playerTarget: PlayerTarget?
    @State private var activeForward: ForwardKey?

    private struct PlayerTarget: Identifiable {
        let id = UUID()
        let url: URL
    }

    private struct ForwardKey: Equatable {
        let addr: String
        let remotePort: Int
        let localPort: Int
    }

    var body: some View {
        Form {
            Section {
                TextField("中继主机", text: $host)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                TextField("端口", text: $port)
                    .keyboardType(.numberPad)
                TextField("token", text: $token)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                Toggle("经 Tailscale（内置 tsnet）", isOn: $useTailscale)
            } header: {
                Text("中继")
            } footer: {
                Text("中继 = 家里电脑上的 tools/ios-screen-relay.py。\n开 Tailscale：经 App 内置 tsnet 转发到 100.98.108.55；不开：直连主机名（需要 IPv6 可达）。")
            }

            Section {
                Button {
                    loadDevices()
                } label: {
                    HStack(spacing: 6) {
                        if loadingDevices { ProgressView() }
                        Text(loadingDevices ? "查询中…" : "刷新在线设备")
                    }
                }
                .disabled(loadingDevices || token.isEmpty)

                if !devices.isEmpty {
                    Picker("在线设备", selection: $device) {
                        ForEach(devices, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                } else {
                    TextField("设备名（发送端的 iPhone 名称）", text: $device)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }

                if !status.isEmpty {
                    Text(status)
                        .font(.footnote)
                        .foregroundColor(Theme.secondaryText)
                }
            } header: {
                Text("设备")
            }

            Section {
                Button {
                    startWatching()
                } label: {
                    HStack(spacing: 8) {
                        if preparing { ProgressView() }
                        Image(systemName: "play.rectangle.fill")
                        Text(preparing ? "连接中…" : "观看屏幕")
                    }
                }
                .disabled(preparing || token.isEmpty || device.isEmpty)
            } footer: {
                Text("发送端：目标 iPhone 上安装 ScreenRelay（ReplayKit 广播扩展），点它的「开始广播」。")
            }
        }
        .navigationTitle("iOS 屏幕")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $playerTarget) { target in
            IosScreenPlayer(url: target.url) {
                playerTarget = nil
                stopForwardIfNeeded()
            }
        }
        .onDisappear {
            stopForwardIfNeeded()
        }
    }

    // MARK: - 设备列表

    private func loadDevices() {
        guard !token.isEmpty else { status = "先填 token"; return }
        loadingDevices = true
        status = ""

        let base = useTailscale ? "100.98.108.55" : host
        let urlString = "http://\(base):\(port)/devices?k=\(token)"

        if useTailscale {
            TailscaleManager.shared.httpGetViaTailnet(url: urlString) { data in
                DispatchQueue.main.async {
                    loadingDevices = false
                    handleDevices(data)
                }
            }
        } else {
            guard let url = URL(string: urlString) else {
                loadingDevices = false
                status = "地址不合法"
                return
            }
            URLSession.shared.dataTask(with: url) { data, _, err in
                DispatchQueue.main.async {
                    loadingDevices = false
                    if let err {
                        status = "请求失败：\(err.localizedDescription)"
                        return
                    }
                    handleDevices(data)
                }
            }.resume()
        }
    }

    private func handleDevices(_ data: Data?) {
        guard let data,
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            status = "拿不到设备列表（中继不可达 / token 错）"
            return
        }
        let names = arr.compactMap { $0["name"] as? String }
        devices = names
        if names.isEmpty {
            status = "中继在线，但没有发送端在推流（先在目标 iPhone 上开 ScreenRelay 广播）"
        } else {
            status = "在线 \(names.count) 台"
            if device.isEmpty || !names.contains(device) { device = names[0] }
        }
    }

    // MARK: - 观看

    private func startWatching() {
        let dev = device.isEmpty ? (devices.first ?? "") : device
        guard !dev.isEmpty else { return }
        guard let portInt = Int(port), portInt > 0 else {
            status = "端口不对"
            return
        }
        preparing = true
        status = ""

        if useTailscale {
            _ = TailscaleManager.shared.ensureConnected()
            Task { await waitAndForward(dev: dev, port: portInt) }
        } else {
            preparing = false
            if let url = watchURL(base: host, port: portInt, dev: dev) {
                playerTarget = PlayerTarget(url: url)
            } else {
                status = "地址不合法"
            }
        }
    }

    @MainActor
    private func waitAndForward(dev: String, port portInt: Int) async {
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if TailscaleManager.shared.isConnected() { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard TailscaleManager.shared.isConnected() else {
            preparing = false
            status = "Tailscale 没连上（tsnet 未就绪）"
            return
        }

        stopForwardIfNeeded()

        let remoteAddr = "100.98.108.55"
        var localPort = 0
        for candidate in 28111...28130 where TailscaleManager.shared.startForward(
            remoteAddr: remoteAddr, remotePort: portInt, localPort: candidate) {
            localPort = candidate
            break
        }
        guard localPort != 0 else {
            preparing = false
            status = "端口转发失败：\(TailscaleManager.shared.getLastError() ?? "未知")"
            return
        }
        activeForward = ForwardKey(addr: remoteAddr, remotePort: portInt, localPort: localPort)
        preparing = false

        if let url = watchURL(base: "127.0.0.1", port: localPort, dev: dev) {
            playerTarget = PlayerTarget(url: url)
        } else {
            status = "地址不合法"
        }
    }

    private func watchURL(base: String, port portInt: Int, dev: String) -> URL? {
        let encoded = dev.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? dev
        return URL(string: "http://\(base):\(portInt)/watch/\(encoded)?k=\(token)")
    }

    private func stopForwardIfNeeded() {
        if let f = activeForward {
            _ = TailscaleManager.shared.stopForward(remoteAddr: f.addr,
                                                    remotePort: f.remotePort,
                                                    localPort: f.localPort)
            activeForward = nil
        }
    }
}

// MARK: - 播放页（WKWebView 看 MJPEG）

struct IosScreenPlayer: View {
    let url: URL
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            IosScreenWebView(url: url)
                .ignoresSafeArea()
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 30))
                    .foregroundColor(.white.opacity(0.85))
                    .padding(14)
            }
            .buttonStyle(.plain)
        }
    }
}

struct IosScreenWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.isOpaque = false
        view.backgroundColor = .black
        view.scrollView.isScrollEnabled = false
        view.scrollView.backgroundColor = .black
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
