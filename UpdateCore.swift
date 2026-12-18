import Foundation
import CryptoKit

enum UpdateError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }
}

struct AppVersion: Comparable {
    let text: String
    private let parts: [Int]
    init?(_ raw: String) {
        let value = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
        let pieces = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...4).contains(pieces.count),
              pieces.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              pieces.allSatisfy({ Int($0).map { $0 <= 1_000_000 } == true }) else { return nil }
        text = value
        parts = pieces.map { Int($0)! } + Array(repeating: 0, count: 4 - pieces.count)
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.parts == rhs.parts }
}

enum UpdateConfig {
    static let repository = "ryder-001/FocusBeacon"
    static let identifier = "local.yjl.FocusBeacon"
    static let appName = "焦点灯.app"
    static let executable = "FocusBeacon"
    static let helper = "UpdateInstaller"
    static let api = URL(string: "https://api.github.com/repos/ryder-001/FocusBeacon/releases/latest")!
    static let releases = URL(string: "https://github.com/ryder-001/FocusBeacon/releases/latest")!
    static let checkInterval: TimeInterval = 6 * 60 * 60
    static let requestTimeout: TimeInterval = 25
    static let downloadTimeout: TimeInterval = 180
    static let commandTimeout: TimeInterval = 30
    static let maximumArchive: Int64 = 128 * 1024 * 1024
    static let maximumExpanded = 512 * 1024 * 1024
    static let maximumOutput = 2 * 1024 * 1024
    static let redirectHosts: Set<String> = [
        "api.github.com", "github.com", "release-assets.githubusercontent.com",
        "objects.githubusercontent.com", "github-releases.githubusercontent.com"
    ]
    #if arch(arm64)
    static let architecture = "arm64"
    #else
    static let architecture = "x86_64"
    #endif

    static func allowedNetworkURL(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        return redirectHosts.contains(url.host?.lowercased() ?? "")
    }
}

struct GitHubRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: URL
        let size: Int64
        let digest: String?
    }
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let html_url: URL
    let assets: [Asset]

    func update(after current: AppVersion, architecture: String = UpdateConfig.architecture) throws -> ReleaseUpdate? {
        guard !draft, !prerelease, let version = AppVersion(tag_name) else {
            throw UpdateError.invalid("发行版不是有效的正式版本")
        }
        guard version > current else { return nil }
        let name = "FocusBeacon-\(version.text)-\(architecture).zip"
        guard let asset = assets.first(where: { $0.name == name }) else {
            throw UpdateError.invalid("发行版没有适合此 Mac 的安装包")
        }
        let expectedPath = "/\(UpdateConfig.repository)/releases/download/\(tag_name)/\(name)"
        guard asset.browser_download_url.scheme == "https", asset.browser_download_url.host == "github.com",
              asset.browser_download_url.path == expectedPath,
              asset.browser_download_url.query == nil, asset.browser_download_url.fragment == nil,
              UpdateConfig.allowedNetworkURL(asset.browser_download_url),
              asset.size > 0, asset.size <= UpdateConfig.maximumArchive,
              let digest = asset.digest, digest.hasPrefix("sha256:") else {
            throw UpdateError.invalid("发行版下载地址、大小或校验信息无效")
        }
        let hash = String(digest.dropFirst("sha256:".count)).lowercased()
        guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
            throw UpdateError.invalid("发行版缺少有效的 SHA-256 校验值")
        }
        let page = URL(string: "https://github.com/\(UpdateConfig.repository)/releases/tag/\(tag_name)")!
        return ReleaseUpdate(version: version.text, download: asset.browser_download_url,
                             releasePage: page, bytes: asset.size, sha256: hash)
    }
}

struct ReleaseUpdate: Codable {
    let version: String
    let download: URL
    let releasePage: URL
    let bytes: Int64
    let sha256: String
}

struct PreparedUpdate: Codable {
    let release: ReleaseUpdate
    let directory: URL
    var archive: URL { directory.appendingPathComponent("update.zip") }
    var app: URL { directory.appendingPathComponent("payload").appendingPathComponent(UpdateConfig.appName) }
}

struct InstallPlan: Codable {
    let parentPID: Int32
    let destination: URL
    let prepared: PreparedUpdate
    var receipt: URL { prepared.directory.appendingPathComponent("installation.json") }
    var ready: URL { prepared.directory.appendingPathComponent("installer-ready") }
}

struct InstallReceipt: Codable {
    let status: String
    let message: String
    let version: String
    let backup: URL?
}

enum UpdateFiles {
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = UpdateConfig.commandTimeout) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["LC_ALL": "C"]) { _, new in new }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let deadline = DispatchWorkItem {
            if process.isRunning {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        var output = Data()
        while true {
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            output.append(chunk)
            if output.count > UpdateConfig.maximumOutput {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
                throw UpdateError.invalid("更新工具返回的数据过大")
            }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError.invalid("更新文件检查或处理失败（\(URL(fileURLWithPath: executable).lastPathComponent)）") }
        return String(decoding: output, as: UTF8.self)
    }

    static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hasher = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verifyArchive(_ archive: URL, release: ReleaseUpdate) throws {
        let bytes = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard Int64(bytes) == release.bytes, bytes > 0,
              try sha256(archive) == release.sha256 else {
            throw UpdateError.invalid("安装包大小或 SHA-256 不一致，已拒绝安装")
        }
        let names = try run("/usr/bin/unzip", ["-Z1", archive.path])
        try validateArchiveNames(names)
        let listing = try run("/usr/bin/unzip", ["-Z", "-l", archive.path])
        guard !listing.split(separator: "\n").contains(where: { $0.hasPrefix("l") }) else {
            throw UpdateError.invalid("压缩包包含不支持的符号链接")
        }
        let totals = try run("/usr/bin/unzip", ["-Z", "-t", archive.path])
        let pattern = #"([0-9]+) bytes uncompressed"#
        let regex = try NSRegularExpression(pattern: pattern)
        guard let match = regex.firstMatch(in: totals, range: NSRange(totals.startIndex..., in: totals)),
              let range = Range(match.range(at: 1), in: totals), let expanded = Int(totals[range]),
              expanded <= UpdateConfig.maximumExpanded else {
            throw UpdateError.invalid("解压大小无法确认或超过限制")
        }
    }

    static func validateArchiveNames(_ names: String) throws {
        for name in names.split(separator: "\n", omittingEmptySubsequences: true) {
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard !name.hasPrefix("/"), !name.contains("\\"), !name.contains("\r"),
                  !name.contains("\0"), !parts.contains(".."), !parts.contains(".") else {
                throw UpdateError.invalid("压缩包包含不安全的路径")
            }
        }
    }

    static func info(_ app: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let value = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw UpdateError.invalid("应用信息文件无效")
        }
        return value
    }

    static func validateApp(_ app: URL, version: String) throws {
        let manager = FileManager.default
        let attributes = try manager.attributesOfItem(atPath: app.path)
        let metadata = try info(app)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              metadata["CFBundleIdentifier"] as? String == UpdateConfig.identifier,
              let incoming = metadata["CFBundleShortVersionString"] as? String,
              let actual = AppVersion(incoming), let expected = AppVersion(version), actual == expected,
              metadata["CFBundleExecutable"] as? String == UpdateConfig.executable,
              let minimum = metadata["LSMinimumSystemVersion"] as? String,
              let required = AppVersion(minimum) else { throw UpdateError.invalid("更新包的应用标识或版本不匹配") }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let system = AppVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")!
        guard system >= required else { throw UpdateError.invalid("新版需要更高版本的 macOS") }
        let executable = app.appendingPathComponent("Contents/MacOS/\(UpdateConfig.executable)")
        let architectures = try run("/usr/bin/lipo", ["-archs", executable.path])
        guard architectures.split(whereSeparator: { $0.isWhitespace }).contains(Substring(UpdateConfig.architecture)) else {
            throw UpdateError.invalid("新版安装包不支持此 Mac 的芯片")
        }
        _ = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
    }

    static func prepare(_ prepared: PreparedUpdate) throws {
        try verifyArchive(prepared.archive, release: prepared.release)
        try Task.checkCancellation()
        let payload = prepared.directory.appendingPathComponent("payload")
        guard !FileManager.default.fileExists(atPath: payload.path) else { throw UpdateError.invalid("更新暂存目录已存在") }
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
        _ = try run("/usr/bin/ditto", ["-x", "-k", prepared.archive.path, payload.path])
        let children = try FileManager.default.contentsOfDirectory(atPath: payload.path)
        guard children.contains(UpdateConfig.appName), Set(children).isSubset(of: [UpdateConfig.appName, "__MACOSX"]) else {
            throw UpdateError.invalid("压缩包内容不符合焦点灯安装包格式")
        }
        try Task.checkCancellation()
        try validateApp(prepared.app, version: prepared.release.version)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    static func preflight(_ destination: URL, incoming: URL) throws {
        let manager = FileManager.default
        let target = destination.standardizedFileURL
        guard target.isFileURL, target.pathExtension == "app",
              target.resolvingSymlinksInPath().path == target.path,
              !target.path.contains("/AppTranslocation/"),
              target != incoming.standardizedFileURL,
              !target.path.hasPrefix(incoming.deletingLastPathComponent().path + "/"),
              manager.isWritableFile(atPath: target.deletingLastPathComponent().path),
              manager.isWritableFile(atPath: target.path),
              try info(target)["CFBundleIdentifier"] as? String == UpdateConfig.identifier else {
            throw UpdateError.invalid("应用当前位置无法更新，请先将焦点灯安装到用户的 Applications 文件夹")
        }
    }
}

enum UpdateInstallation {
    static func replace(destination: URL, incoming: URL, version: String) throws -> URL {
        try UpdateFiles.preflight(destination, incoming: incoming)
        guard let previousText = try UpdateFiles.info(destination)["CFBundleShortVersionString"] as? String,
              let previous = AppVersion(previousText), let next = AppVersion(version), next > previous else {
            throw UpdateError.invalid("安装程序拒绝降级或重复替换同版本")
        }
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let pending = parent.appendingPathComponent(".FocusBeacon-incoming-\(UUID().uuidString).app")
        let backup = parent.appendingPathComponent(".FocusBeacon-backup-\(UUID().uuidString).app")
        defer { if manager.fileExists(atPath: pending.path) { try? manager.removeItem(at: pending) } }
        try manager.copyItem(at: incoming, to: pending)
        try UpdateFiles.validateApp(pending, version: version)
        try manager.moveItem(at: destination, to: backup)
        do { try manager.moveItem(at: pending, to: destination) }
        catch {
            try manager.moveItem(at: backup, to: destination)
            throw error
        }
        return backup
    }

    static func rollback(destination: URL, backup: URL, installedVersion: String) throws {
        let manager = FileManager.default
        guard backup.deletingLastPathComponent() == destination.deletingLastPathComponent(),
              backup.lastPathComponent.hasPrefix(".FocusBeacon-backup-"),
              try UpdateFiles.info(backup)["CFBundleIdentifier"] as? String == UpdateConfig.identifier else {
            throw UpdateError.invalid("旧版备份不符合回退条件")
        }
        let failed = destination.deletingLastPathComponent().appendingPathComponent(".FocusBeacon-failed-\(UUID().uuidString).app")
        let exists = manager.fileExists(atPath: destination.path)
        if exists {
            try UpdateFiles.validateApp(destination, version: installedVersion)
            try manager.moveItem(at: destination, to: failed)
        }
        do { try manager.moveItem(at: backup, to: destination) }
        catch {
            if exists { try? manager.moveItem(at: failed, to: destination) }
            throw error
        }
        if exists { try? manager.removeItem(at: failed) }
    }
}
