//
//  ScreenRelayApp.swift
//  ScreenRelay
//
//  被控端（发送端）：把本机屏幕通过 ReplayKit 广播扩展发到家里的中继（ios-screen-relay）。
//  接收端：Scrcpy Remote 的「iOS 屏幕」页（WKWebView 看 MJPEG）。
//

import SwiftUI

@main
struct ScreenRelayApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
