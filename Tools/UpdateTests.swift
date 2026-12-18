import Foundation

@main struct UpdateTests {
    static func require(_ value: @autoclosure () throws -> Bool) rethrows {
        let result = try value()
        precondition(result)
    }

    static func rejected(_ label: String, _ action: () throws -> Void) {
        do { try action(); fatalError("未拒绝：" + label) }
        catch {}
    }

    static func main() async throws {
        precondition(AppVersion("1.10.0")! > AppVersion("1.9.9")!)
        precondition(AppVersion("v1.9") == AppVersion("1.9.0"))
        for value in ["", "1", "1..9", "1.9-rc1", "../1.9", "1.9/../", "1.9999999999999999999"] {
            precondition(AppVersion(value) == nil)
        }
        let asset = GitHubRelease.Asset(name: "FocusBeacon-1.9.0-arm64.zip",
            browser_download_url: URL(string: "https://github.com/ryder-001/FocusBeacon/releases/download/v1.9.0/FocusBeacon-1.9.0-arm64.zip")!,
            size: 100, digest: "sha256:" + String(repeating: "a", count: 64))
        let release = GitHubRelease(tag_name: "v1.9.0", draft: false, prerelease: false,
                                    html_url: UpdateConfig.releases, assets: [asset])
        try require(try release.update(after: AppVersion("1.9.0")!) == nil)
        try require(try release.update(after: AppVersion("1.8.4")!, architecture: "arm64")?.version == "1.9.0")
        rejected("不匹配架构") { _ = try release.update(after: AppVersion("1.8.4")!, architecture: "x86_64") }
        let bad = GitHubRelease.Asset(name: asset.name, browser_download_url: URL(string: "https://example.com/fake.zip")!,
                                      size: 100, digest: asset.digest)
        let wrongHost = GitHubRelease(tag_name: "v1.9.0", draft: false, prerelease: false,
                                      html_url: UpdateConfig.releases, assets: [bad])
        rejected("其他下载源") { _ = try wrongHost.update(after: AppVersion("1.8.4")!, architecture: "arm64") }
        for digest in [nil, "sha256:bad"] as [String?] {
            let missing = GitHubRelease.Asset(name: asset.name, browser_download_url: asset.browser_download_url,
                                               size: asset.size, digest: digest)
            let unverified = GitHubRelease(tag_name: "v1.9.0", draft: false, prerelease: false,
                                           html_url: UpdateConfig.releases, assets: [missing])
            rejected("缺少完整校验信息") { _ = try unverified.update(after: AppVersion("1.8.4")!, architecture: "arm64") }
        }
        let beta = GitHubRelease(tag_name: "v1.9.0", draft: false, prerelease: true,
                                 html_url: UpdateConfig.releases, assets: [asset])
        rejected("预发布版本") { _ = try beta.update(after: AppVersion("1.8.4")!) }
        precondition(!UpdateConfig.allowedNetworkURL(URL(string: "http://github.com/file")))
        precondition(!UpdateConfig.allowedNetworkURL(URL(string: "https://github.com.evil.example/file")))
        precondition(!UpdateConfig.allowedNetworkURL(URL(string: "https://user:password@github.com/file")))
        for name in ["../evil", "/tmp/evil", "app/../evil", "app/./evil", "app/..\\evil"] {
            rejected("压缩包路径") { try UpdateFiles.validateArchiveNames(name) }
        }
        try UpdateFiles.validateArchiveNames("焦点灯.app/Contents/Info.plist\n__MACOSX/metadata")
        print("通过：版本比较、正式版与架构筛选、下载源限制、路径穿越拒绝。")

        guard CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--live" else { return }
        let directory = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
        let oldApp = URL(fileURLWithPath: CommandLine.arguments[3]).standardizedFileURL
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        let network = UpdateTransport()
        let latest = try await network.latest()
        guard let update = try latest.update(after: AppVersion("1.0.0")!, architecture: UpdateConfig.architecture) else {
            fatalError("缺少可测试的正式版")
        }
        let job = directory.appendingPathComponent("download")
        try manager.createDirectory(at: job, withIntermediateDirectories: false)
        let prepared = PreparedUpdate(release: update, directory: job)
        try await network.download(update, to: prepared.archive)
        try UpdateFiles.prepare(prepared)
        print("真实下载及验证通过", update.version, update.sha256)
        let installed = directory.appendingPathComponent("Installed")
        try manager.createDirectory(at: installed, withIntermediateDirectories: false)
        let destination = installed.appendingPathComponent(UpdateConfig.appName)
        try manager.copyItem(at: oldApp, to: destination)
        let oldVersion = try UpdateFiles.info(destination)["CFBundleShortVersionString"] as! String
        let backup = try UpdateInstallation.replace(destination: destination, incoming: prepared.app, version: update.version)
        try require(try UpdateFiles.info(destination)["CFBundleShortVersionString"] as? String == update.version)
        try require(try UpdateFiles.info(backup)["CFBundleShortVersionString"] as? String == oldVersion)
        try UpdateInstallation.rollback(destination: destination, backup: backup, installedVersion: update.version)
        try require(try UpdateFiles.info(destination)["CFBundleShortVersionString"] as? String == oldVersion)
        rejected("相同版本替换") { _ = try UpdateInstallation.replace(destination: destination, incoming: oldApp, version: oldVersion) }
        let corrupted = directory.appendingPathComponent("Corrupted.app")
        try manager.copyItem(at: prepared.app, to: corrupted)
        let binary = corrupted.appendingPathComponent("Contents/MacOS/FocusBeacon")
        let handle = try FileHandle(forWritingTo: binary)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("changed".utf8))
        try handle.close()
        rejected("损坏包覆盖原件") { _ = try UpdateInstallation.replace(destination: destination, incoming: corrupted, version: update.version) }
        try require(try UpdateFiles.info(destination)["CFBundleShortVersionString"] as? String == oldVersion)
        let badRelease = ReleaseUpdate(version: update.version, download: update.download, releasePage: update.releasePage,
                                       bytes: update.bytes, sha256: String(repeating: "0", count: 64))
        rejected("哈希不匹配") { try UpdateFiles.verifyArchive(prepared.archive, release: badRelease) }
        print("通过：隔离目录实际替换与回退、保留旧版、拒绝同版本及损坏安装包。未启动或替换正在使用的应用。")
    }
}
