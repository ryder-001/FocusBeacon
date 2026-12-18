import Cocoa

final class UpdateNetworkPolicy: NSObject, URLSessionTaskDelegate, URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(UpdateConfig.allowedNetworkURL(request.url) ? request : nil)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > UpdateConfig.maximumArchive || totalBytesExpectedToWrite > UpdateConfig.maximumArchive {
            downloadTask.cancel()
        }
    }
}

final class UpdateTransport {
    private let session: URLSession
    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = UpdateConfig.requestTimeout
        configuration.timeoutIntervalForResource = UpdateConfig.downloadTimeout
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: UpdateNetworkPolicy(), delegateQueue: nil)
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("FocusBeacon", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        return request
    }

    private func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, UpdateConfig.allowedNetworkURL(http.url) else {
            throw UpdateError.invalid("GitHub 返回了无效响应或下载被重定向到未允许的地址")
        }
        if http.statusCode == 403, http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
            throw UpdateError.invalid("GitHub 匿名请求达到限额，请稍后重试")
        }
        guard http.statusCode == 200 else {
            throw UpdateError.invalid("GitHub 访问失败（HTTP \(http.statusCode)），请稍后重试")
        }
    }

    func latest() async throws -> GitHubRelease {
        do {
            let (data, response) = try await session.data(for: request(UpdateConfig.api))
            try validate(response)
            guard data.count <= UpdateConfig.maximumOutput else { throw UpdateError.invalid("GitHub 返回的数据过大") }
            return try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            return try await latestFromPublicPage()
        }
    }

    private func latestFromPublicPage() async throws -> GitHubRelease {
        // 共享网络可能耗尽匿名 API 配额，公开发行页及校验附件仍可访问。
        let (pageData, response) = try await session.data(for: request(UpdateConfig.releases))
        try validate(response)
        guard pageData.count <= UpdateConfig.maximumOutput, let page = response.url,
              page.host == "github.com",
              page.path.hasPrefix("/" + UpdateConfig.repository + "/releases/tag/"),
              page.pathComponents.count == 6,
              let tag = page.pathComponents.last, let version = AppVersion(tag) else {
            throw UpdateError.invalid("无法从 GitHub 最新正式版页面确认版本")
        }
        let name = "FocusBeacon-\(version.text)-\(UpdateConfig.architecture).zip"
        let base = "https://github.com/\(UpdateConfig.repository)/releases/download/\(tag)/"
        let checksumURL = URL(string: base + "SHA256SUMS.txt")!
        let (checksums, checksumResponse) = try await session.data(for: request(checksumURL))
        try validate(checksumResponse)
        guard checksums.count <= 64 * 1024, let text = String(data: checksums, encoding: .utf8) else {
            throw UpdateError.invalid("发行版校验文件无效")
        }
        let digest = text.split(whereSeparator: { $0.isNewline }).compactMap { line -> String? in
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            guard parts.count == 2, parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "*")) == name,
                  parts[0].count == 64, parts[0].allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            return String(parts[0]).lowercased()
        }.first
        guard let digest else { throw UpdateError.invalid("校验文件未包含此 Mac 对应的安装包") }
        let download = URL(string: base + name)!
        var head = request(download)
        head.httpMethod = "HEAD"
        let (_, header) = try await session.data(for: head)
        try validate(header)
        guard header.expectedContentLength > 0, header.expectedContentLength <= UpdateConfig.maximumArchive else {
            throw UpdateError.invalid("无法确认安装包大小")
        }
        let asset = GitHubRelease.Asset(name: name, browser_download_url: download,
                                        size: header.expectedContentLength, digest: "sha256:" + digest)
        return GitHubRelease(tag_name: tag, draft: false, prerelease: false, html_url: page, assets: [asset])
    }

    func download(_ update: ReleaseUpdate, to destination: URL) async throws {
        let (temporary, response) = try await session.download(for: request(update.download))
        try validate(response)
        try Task.checkCancellation()
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard Int64(size) == update.bytes else { throw UpdateError.invalid("安装包下载不完整") }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}

@MainActor
final class Updater {
    static let automaticKey = "automaticUpdates"
    private static let checkedKey = "lastSuccessfulUpdateCheck"
    private static let pendingKey = "pendingUpdateDirectory"
    private static let acknowledgedKey = "acknowledgedUpdateReceipt"
    private let defaults: UserDefaults
    private let transport = UpdateTransport()
    let currentVersion: String
    let root: URL
    private var timer: Timer?
    private var task: Task<Void, Never>?
    private(set) var prepared: PreparedUpdate?
    private(set) var message = "尚未检查更新"
    private(set) var installationNotice: String?
    var onChange: (() -> Void)?
    var isBusy: Bool { task != nil }

    init(defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        self.defaults = defaults
        currentVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0"
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(UpdateConfig.identifier).appendingPathComponent("Updates")
        defaults.register(defaults: [Self.automaticKey: true])
    }

    func start() {
        readInstallationReceipt()
        let timer = Timer(timeInterval: UpdateConfig.checkInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.automaticCheck() }
        }
        timer.tolerance = 60
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        Task { [weak self] in
            guard let self else { return }
            await restorePrepared()
            automaticCheck()
        }
    }

    private func automaticCheck() {
        guard defaults.bool(forKey: Self.automaticKey) else { return }
        let previous = defaults.object(forKey: Self.checkedKey) as? Date ?? .distantPast
        if Date().timeIntervalSince(previous) >= UpdateConfig.checkInterval { check() }
    }

    func setAutomatic(_ value: Bool) {
        defaults.set(value, forKey: Self.automaticKey)
        if value { check() }
        else { cancel() }
        onChange?()
    }

    func cancel() { task?.cancel() }

    func check() {
        guard task == nil, let current = AppVersion(currentVersion) else { return }
        message = "正在检查 GitHub 更新…"
        task = Task { [weak self] in
            guard let self else { return }
            defer { task = nil; onChange?() }
            var staging: URL?
            do {
                let release = try await transport.latest()
                try Task.checkCancellation()
                defaults.set(Date(), forKey: Self.checkedKey)
                guard let update = try release.update(after: current) else {
                    message = "当前无需更新（已安装 \(currentVersion)）"
                    return
                }
                if let prepared, AppVersion(prepared.release.version) == AppVersion(update.version) {
                    message = "\(update.version) 已下载，可安装并重启"
                    return
                }
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                staging = directory
                message = "正在下载 \(update.version)…"
                onChange?()
                let pending = PreparedUpdate(release: update, directory: directory)
                try await transport.download(update, to: pending.archive)
                message = "正在校验 \(update.version)…"
                onChange?()
                let job = Task.detached { try UpdateFiles.prepare(pending) }
                try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
                try Task.checkCancellation()
                try UpdateFiles.write(pending, to: root.appendingPathComponent("prepared.json"))
                prepared = pending
                staging = nil
                message = "\(update.version) 已下载，可安装并重启"
            } catch {
                message = Task.isCancelled ? "已取消更新操作" : "更新失败：" + error.localizedDescription
            }
            if let staging, staging.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path {
                try? FileManager.default.removeItem(at: staging)
            }
        }
        onChange?()
    }

    private func restorePrepared() async {
        let file = root.appendingPathComponent("prepared.json")
        guard let data = try? Data(contentsOf: file),
              let candidate = try? JSONDecoder().decode(PreparedUpdate.self, from: data),
              candidate.directory.isFileURL,
              candidate.directory.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              let version = AppVersion(candidate.release.version), let current = AppVersion(currentVersion), version > current else { return }
        do {
            try await Task.detached {
                try UpdateFiles.verifyArchive(candidate.archive, release: candidate.release)
                try UpdateFiles.validateApp(candidate.app, version: candidate.release.version)
            }.value
            guard task == nil else { return }
            prepared = candidate
            message = "\(candidate.release.version) 已下载，可安装并重启"
            onChange?()
        } catch { message = "上次暂存的更新已失效，请重新检查"; onChange?() }
    }

    private func readInstallationReceipt() {
        guard let path = defaults.string(forKey: Self.pendingKey) else { return }
        let directory = URL(fileURLWithPath: path).standardizedFileURL
        guard directory.deletingLastPathComponent().path == root.standardizedFileURL.path,
              let data = try? Data(contentsOf: directory.appendingPathComponent("installation.json")),
              let receipt = try? JSONDecoder().decode(InstallReceipt.self, from: data) else { return }
        let key = path + "/" + receipt.status
        guard defaults.string(forKey: Self.acknowledgedKey) != key else { return }
        installationNotice = receipt.message
        if receipt.status == "installed", !AXIsProcessTrusted() {
            installationNotice = "已更新至 \(currentVersion)，请重新开启辅助功能以恢复中英文提示"
        }
        defaults.set(key, forKey: Self.acknowledgedKey)
    }

    func install() {
        guard task == nil, let prepared else { return }
        let alert = NSAlert()
        alert.messageText = "安装焦点灯 \(prepared.release.version)？"
        alert.informativeText = "将退出并重新打开焦点灯，保留当前设置与旧版备份。本地签名升级后，macOS 可能需要重新开启辅助功能或录屏权限。"
        alert.addButton(withTitle: "安装并重启")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        task = Task { [weak self] in
            guard let self else { return }
            defer { task = nil; onChange?() }
            var installer: Process?
            do {
                let destination = Bundle.main.bundleURL.standardizedFileURL
                try UpdateFiles.preflight(destination, incoming: prepared.app)
                message = "正在启动更新安装程序…"
                let bundle = Bundle.main
                guard let source = bundle.url(forAuxiliaryExecutable: UpdateConfig.helper) else {
                    throw UpdateError.invalid("缺少更新安装程序，请从 Release 手动下载安装")
                }
                try await Task.detached {
                    try UpdateFiles.validateApp(prepared.app, version: prepared.release.version)
                }.value
                try Task.checkCancellation()
                let helper = prepared.directory.appendingPathComponent(UpdateConfig.helper)
                if FileManager.default.fileExists(atPath: helper.path) { try FileManager.default.removeItem(at: helper) }
                try FileManager.default.copyItem(at: source, to: helper)
                _ = try UpdateFiles.run("/usr/bin/codesign", ["--verify", "--strict", helper.path])
                let plan = InstallPlan(parentPID: ProcessInfo.processInfo.processIdentifier,
                                       destination: destination, prepared: prepared)
                if FileManager.default.fileExists(atPath: plan.ready.path) { try FileManager.default.removeItem(at: plan.ready) }
                let planFile = prepared.directory.appendingPathComponent("plan.json")
                try UpdateFiles.write(plan, to: planFile)
                defaults.set(prepared.directory.path, forKey: Self.pendingKey)
                defaults.synchronize()
                let process = Process()
                process.executableURL = helper
                process.arguments = [planFile.path]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try Task.checkCancellation()
                try process.run()
                installer = process
                let deadline = Date().addingTimeInterval(5)
                while !FileManager.default.fileExists(atPath: plan.ready.path), Date() < deadline {
                    if !process.isRunning { throw UpdateError.invalid("更新安装程序未能启动，旧版未被替换") }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard FileManager.default.fileExists(atPath: plan.ready.path) else {
                    throw UpdateError.invalid("安装程序准备超时，旧版未被替换")
                }
                try Task.checkCancellation()
                NSApp.terminate(nil)
            } catch {
                if let installer, installer.isRunning { installer.terminate() }
                message = Task.isCancelled ? "已取消安装，原应用未被替换" : "安装失败：" + error.localizedDescription
            }
        }
        onChange?()
    }
}
