//
//  UpdateChecker.swift
//  ScreenRelay
//
//  ScreenRelay 自己的热更新：拉清单（Gitee master 的 screenrelay.json → 家里镜像）
//  → 和 CFBundleVersion 对比 → 新版本就弹窗 →「在 Safari 下载」打开 IPA 链接
//  （Safari 下载完到「文件」App 里点开安装）。
//
//  构建号（CFBundleVersion）由 CI 注入 = CI run number
//  （build-screen-relay.yml 的 xcodebuild CURRENT_PROJECT_VERSION=${GITHUB_RUN_NUMBER}）。
//  清单里的 build 字段就是这个号。
//
//  节流同 Scrcpy Remote：冷启动强制拉；回前台 15 分钟内不重复拉。
//  发现的新版本会持久化 —— 没装上且没点「稍后」就每次回前台都提示。
//

import Foundation
import SwiftUI
import UIKit

final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    /// 清单通道：Gitee raw（国内直连稳，拼 ?t= 破 CDN 缓存）→ 家里镜像（需 IPv6）
    private static let giteeManifestURL = URL(string: "https://gitee.com/lazy-voice-jmy/scrcpy-remote/raw/master/screenrelay.json")!
    private static let mirrorManifestURL = URL(string: "https://home.szafx.icu:8898/screenrelay.json")!

    private static let lastCheckAtKey = "sr.update.lastCheckAt"
    private static let dismissedBuildKey = "sr.update.dismissedBuild"
    private static let pendingBuildKey = "sr.update.pendingBuild"
    private static let pendingURLKey = "sr.update.pendingURL"

    private static let minCheckInterval: TimeInterval = 900

    @Published var showAlert = false
    @Published private(set) var availableBuild = ""

    private var availableURL: URL?

    private struct Manifest: Decodable {
        let build: String
        let ipa: String?
        let ipa_cn: String?
        let ipa_gitee: String?
    }

    private var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    /// 冷启动 force=true；回前台按 15 分钟节流。
    func checkForUpdate(force: Bool = false) {
        presentPendingIfNeeded()

        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: Self.lastCheckAtKey)
        guard force || now - last >= Self.minCheckInterval else { return }
        UserDefaults.standard.set(now, forKey: Self.lastCheckAtKey)
        fetchManifest()
    }

    /// 「在 Safari 下载」：打开 IPA 链接（Safari 下载 → 文件 App 里点开 → 安装）。
    func downloadNow() {
        guard let url = availableURL else { return }
        print("[UpdateChecker] 打开 Safari 下载：\(url.absoluteString)")
        DispatchQueue.main.async {
            UIApplication.shared.open(url)
        }
    }

    /// 「稍后」：记住这个 build 不再弹（下一个新构建会再弹）。
    func dismiss() {
        if !availableBuild.isEmpty {
            UserDefaults.standard.set(availableBuild, forKey: Self.dismissedBuildKey)
        }
        showAlert = false
    }

    // MARK: - private

    private func presentPendingIfNeeded() {
        let defaults = UserDefaults.standard
        guard let pending = defaults.string(forKey: Self.pendingBuildKey), !pending.isEmpty else { return }
        if pending == currentBuild {
            clearPending()
            return
        }
        if defaults.string(forKey: Self.dismissedBuildKey) == pending { return }
        if showAlert, availableBuild == pending { return }
        availableBuild = pending
        availableURL = (defaults.string(forKey: Self.pendingURLKey)).flatMap { URL(string: $0) }
        guard availableURL != nil else { return }
        print("[UpdateChecker] 提醒：新构建 \(pending) 尚未安装")
        showAlert = true
    }

    private func clearPending() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.pendingBuildKey)
        defaults.removeObject(forKey: Self.pendingURLKey)
    }

    private func fetchManifest() {
        fetchManifestURL(Self.giteeManifestURLBusted) { [weak self] ok in
            guard let self, !ok else { return }
            self.fetchManifestURL(Self.mirrorManifestURL) { _ in }
        }
    }

    private static var giteeManifestURLBusted: URL {
        var c = URLComponents(url: giteeManifestURL, resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))]
        return c?.url ?? giteeManifestURL
    }

    private func fetchManifestURL(_ url: URL, completion: @escaping (Bool) -> Void) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self else { completion(false); return }
            guard let data, error == nil,
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
                print("[UpdateChecker] 清单源不可用（\(url.host ?? "?")：\(error?.localizedDescription ?? "解析失败")）")
                completion(false)
                return
            }
            print("[UpdateChecker] 清单源可用：\(url.host ?? "?") build=\(manifest.build)")
            self.handle(manifest)
            completion(true)
        }.resume()
    }

    private func handle(_ manifest: Manifest) {
        let defaults = UserDefaults.standard
        guard !manifest.build.isEmpty, manifest.build != currentBuild else {
            print("[UpdateChecker] 已是最新（\(currentBuild)）")
            clearPending()
            return
        }
        guard defaults.string(forKey: Self.dismissedBuildKey) != manifest.build else {
            print("[UpdateChecker] 新构建 \(manifest.build) 已被跳过，不重复提示")
            return
        }
        guard let urlStr = manifest.ipa_gitee ?? manifest.ipa_cn ?? manifest.ipa,
              let url = URL(string: urlStr) else { return }
        print("[UpdateChecker] 发现新构建：\(currentBuild) -> \(manifest.build)")
        DispatchQueue.main.async {
            defaults.set(manifest.build, forKey: Self.pendingBuildKey)
            defaults.set(urlStr, forKey: Self.pendingURLKey)
            self.availableURL = url
            self.presentPendingIfNeeded()
        }
    }
}
