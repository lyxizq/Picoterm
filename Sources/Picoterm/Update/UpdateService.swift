import AppKit
import Foundation
import PicotermCore

/// GitHub Release 检查更新与自动下载安装服务。
/// - 检查 `https://api.github.com/repos/lyxizq/Picoterm/releases/latest`
/// - 发现新版本后弹出更新窗口：展示版本号与更新日志、支持下载进度展示、解压并自动替换当前 `.app` 后重启。
@MainActor
final class UpdateService {
    static let shared = UpdateService()

    private static let latestReleaseURL = URL(string: "https://api.github.com/repos/lyxizq/Picoterm/releases/latest")!
    private static let atomFeedURL = URL(string: "https://github.com/lyxizq/Picoterm/releases.atom")!
    private var isChecking = false
    private var pendingInteractive = false
    private var checkingPanel: NSPanel?
    private var updatePanelController: UpdatePanelController?

    private static let checkSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private init() {}

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }

    /// 检查更新。
    /// - Parameter interactive: `true` 表示用户手动点击菜单触发（无更新或失败时弹窗提示）；
    ///   `false` 表示启动时静默检查（仅在有新版本时弹窗，失败或无更新静默忽略）。
    func checkForUpdates(interactive: Bool) {
        if isChecking {
            // 若后台静默检查正在进行，用户手动点击时升级为交互模式并显示非模态进度提示
            if interactive {
                pendingInteractive = true
                showCheckingPanel()
            }
            return
        }
        // 若更新窗口已打开，直接前置
        if let ctrl = updatePanelController, ctrl.window.isVisible {
            ctrl.window.makeKeyAndOrderFront(nil)
            return
        }
        isChecking = true
        pendingInteractive = interactive
        if interactive {
            showCheckingPanel()
        }

        let curVersion = Self.currentVersion
        // 优先走无 API 限流的 releases.atom，失败再回退 REST API（双通道互备）
        fetchAtomFeed(currentVersion: curVersion)
    }

    private func showCheckingPanel() {
        if let panel = checkingPanel {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 72))
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: L("正在检查更新，请稍候…"))
        label.font = .systemFont(ofSize: 13)
        label.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [spinner, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])

        let panel = NSPanel(
            contentRect: content.bounds,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = L("检查更新")
        panel.contentView = content
        panel.isReleasedWhenClosed = false
        if let parent = NSApp.mainWindow {
            let pf = parent.frame
            let wf = panel.frame
            panel.setFrameOrigin(NSPoint(x: pf.midX - wf.width / 2, y: pf.midY - wf.height / 2))
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        checkingPanel = panel
    }

    private func closeCheckingPanel() {
        checkingPanel?.orderOut(nil)
        checkingPanel = nil
    }

    private func fetchAtomFeed(currentVersion: String) {
        var req = URLRequest(url: Self.atomFeedURL, timeoutInterval: 15)
        req.assumesHTTP3Capable = false
        req.setValue("Picoterm/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        Self.checkSession.dataTask(with: req) { [weak self] data, response, error in
            Task { @MainActor in
                guard let self else { return }
                if error == nil,
                   let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let data,
                   let release = GitHubAtomFeedParser.parseLatestRelease(data: data) {
                    let interactive = self.pendingInteractive
                    self.isChecking = false
                    self.pendingInteractive = false
                    self.closeCheckingPanel()
                    self.handleRelease(release, currentVersion: currentVersion, interactive: interactive)
                    return
                }
                let reason = error?.localizedDescription
                    ?? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)"
                DebugLog.write("UpdateService: releases.atom failed (\(reason)), falling back to REST API")
                self.fetchRestAPI(currentVersion: currentVersion)
            }
        }.resume()
    }

    private func fetchRestAPI(currentVersion: String) {
        var request = URLRequest(url: Self.latestReleaseURL, timeoutInterval: 15)
        request.assumesHTTP3Capable = false
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Picoterm/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        Self.checkSession.dataTask(with: request) { [weak self] data, response, error in
            Task { @MainActor in
                guard let self else { return }
                let interactive = self.pendingInteractive
                self.isChecking = false
                self.pendingInteractive = false
                self.closeCheckingPanel()

                if let error {
                    DebugLog.write("UpdateService: REST API failed: \(error.localizedDescription)")
                    if interactive {
                        PicotermDialog.info(
                            title: L("检查更新失败"),
                            L("无法连接到 GitHub：%@", error.localizedDescription),
                            parent: NSApp.mainWindow
                        )
                    }
                    return
                }

                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let data else {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                    DebugLog.write("UpdateService: REST API HTTP \(code)")
                    if interactive {
                        PicotermDialog.info(
                            title: L("检查更新失败"),
                            L("GitHub 返回异常状态（HTTP %ld），请稍后重试。", code),
                            parent: NSApp.mainWindow
                        )
                    }
                    return
                }

                do {
                    let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
                    self.handleRelease(release, currentVersion: currentVersion, interactive: interactive)
                } catch {
                    DebugLog.write("UpdateService: decode failed: \(error.localizedDescription)")
                    if interactive {
                        PicotermDialog.info(
                            title: L("检查更新失败"),
                            L("解析版本信息失败：%@", error.localizedDescription),
                            parent: NSApp.mainWindow
                        )
                    }
                }
            }
        }.resume()
    }

    private func handleRelease(_ release: GitHubRelease, currentVersion: String, interactive: Bool) {
        switch AppUpdateEvaluator.evaluate(currentVersion: currentVersion, release: release) {
        case .upToDate(let current):
            if interactive {
                PicotermDialog.info(
                    title: L("检查更新"),
                    L("当前已是最新版本（v%@）。", current),
                    parent: NSApp.mainWindow
                )
            }
        case .available(let info):
            presentUpdatePanel(info: info)
        }
    }

    private func presentUpdatePanel(info: UpdateReleaseInfo) {
        let ctrl = UpdatePanelController(info: info) { [weak self] in
            self?.updatePanelController = nil
        }
        updatePanelController = ctrl
        ctrl.show(parent: NSApp.mainWindow)
    }
}

// MARK: - 更新弹窗（样式对齐 PicotermDialog：居中标题 + 分隔线 + 更新日志 + 进度条 + 底部按钮）

@MainActor
private final class UpdatePanelController: NSObject, NSWindowDelegate {
    let window: NSPanel
    private let info: UpdateReleaseInfo
    private let onClose: () -> Void

    private let statusLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let browserButton: GlassTextButton
    private let cancelButton: GlassTextButton
    private let updateButton: GlassTextButton

    private var downloadSession: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var downloadDelegate: DownloadDelegate?
    private var isDownloading = false
    private var isInstalling = false

    init(info: UpdateReleaseInfo, onClose: @escaping () -> Void) {
        self.info = info
        self.onClose = onClose
        self.browserButton = GlassTextButton(title: L("在浏览器中查看"))
        self.cancelButton = GlassTextButton(title: L("稍后"))
        self.updateButton = GlassTextButton(title: L("下载并更新"), emphasized: true)

        self.window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 380),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        super.init()
        setupUI()
    }

    private func setupUI() {
        window.title = L("发现新版本")
        window.isReleasedWhenClosed = false
        window.delegate = self

        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: L("发现新版本 v%@", info.latestVersion))
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = NSTextField(labelWithString: L("当前版本 v%@ → 最新版本 v%@", info.currentVersion, info.latestVersion))
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.alignment = .center
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let hairline = NSBox()
        hairline.boxType = .separator
        hairline.translatesAutoresizingMaskIntoConstraints = false

        let notesHeader = NSTextField(labelWithString: L("更新日志："))
        notesHeader.font = .systemFont(ofSize: 12, weight: .medium)
        notesHeader.textColor = .secondaryLabelColor
        notesHeader.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .systemFont(ofSize: 12.5)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.string = info.releaseNotes.isEmpty ? L("暂无更新说明。") : info.releaseNotes
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        scroll.documentView = textView

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.doubleValue = 0
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.isHidden = true
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        browserButton.button.target = self
        browserButton.button.action = #selector(openInBrowser(_:))
        browserButton.translatesAutoresizingMaskIntoConstraints = false

        cancelButton.button.target = self
        cancelButton.button.action = #selector(cancelOrClose(_:))
        cancelButton.button.keyEquivalent = "\u{1b}"
        cancelButton.translatesAutoresizingMaskIntoConstraints = false

        updateButton.button.target = self
        updateButton.button.action = #selector(startUpdate(_:))
        updateButton.button.keyEquivalent = "\r"
        updateButton.translatesAutoresizingMaskIntoConstraints = false
        if info.downloadURL == nil {
            updateButton.button.isEnabled = false
            statusLabel.stringValue = L("未找到适配当前架构的安装包，请在浏览器中手动下载。")
            statusLabel.isHidden = false
        }

        let rightButtons = NSStackView(views: [cancelButton, updateButton])
        rightButtons.orientation = .horizontal
        rightButtons.spacing = 8
        rightButtons.translatesAutoresizingMaskIntoConstraints = false

        let bottomRow = NSStackView(views: [browserButton, NSView(), rightButtons])
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .centerY
        bottomRow.translatesAutoresizingMaskIntoConstraints = false

        [titleLabel, subtitleLabel, hairline, notesHeader, scroll, progressBar, statusLabel, bottomRow].forEach {
            root.addSubview($0)
        }

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 480),

            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            subtitleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            subtitleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            hairline.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 12),
            hairline.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            notesHeader.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 12),
            notesHeader.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),

            scroll.topAnchor.constraint(equalTo: notesHeader.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            scroll.heightAnchor.constraint(equalToConstant: 200),

            progressBar.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 12),
            progressBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            progressBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            statusLabel.topAnchor.constraint(equalTo: progressBar.bottomAnchor, constant: 4),
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            bottomRow.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 14),
            bottomRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            bottomRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            bottomRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])

        window.contentView = root
        window.layoutIfNeeded()
        window.setContentSize(root.fittingSize)
    }

    func show(parent: NSWindow?) {
        if let parent {
            let pf = parent.frame
            let wf = window.frame
            let x = pf.midX - wf.width / 2
            let y = pf.midY - wf.height / 2
            window.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        cancelDownload()
        onClose()
    }

    @objc private func openInBrowser(_ sender: Any?) {
        if let url = URL(string: info.htmlURL) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func cancelOrClose(_ sender: Any?) {
        if isDownloading {
            cancelDownload()
            resetUIState(status: L("已取消下载。"))
            return
        }
        window.close()
    }

    @objc private func startUpdate(_ sender: Any?) {
        guard !isDownloading, !isInstalling,
              let urlStr = info.downloadURL, let url = URL(string: urlStr) else { return }

        isDownloading = true
        updateButton.button.isEnabled = false
        cancelButton.button.title = L("取消下载")
        progressBar.isHidden = false
        progressBar.isIndeterminate = info.assetSize <= 0
        if progressBar.isIndeterminate { progressBar.startAnimation(nil) }
        progressBar.doubleValue = 0
        statusLabel.isHidden = false
        statusLabel.stringValue = L("正在连接下载…")

        let delegate = DownloadDelegate(
            onProgress: { [weak self] written, expected in
                Task { @MainActor in
                    self?.handleProgress(written: written, expected: expected)
                }
            },
            onFinished: { [weak self] tempLocation in
                // 必须在回调返回前把临时文件移走，否则 URLSession 会立即删除
                let stagingDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("picoterm-update-\(UUID().uuidString)", isDirectory: true)
                let zipURL = stagingDir.appendingPathComponent(self?.info.assetName ?? "Picoterm-update.zip")
                do {
                    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: tempLocation, to: zipURL)
                    Task { @MainActor in
                        self?.handleDownloaded(zipURL: zipURL, stagingDir: stagingDir)
                    }
                } catch {
                    Task { @MainActor in
                        self?.handleDownloadError(error)
                    }
                }
            },
            onError: { [weak self] error in
                Task { @MainActor in
                    self?.handleDownloadError(error)
                }
            }
        )
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        downloadDelegate = delegate
        downloadSession = session

        var req = URLRequest(url: url)
        req.assumesHTTP3Capable = false
        req.setValue("Picoterm/\(UpdateService.currentVersion)", forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: req)
        downloadTask = task
        task.resume()
    }

    private func handleProgress(written: Int64, expected: Int64) {
        let total = expected > 0 ? expected : info.assetSize
        if total > 0 {
            progressBar.isIndeterminate = false
            progressBar.doubleValue = min(1.0, Double(written) / Double(total))
            statusLabel.stringValue = L("正在下载… %@ / %@", formatBytes(written), formatBytes(total))
        } else {
            progressBar.isIndeterminate = true
            progressBar.startAnimation(nil)
            statusLabel.stringValue = L("正在下载… %@", formatBytes(written))
        }
    }

    private func handleDownloadError(_ error: Error) {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            return
        }
        cleanupDownloadSession()
        isDownloading = false
        resetUIState(status: L("下载失败：%@", error.localizedDescription))
    }

    private func handleDownloaded(zipURL: URL, stagingDir: URL) {
        cleanupDownloadSession()
        isDownloading = false
        isInstalling = true
        cancelButton.button.isEnabled = false
        progressBar.isIndeterminate = true
        progressBar.startAnimation(nil)
        statusLabel.stringValue = L("正在解压安装包…")

        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                proc.arguments = ["-xk", zipURL.path, extractDir.path]
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else {
                    throw NSError(domain: "UpdateService", code: Int(proc.terminationStatus),
                                  userInfo: [NSLocalizedDescriptionKey: "ditto exited with status \(proc.terminationStatus)"])
                }
                guard let newApp = Self.findAppBundle(in: extractDir) else {
                    throw NSError(domain: "UpdateService", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: L("安装包中未找到 Picoterm.app")])
                }
                Task { @MainActor in
                    self?.installAndRelaunch(newApp: newApp, stagingDir: stagingDir)
                }
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                Task { @MainActor in
                    guard let self else { return }
                    self.isInstalling = false
                    self.cancelButton.button.isEnabled = true
                    self.resetUIState(status: L("解压失败：%@", error.localizedDescription))
                }
            }
        }
    }

    private nonisolated static func findAppBundle(in dir: URL) -> URL? {
        let fm = FileManager.default
        if let direct = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            if let app = direct.first(where: { $0.pathExtension == "app" }) {
                return app
            }
            for sub in direct {
                if let children = try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil),
                   let app = children.first(where: { $0.pathExtension == "app" }) {
                    return app
                }
            }
        }
        return nil
    }

    private func installAndRelaunch(newApp: URL, stagingDir: URL) {
        let currentBundle = Bundle.main.bundleURL
        guard currentBundle.pathExtension == "app" else {
            // 开发模式（swift run）下不是 .app bundle，无法原地替换；在 Finder 中打开解压后的 .app
            isInstalling = false
            cancelButton.button.isEnabled = true
            resetUIState(status: L("当前以开发模式运行，已下载新版本并在 Finder 中显示。"))
            NSWorkspace.shared.activateFileViewerSelecting([newApp])
            return
        }

        let parentDir = currentBundle.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDir.path) else {
            isInstalling = false
            cancelButton.button.isEnabled = true
            resetUIState(status: L("没有权限写入 %@，已在 Finder 中显示新版本，请手动替换。", parentDir.path))
            NSWorkspace.shared.activateFileViewerSelecting([newApp])
            return
        }

        // 若存在活动 SSH 会话，先复用退出确认，避免静默断开连接
        if let delegate = NSApp.delegate as? AppDelegate {
            if !delegate.confirmQuit(parent: window) {
                try? FileManager.default.removeItem(at: stagingDir)
                isInstalling = false
                cancelButton.button.isEnabled = true
                resetUIState(status: L("已取消更新。"))
                return
            }
            delegate.quitConfirmed = true
        }

        statusLabel.stringValue = L("正在安装更新并重启…")

        // 写独立 shell 脚本在当前进程退出后原子替换 .app 并重新启动
        let scriptURL = stagingDir.appendingPathComponent("apply-update.sh")
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        #!/bin/sh
        set -eu
        PID="$1"
        TARGET="$2"
        NEW_APP="$3"
        STAGING="$4"
        BACKUP="$STAGING/backup.app"

        # 等待旧进程退出（最多 15 秒）
        i=0
        while kill -0 "$PID" 2>/dev/null; do
          i=$((i + 1))
          if [ "$i" -ge 75 ]; then break; fi
          sleep 0.2
        done

        # 原子替换：先移旧包到备份，再移入新包；失败则回滚
        rm -rf "$BACKUP"
        mv "$TARGET" "$BACKUP"
        if ! mv "$NEW_APP" "$TARGET"; then
          mv "$BACKUP" "$TARGET" 2>/dev/null || true
          exit 1
        fi
        xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
        open "$TARGET"
        rm -rf "$STAGING"
        """
        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = [scriptURL.path, "\(pid)", currentBundle.path, newApp.path, stagingDir.path]
            try proc.run()
            NSApp.terminate(nil)
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            if let delegate = NSApp.delegate as? AppDelegate {
                delegate.quitConfirmed = false
            }
            isInstalling = false
            cancelButton.button.isEnabled = true
            resetUIState(status: L("启动更新脚本失败：%@", error.localizedDescription))
        }
    }

    private func cancelDownload() {
        downloadTask?.cancel()
        cleanupDownloadSession()
        isDownloading = false
    }

    private func cleanupDownloadSession() {
        downloadTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        downloadDelegate = nil
    }

    private func resetUIState(status: String) {
        progressBar.stopAnimation(nil)
        progressBar.isHidden = true
        statusLabel.stringValue = status
        statusLabel.isHidden = false
        cancelButton.button.title = L("稍后")
        updateButton.button.isEnabled = info.downloadURL != nil
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let onProgress: (Int64, Int64) -> Void
    let onFinished: (URL) -> Void
    let onError: (Error) -> Void

    init(onProgress: @escaping (Int64, Int64) -> Void,
         onFinished: @escaping (URL) -> Void,
         onError: @escaping (Error) -> Void) {
        self.onProgress = onProgress
        self.onFinished = onFinished
        self.onError = onError
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        onFinished(location)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            onError(error)
        }
    }
}
