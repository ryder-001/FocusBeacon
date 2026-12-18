import Cocoa

@main struct UpdateInstaller {
    static func main() {
        guard CommandLine.arguments.count == 2 else { exit(1) }
        let file = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
        guard let data = try? Data(contentsOf: file),
              let plan = try? JSONDecoder().decode(InstallPlan.self, from: data),
              plan.parentPID > 0,
              plan.prepared.directory.standardizedFileURL.path == file.deletingLastPathComponent().path,
              plan.prepared.directory.isFileURL else { exit(1) }
        var backup: URL?
        var validated = false
        func record(_ status: String, _ message: String) {
            try? UpdateFiles.write(InstallReceipt(status: status, message: message,
                                                  version: plan.prepared.release.version, backup: backup),
                                   to: plan.receipt)
        }
        func running(excludingParent: Bool = false) -> Bool {
            NSRunningApplication.runningApplications(withBundleIdentifier: UpdateConfig.identifier).contains {
                $0.bundleURL?.standardizedFileURL.path == plan.destination.standardizedFileURL.path && !$0.isTerminated && kill($0.processIdentifier, 0) == 0 && (!excludingParent || $0.processIdentifier != plan.parentPID)
            }
        }
        do {
            try UpdateFiles.preflight(plan.destination, incoming: plan.prepared.app)
            try UpdateFiles.validateApp(plan.prepared.app, version: plan.prepared.release.version)
            if let parent = NSRunningApplication(processIdentifier: plan.parentPID),
               parent.bundleURL?.standardizedFileURL.path != plan.destination.standardizedFileURL.path {
                throw UpdateError.invalid("安装请求的应用进程与目标位置不一致")
            }
            validated = true
            try Data().write(to: plan.ready, options: .atomic)
            let exitDeadline = Date().addingTimeInterval(20)
            while kill(plan.parentPID, 0) == 0, Date() < exitDeadline { Thread.sleep(forTimeInterval: 0.1) }
            guard kill(plan.parentPID, 0) != 0 else { throw UpdateError.invalid("旧版仍在运行，未替换任何文件") }
            backup = try UpdateInstallation.replace(destination: plan.destination, incoming: plan.prepared.app,
                                                    version: plan.prepared.release.version)
            record("installed", "已更新至 \(plan.prepared.release.version)，旧版备份已保留")
            _ = try UpdateFiles.run("/usr/bin/open", ["-g", "-n", plan.destination.path])
            let launchDeadline = Date().addingTimeInterval(15)
            let stableDuration: TimeInterval = 2
            var stableSince: Date?
            while Date() < launchDeadline {
                if running(excludingParent: true) {
                    if stableSince == nil { stableSince = Date() }
                    if let stableSince, Date().timeIntervalSince(stableSince) >= stableDuration { break }
                } else { stableSince = nil }
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
            guard running(excludingParent: true), let stableSince,
                  Date().timeIntervalSince(stableSince) >= stableDuration else { throw UpdateError.invalid("新版未能稳定启动") }
            exit(0)
        } catch {
            let cause = error.localizedDescription
            if let previous = backup {
                do {
                    try UpdateInstallation.rollback(destination: plan.destination, backup: previous,
                                                    installedVersion: plan.prepared.release.version)
                    record("rolledBack", "更新失败，已恢复旧版：" + cause)
                } catch {
                    record("failed", "更新失败，旧版备份位于 \(previous.path)：" + error.localizedDescription)
                }
            } else { record("failed", "更新未完成，原应用未被替换：" + cause) }
            if validated, !running() { _ = try? UpdateFiles.run("/usr/bin/open", ["-g", "-n", plan.destination.path]) }
            exit(1)
        }
    }
}
