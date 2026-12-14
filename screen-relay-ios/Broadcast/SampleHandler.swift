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
//  配置编译期写死在 Info.plist：SRHost / SRPort / SRToken / SRDevice（空=UIDevice 名）。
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

    // MARK: - 状态

    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let netQueue = DispatchQueue(label: "screenrelay.net")
    private var connection: NWConnection?
    private var ready = false
    private var sending = false
    private var lastFrameTime: CFTimeInterval = 0
    private var lastConnectAttempt: CFTimeInterval = 0

    // MARK: - RPBroadcastSampleHandler

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        NSLog("[ScreenRelay] broadcast started -> \(host):\(port) device=\(device)")
        ensureConnection()
    }

    override func broadcastFinished() {
        NSLog("[ScreenRelay] broadcast finished")
        netQueue.async { [weak self] in
            self?.ready = false
            self?.connection?.cancel()
            self?.connection = nil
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

    // MARK: - 网络

    private func ensureConnection() {
        netQueue.async { [weak self] in
            guard let self, self.connection == nil else { return }
            let now = CACurrentMediaTime()
            if now - self.lastConnectAttempt < 2 { return }
            self.lastConnectAttempt = now

            guard let nwPort = NWEndpoint.Port(rawValue: self.port) else { return }
            let conn = NWConnection(host: NWEndpoint.Host(self.host), port: nwPort, using: .tcp)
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
