//
//  SampleHandler.swift
//  ScreenRelayBroadcast
//
//  ReplayKit 广播扩展（被控端）：收到整机屏幕的 CMSampleBuffer →
//  降采样到宽 540 → JPEG(q=0.5) → NWConnection 发到家里中继（TCP 8912）。
//
//  协议（见 tools/ios-screen-relay.py）：
//    握手:  "PUBLISH <token> <device>\n"
//    帧:    [len BE32][JPEG] [len BE32][JPEG] ...
//
//  ★ 传输（2026-12-17 起有两条路）：
//    - 内置 tsnet（SRTailscale=1）：扩展进程自己加入 tailnet，把中继
//      100.98.108.55:8912 经 tsnet_start_forward 转到 127.0.0.1:SRLocalPort，
//      然后照常连本地口。家里 WiFi 下 tailscale 走直连（≈局域网），没 IPv6 的网络也能用。
//    - 直连（回退）：NWConnection 直接拨 SRHost:SRPort（home.szafx.icu:8912，要 IPv6）。
//      tsnet 失败或 ~25 秒连不上就回退到这条。
//
//  配置编译期写死在 Info.plist：SRHost / SRPort / SRToken / SRDevice（空=UIDevice 名）
//  + SRTailscale / SRTSAuthKey / SRTSHost / SRTSPort / SRLocalPort。
//

import ReplayKit
import UIKit
import CoreImage
import Network

final class SampleHandler: RPBroadcastSampleHandler {

    // MARK: - 配置

    private let host: String = (Bundle.main.object(forInfoDictionaryKey: "SRHost") as? String) ?? "home.szafx.icu"
    private let port: UInt16 = {
        let v = Bundle.main.object(forInfoDictionaryKey: "SRPort")
        if let s = v as? String, let n = UInt16(s) { return n }
        if let n = v as? NSNumber { return n.uint16Value }
        return 8912
    }()
    private let token: String = (Bundle.main.object(forInfoDictionaryKey: "SRToken") as? String) ?? ""
    private let device: String = {
        let configured = (Bundle.main.object(forInfoDictionaryKey: "SRDevice") as? String) ?? ""
        if !configured.isEmpty { return configured }
        let name = UIDevice.current.name
        let cleaned = name
            .map { $0.isWhitespace ? "-" : $0 }
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let s = String(cleaned)
        return s.isEmpty ? "iphone" : String(s.prefix(40))
    }()

    // 内置 tsnet（尾巴）配置
    private let useTailscale: Bool = {
        let v = Bundle.main.object(forInfoDictionaryKey: "SRTailscale")
        if let s = v as? String { return s == "1" || s.lowercased() == "true" }
        if let n = v as? NSNumber { return n.boolValue }
        return false
    }()
    private let tsAuthKey: String = (Bundle.main.object(forInfoDictionaryKey: "SRTSAuthKey") as? String) ?? ""
    private let tsHost: String = (Bundle.main.object(forInfoDictionaryKey: "SRTSHost") as? String) ?? "100.98.108.55"
    private let tsPort: UInt16 = {
        let v = Bundle.main.object(forInfoDictionaryKey: "SRTSPort")
        if let s = v as? String, let n = UInt16(s) { return n }
        if let n = v as? NSNumber { return n.uint16Value }
        return 8912
    }()
    private let localForwardPort: UInt16 = {
        let v = Bundle.main.object(forInfoDictionaryKey: "SRLocalPort")
        if let s = v as? String, let n = UInt16(s) { return n }
        if let n = v as? NSNumber { return n.uint16Value }
        return 39112
    }()

    // MARK: - 状态

    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let netQueue = DispatchQueue(label: "screenrelay.net")
    private var connection: NWConnection?
    private var ready = false
    private var sending = false
    private var lastFrameTime: CFTimeInterval = 0
    private var lastConnectAttempt: CFTimeInterval = 0
    private var tsnetConfigured = false
    private var tsnetStartedAt: CFTimeInterval = 0
    private var tsnetGaveUp = false
    private var forwardStarted = false

    // MARK: - RPBroadcastSampleHandler

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        NSLog("[ScreenRelay] broadcast started -> \(host):\(port) device=\(device) tailscale=\(useTailscale)")
        netQueue.async { [weak self] in self?.setupTsnetIfNeeded() }
        ensureConnection()
    }

    override func broadcastFinished() {
        NSLog("[ScreenRelay] broadcast finished")
        netQueue.async { [weak self] in
            self?.ready = false
            self?.connection?.cancel()
            self?.connection = nil
            if self?.forwardStarted == true {
                _ = tsnet_stop_all_forwards()
                self?.forwardStarted = false
            }
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }

        let now = CACurrentMediaTime()
        if now - lastFrameTime < 0.33 { return }   // ~3 fps
        lastFrameTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        ensureConnection()

        autoreleasepool {
            if let jpeg = Self.makeJPEG(from: pixelBuffer, context: ciContext) {
                sendFrame(jpeg)
            }
        }
    }

    // MARK: - 图像

    private static func makeJPEG(from pixelBuffer: CVPixelBuffer, context: CIContext) -> Data? {
        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ci.extent
        guard extent.width > 1 else { return nil }

        let targetWidth = 540
        let targetHeight = max(1, Int(CGFloat(targetWidth) * extent.height / extent.width))

        guard let cg = context.createCGImage(ci, from: extent) else { return nil }
        guard let ctx = CGContext(data: nil,
                                  width: targetWidth,
                                  height: targetHeight,
                                  bitsPerComponent: 8,
                                  bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = ctx.makeImage() else { return nil }
        return UIImage(cgImage: scaled).jpegData(compressionQuality: 0.5)
    }

    // MARK: - 内置 tsnet

    /// 配好 tsnet 并异步发起连接（是否连上由 ensureConnection 里的状态轮询看）。
    private func setupTsnetIfNeeded() {
        guard useTailscale, !tsnetConfigured else { return }
        tsnetConfigured = true
        guard !tsAuthKey.isEmpty, tsAuthKey != "__TS_AUTHKEY__" else {
            NSLog("[ScreenRelay] SRTSAuthKey 没注入 —— 跳过 tsnet，直连")
            return
        }
        // state dir：扩展自己的沙盒（节点私钥/状态持久化；之后的连接不再消耗 authkey）
        let base = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first
            ?? NSTemporaryDirectory()
        let stateDir = base + "/tsnet"
        try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        _ = stateDir.withCString { tsnet_update_state_dir(UnsafeMutablePointer(mutating: $0)) }
        _ = tsAuthKey.withCString { update_tsnet_auth_key(UnsafeMutablePointer(mutating: $0)) }
        let hn = "screenrelay-" + String(device.prefix(12))
        _ = hn.withCString { tsnet_update_hostname(UnsafeMutablePointer(mutating: $0)) }
        tsnetStartedAt = CACurrentMediaTime()
        tsnet_connect_async()
        NSLog("[ScreenRelay] tsnet connecting… hostname=\(hn) 中继=\(tsHost):\(tsPort) 本地口=\(localForwardPort)")
    }

    // MARK: - 网络

    private func ensureConnection() {
        netQueue.async { [weak self] in
            guard let self, self.connection == nil else { return }
            let now = CACurrentMediaTime()
            if now - self.lastConnectAttempt < 2 { return }
            self.lastConnectAttempt = now

            // 内置 tsnet：等它连上 → 起本地转发 → 连 127.0.0.1:SRLocalPort（数据走 tailnet，
            // 家里 WiFi 下是直连≈局域网）。失败 / ~25 秒没连上 → 回退直连 SRHost:SRPort。
            var targetHost = self.host
            var targetPort = self.port
            if self.useTailscale && self.tsnetConfigured && !self.tsnetGaveUp {
                let st = tsnet_get_connect_status()
                if st == 1 {
                    if !self.forwardStarted {
                        let ok = self.tsHost.withCString {
                            tsnet_start_forward(UnsafeMutablePointer(mutating: $0), Int32(self.tsPort), Int32(self.localForwardPort)) == 0
                        }
                        self.forwardStarted = ok
                        NSLog("[ScreenRelay] tsnet connected，start_forward ok=\(ok) local=\(self.localForwardPort)")
                    }
                    if self.forwardStarted {
                        targetHost = "127.0.0.1"
                        targetPort = self.localForwardPort
                    }
                } else if st == -1 || now - self.tsnetStartedAt > 25 {
                    self.tsnetGaveUp = true
                    NSLog("[ScreenRelay] tsnet 不可用（status=\(st)），回退直连 \(self.host):\(self.port)")
                } else {
                    // tsnet 还在连 —— 先别拨直连；1 秒后再看（不依赖有没有新帧）
                    self.netQueue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.ensureConnection() }
                    return
                }
            }

            guard let nwPort = NWEndpoint.Port(rawValue: targetPort) else { return }
            let conn = NWConnection(host: NWEndpoint.Host(targetHost), port: nwPort, using: .tcp)
            self.connection = conn
            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.ready = true
                    let hello = "PUBLISH \(self.token) \(self.device)\n"
                    conn.send(content: hello.data(using: .utf8), completion: .contentProcessed { _ in })
                    NSLog("[ScreenRelay] connected to relay")
                case .failed, .cancelled, .waiting:
                    self.ready = false
                    conn.cancel()
                    self.connection = nil
                default:
                    break
                }
            }
            conn.start(queue: self.netQueue)
        }
    }

    private func sendFrame(_ jpeg: Data) {
        netQueue.async { [weak self] in
            guard let self, self.ready, let conn = self.connection else { return }
            if self.sending { return }   // 背压：上一帧未发完就丢这帧
            self.sending = true

            var be = UInt32(jpeg.count).bigEndian
            var payload = Data(bytes: &be, count: 4)
            payload.append(jpeg)

            conn.send(content: payload, completion: .contentProcessed { [weak self] _ in
                self?.sending = false
            })
        }
    }
}
