import Foundation
import AppKit
import UniformTypeIdentifiers
import PicotermCore

// SFTP 服务：每台主机一条独立 SSH 连接专跑 SFTP（不与终端会话抢占 libssh2 会话）
// 所有 C 调用串行在内部队列上执行

/// 一次面板操作的目标快照：主机 + 连接配置 + 当时的浏览目录，三者同属同一次连接。
/// 不可变引用，queue 上随列表整体替换、主线程单次读取——path / connectedTo / lastConfig
/// 分开读会读到撕裂组合：切换会话的连接窗口里界面还是 A 的列表、lastConfig 已是 B，
/// 此时拖入文件会把 A 的目录路径写到 B 上（2026-12-03 真实栈探针复现）
final class PanelTarget {
    let identity: String
    let config: SSHConfig
    /// 规范目录（带尾斜杠）
    let dir: String

    init(identity: String, config: SSHConfig, dir: String) {
        self.identity = identity
        self.config = config
        self.dir = dir
    }

    func remotePath(for name: String) -> String { dir + name }
}

final class SFTPService {
    static let shared = SFTPService()

    struct Entry {
        let name: String
        let isDir: Bool
        let size: UInt64
        let mtime: UInt64
        let permText: String  // 八进制权限，如 755
        let owner: String     // 属主名（解析不到时为 uid 数字）
    }

    private let queue = DispatchQueue(label: "picoterm.sftp.service", qos: .userInitiated)
    private var client: SSHClient?
    private var sftp: OpaquePointer?
    private var lastConfig: SSHConfig?
    private var keepaliveTimer: DispatchSourceTimer?
    private(set) var path = "/"
    private(set) var entries: [Entry] = []
    private(set) var connectedTo: String?
    /// 远端 home（realpath "."），终端标题里的 "~" 展开用（TODO 71）
    private(set) var homePath: String?
    /// 面板当前展示的列表所属的目标（随列表整体替换，见 performList）。
    /// 面板动作在触发瞬间、开任何确认框/命名框之前取它，执行时据此核对连接；
    /// 切换主机的连接窗口里它仍指向界面上那份旧列表——对着旧列表做的操作落到旧主机，绝不串到新主机
    private(set) var target: PanelTarget?
    /// uid → 用户名（连接时解析一次 /etc/passwd；列表权限列显示用）
    private var ownerNames: [UInt32: String] = [:]
    private(set) var statusText = L("未连接（连接 SSH 主机后自动打开）")
    // 目录历史（Finder 式前进/后退）
    private var history: [String] = []
    private var historyIndex = -1
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    /// 每台主机最后浏览的目录与前后历史（2026-12-03）：多服务器来回切换时各自恢复原位置，
    /// 不再一律跳回 home。key = connectionIdentity
    private struct BrowsingState {
        let path: String
        let history: [String]
        let historyIndex: Int
    }
    private var browsingStates: [String: BrowsingState] = [:]
    /// 列表/路径变化
    var onChanged: (() -> Void)?
    /// 状态提示（footer 展示）
    var onStatus: ((String) -> Void)?

    private func notify() { MainThread.perform { [weak self] in self?.onChanged?() } }
    private func note(_ text: String) {
        MainThread.perform { [weak self] in
            self?.statusText = text
            self?.onStatus?(text)
        }
    }

    /// 选中 SSH 会话时调用；同主机已连接则跳过
    func connectIfNeeded(config: SSHConfig) {
        queue.async { [self] in
            let identity = config.connectionIdentity
            guard connectedTo != identity || sftp == nil else { return }
            lastConfig = config
            // 切走前记住当前主机的浏览位置（disconnectInternal 内），切回来时恢复
            disconnectInternal()
            // 终端目录跟随的去重按主机算：否则 B 的终端报出与 A 刚才相同的路径会被当成「已跟随」忽略
            lastFollowedPath = nil
            do {
                let c = try Self.makeConnectedClient(config: config)
                let s = try c.sftpInit()
                client = c
                sftp = s
                connectedTo = identity
                startKeepalive()
                let home = c.sftpRealpath(s, path: ".")
                homePath = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
                ownerNames = Self.loadOwnerNames(client: c)
                // 恢复该主机上次浏览的目录（连同前后历史）。目录在 stat 之后被删/列不动
                // 不算连接失败：回 home
                var restored = false
                if let saved = browsingStates[identity],
                   let stat = try? c.sftpStat(s, path: saved.path),
                   stat.permissions & 0o170000 == 0o040000 {
                    history = saved.history
                    historyIndex = saved.historyIndex
                    restored = (try? listInternal(sftp: s, path: saved.path, push: false)) != nil
                }
                if !restored {
                    history = []
                    historyIndex = -1
                    let homeDir = home.hasSuffix("/") ? home : home + "/"
                    try listInternal(sftp: s, path: homeDir)
                }
                note(L("%@ 已连接", identity))
            } catch {
                disconnectInternal()
                note(L("SFTP 连接失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    // MARK: 目标绑定（2026-12-03）

    /// 面板动作的目标：调用方传入点击时的快照；没传就取当前展示的（无弹窗的直接动作）
    private func resolve(_ snapshot: PanelTarget?) -> PanelTarget? { snapshot ?? target }

    /// 在面板连接上执行操作前的核对：连接必须仍是快照里的那台主机。
    /// 点击到执行之间面板可能已切到别的主机（确认框开着时切会话、或排在前面的连接任务），
    /// 不核对就等于拿 A 的路径去改 B 上的同名文件（2026-12-03 真实栈探针复现）
    private func panelConnection(for target: PanelTarget?) -> (SSHClient, OpaquePointer)? {
        guard let target else {
            note(L("未连接，已取消本次操作"))
            return nil
        }
        guard connectedTo == target.identity, let client, let sftp else {
            note(connectedTo == nil ? L("未连接，已取消本次操作")
                                    : L("连接已切换到其他服务器，已取消本次操作"))
            return nil
        }
        return (client, sftp)
    }

    /// 在快照主机上做一次 SFTP 访问：面板正连着同一主机就复用面板连接，否则临时开一条——
    /// 面板可能早已切到别的主机，绝不能拿当前连接去查另一台主机的路径
    private func access<T>(_ target: PanelTarget, _ body: (SSHClient, OpaquePointer) throws -> T) throws -> T {
        if connectedTo == target.identity, let client, let sftp {
            return try body(client, sftp)
        }
        let c = try Self.makeConnectedClient(config: target.config)
        let s = try c.sftpInit()
        defer {
            c.sftpShutdown(s)
            c.close()
            c.teardown()
        }
        return try body(c, s)
    }

    /// 解析远端 uid→用户名（getent 优先，无 NSS 的系统退回 /etc/passwd）
    private static func loadOwnerNames(client: SSHClient) -> [UInt32: String] {
        let cmd = "getent passwd 2>/dev/null || cat /etc/passwd 2>/dev/null"
        guard let output = (try? client.exec(cmd))?.output else { return [:] }
        var map: [UInt32: String] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count >= 3, let uid = UInt32(fields[2]) else { continue }
            map[uid] = String(fields[0])
        }
        return map
    }

    /// 读取条目属性（含权限/属主；属主名经远端 id 命令解析，失败回退空串）
    func stat(fullPath: String, target snapshot: PanelTarget? = nil,
              completion: @escaping (SSHClient.SFTPStat?, String, String) -> Void) {
        guard let target = resolve(snapshot) else {
            note(L("未连接，已取消本次操作"))
            MainThread.perform { completion(nil, "", "") }
            return
        }
        queue.async { [self] in
            guard let (client, sftp) = panelConnection(for: target) else {
                MainThread.perform { completion(nil, "", "") }
                return
            }
            let stat = try? client.sftpStat(sftp, path: fullPath)
            var owner = "", group = ""
            if let stat {
                let cmd = "id -nu \(stat.uid) 2>/dev/null; id -ng \(stat.gid) 2>/dev/null"
                let lines = (try? client.exec(cmd))?.output.split(separator: "\n").map(String.init) ?? []
                owner = lines.first ?? ""
                group = lines.count > 1 ? lines[1] : ""
            }
            MainThread.perform { completion(stat, owner, group) }
        }
    }

    /// 文件预览（Termind「预览」口径）：读文件头部到内存回调主线程。
    /// 文本取前 256KB、图片完整读但上限 8MB（防内存爆）；目录/超大文件由调用方拦截
    enum PreviewPayload {
        case text(TextPreviewAssembler.Result)
        case image(Data)
        case tooLarge
    }

    /// 文本：≤ 512KB 整读；更大读前 256KB + 后 256KB（TextPreviewAssembler 拼接，不限文件大小）；图片：≤ 8MB 整读
    private static let imagePreviewLimit = 8 * 1024 * 1024

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff", "heic", "svg"]

    static func isPreviewableImage(name: String) -> Bool {
        imageExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    func preview(entry: Entry, target snapshot: PanelTarget? = nil,
                 completion: @escaping (PreviewPayload?) -> Void) {
        guard let target = resolve(snapshot) else {
            note(L("未连接，已取消本次操作"))
            MainThread.perform { completion(nil) }
            return
        }
        queue.async { [self] in
            guard let (client, sftp) = panelConnection(for: target) else {
                MainThread.perform { completion(nil) }
                return
            }
            let remote = target.remotePath(for: entry.name)
            do {
                let payload: PreviewPayload?
                if Self.isPreviewableImage(name: entry.name) {
                    guard entry.size <= UInt64(Self.imagePreviewLimit) else {
                        MainThread.perform { completion(.tooLarge) }
                        return
                    }
                    let (data, _) = try client.sftpReadPrefix(sftp, path: remote, maxBytes: Self.imagePreviewLimit)
                    payload = .image(data)
                } else {
                    // 追加中的日志列表里的 size 可能已过时：读尾部前重新 stat
                    let size = (try? client.sftpStat(sftp, path: remote))?.size ?? entry.size
                    let segment = TextPreviewAssembler.segmentBytes
                    if size <= UInt64(2 * segment) {
                        let (data, _) = try client.sftpReadPrefix(sftp, path: remote, maxBytes: 2 * segment)
                        payload = TextPreviewAssembler.assemble(head: data, tail: nil, totalSize: UInt64(data.count)).map { .text($0) }
                    } else {
                        let (head, _) = try client.sftpReadPrefix(sftp, path: remote, maxBytes: segment)
                        var tail = Data(capacity: segment)
                        try client.sftpReadRange(sftp, path: remote, offset: size - UInt64(segment), length: UInt64(segment)) { buffer, count in
                            if let base = buffer.baseAddress { tail.append(base, count: count) }
                        }
                        payload = TextPreviewAssembler.assemble(head: head, tail: tail, totalSize: size).map { .text($0) }
                    }
                }
                MainThread.perform { completion(payload) }
            } catch {
                MainThread.perform { completion(nil) }
            }
        }
    }

    /// 修改权限（chmod 八进制；成功后刷新列表）
    func chmod(fullPath: String, octal: String, target snapshot: PanelTarget? = nil,
               completion: @escaping (Bool) -> Void) {
        guard let target = resolve(snapshot) else {
            note(L("未连接，已取消本次操作"))
            MainThread.perform { completion(false) }
            return
        }
        queue.async { [self] in
            guard let (client, _) = panelConnection(for: target) else {
                MainThread.perform { completion(false) }
                return
            }
            let quoted = "'" + fullPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let result = try? client.exec("chmod \(octal) -- \(quoted)")
            let ok = (result?.code ?? 1) == 0
            if ok { MainThread.perform { self.refreshListIfStill(on: target, when: true) } }
            MainThread.perform { completion(ok) }
        }
    }

    /// 批量移动：同一条队列任务里逐项 mv，全部完成后只列一次目录
    ///（多选 N 项不再 N 次网络列目录 + N 次主线程全表刷新）；completion 回传失败项名
    func move(entries: [Entry], toDirectory dir: String, target snapshot: PanelTarget? = nil,
              completion: @escaping ([String]) -> Void) {
        guard !entries.isEmpty else { completion([]); return }
        guard let target = resolve(snapshot) else {
            note(L("未连接，已取消本次操作"))
            completion(entries.map(\.name))
            return
        }
        // 源目录取点击时的快照：执行前用户可能已导航到别处，
        // 执行时取当前目录会按同名误操作新目录里的文件
        let sourceDir = target.dir
        queue.async { [self] in
            guard let (client, _) = panelConnection(for: target) else {
                MainThread.perform { completion(entries.map(\.name)) }
                return
            }
            func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            // 相对路径与 ~ 按快照里的面板目录 / 远端 home 解析：exec 通道的工作目录是登录 home，
            // 原样交给 mv 会把文件挪进 home 下的同名目录——移动成功却落错地方，且没有任何提示
            var base = dir
            if dir.hasPrefix("~"), let homePath {
                base = homePath + dir.dropFirst()
            } else if !dir.hasPrefix("/") {
                base = target.remotePath(for: dir)
            }
            let destination = q(base.hasSuffix("/") ? base : base + "/")
            var failed: [String] = []
            var movedAny = false
            for entry in entries {
                let source = q(sourceDir + entry.name)
                let result = try? client.exec("mv -n -- \(source) \(destination)")
                var ok = (result?.code ?? 1) == 0
                if ok { // mv -n 跳过同名时退出码也是 0：确认源已不在才算成功
                    let check = try? client.exec("test -e \(source) && echo EXISTS")
                    ok = !(check?.output.contains("EXISTS") ?? true)
                }
                if ok { movedAny = true } else { failed.append(entry.name) }
            }
            if movedAny { MainThread.perform { self.refreshListIfStill(on: target, when: true) } }
            MainThread.perform { completion(failed) }
        }
    }

    /// SSH 会话关闭后同步断开对应文件管理器连接（TODO 69）：
    /// 仅当 SFTP 正连着该主机、且没有其余存活的 SSH 会话还指向同一主机时才断开
    func disconnectForClosedSession(config: SSHConfig, remainingIdentities: Set<String>) {
        queue.async { [self] in
            let identity = config.connectionIdentity
            guard connectedTo == identity, !remainingIdentities.contains(identity) else { return }
            disconnectInternal()
            note(L("未连接（SSH 会话已关闭）"))
            notify()
        }
    }

    /// 连接 + 认证（SFTP 专用连接：不开闲置 session 通道；密码直连被拒时同款交互式回退）。
    /// 静态以便 TransferRunner 复用同一套认证口径
    static func makeConnectedClient(config: SSHConfig) throws -> SSHClient {
        let c = SSHClient()
        do {
            try c.connect(config: config, withSessionChannel: false)
        } catch SSHClientError.authFailed {
            guard case .password(let stored) = config.auth, !stored.isEmpty else {
                throw SSHClientError.authFailed(message: L("认证失败"))
            }
            var patched = config
            patched.auth = .keyboardInteractive(password: stored) { _ in nil }
            try c.connect(config: patched, withSessionChannel: false)
        }
        return c
    }

    /// SFTP 连接无事件循环：独立定时器在同一条串行队列上发 keepalive（防服务端回收闲置通道）
    private func startKeepalive() {
        guard keepaliveTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self, let client = self.client else { return }
            client.sendKeepalive()
        }
        timer.resume()
        keepaliveTimer = timer
    }

    /// 导航同样绑定快照：双击/面包屑/收藏跳转/地址栏回车排在前面的连接任务之后执行时，
    /// 面板可能已切到别的主机——同一路径在另一台主机上也存在的话就进了别台服务器的目录
    func list(_ newPath: String, target snapshot: PanelTarget? = nil) {
        guard let target = resolve(snapshot) else { note(L("未连接，无法跳转")); return }
        queue.async { [self] in
            guard let (_, sftp) = panelConnection(for: target) else { return }
            do {
                try listInternal(sftp: sftp, path: newPath)
            } catch {
                note(L("读取目录失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    func goBack() {
        queue.async { [self] in
            guard canGoBack, let sftp, let target, connectedTo == target.identity else { return }
            historyIndex -= 1
            do {
                try listInternal(sftp: sftp, path: history[historyIndex], push: false)
            } catch {
                historyIndex += 1
                note(L("读取目录失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    func goForward() {
        queue.async { [self] in
            guard canGoForward, let sftp, let target, connectedTo == target.identity else { return }
            historyIndex += 1
            do {
                try listInternal(sftp: sftp, path: history[historyIndex], push: false)
            } catch {
                historyIndex -= 1
                note(L("读取目录失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    func refresh() { list(path) }

    // MARK: 终端链接点击的路径跳转（2026-10-26 用户指定）

    /// 跳转后待高亮的文件名（文件路径 → 进其父目录并选中该文件）；面板 reload 时取走
    private var pendingRevealName: String?

    func takePendingRevealName() -> String? {
        defer { pendingRevealName = nil }
        return pendingRevealName
    }

    /// ⌘点击终端里的远端路径：目录直接进入，文件进父目录并高亮；不存在的路径只在状态栏提示
    func reveal(path: String, identity: String) {
        queue.async { [self] in
            // 路径来自那台会话主机的终端：面板此刻连着别的主机时不动（那是另一台服务器上的路径）
            guard let client, let sftp, connectedTo == identity else { return }
            guard let stat = try? client.sftpStat(sftp, path: path) else {
                note(L("路径不存在：%@", path))
                return
            }
            let isDir = (stat.permissions & 0o170000) == 0o040000
            let target = isDir ? path : (path as NSString).deletingLastPathComponent
            pendingRevealName = isDir ? nil : (path as NSString).lastPathComponent
            do {
                try listInternal(sftp: sftp, path: target.isEmpty ? "/" : target)
            } catch {
                pendingRevealName = nil
                note(L("读取目录失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    private var lastFollowedPath: String?

    /// 终端目录同步（OSC 7 / 标题 / 兜底探测）：跟随选中会话的当前目录；
    /// 路径未变或面板不在发出报告的那台主机上时忽略
    func followTerminal(_ newPath: String, identity: String) {
        guard connectedTo == identity, newPath.hasPrefix("/"),
              newPath != path, newPath != lastFollowedPath else { return }
        DebugLog.write("followTerminal \(newPath)")
        lastFollowedPath = newPath
        queue.async { [self] in
            // 静默忽略：跟随是后台动作，面板不在那台主机上时不该弹「已取消」提示
            guard let sftp, connectedTo == identity else { return }
            do {
                try listInternal(sftp: sftp, path: newPath)
            } catch {
                note(L("读取目录失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    /// 终端 cwd 只读探测（TODO 71；设计 Ported from Berth (GPL-3) TerminalSession.probeRemoteWorkingDirectories
    /// — github.com/xinghelee/Berth）：服务器既不发 OSC 7 也不写标题时的兜底。
    /// Berth 在同一条连接上另开 exec 通道、从 $$ 向上找 sshd；本工程终端连接被事件循环独占，
    /// 改在 SFTP 独立连接上执行，并按**客户端源端口**（ss -tnp 的 Peer 列）定位终端会话的
    /// sshd 子进程，再枚举其带 TTY 的子进程（即该 PTY 的 shell）readlink /proc/<pid>/cwd。
    /// 只读、不向用户终端键入任何内容；无 ss / /proc 的远端静默返回 nil。
    func probeTerminalDirectory(clientPort: UInt16, identity: String, completion: @escaping (String?) -> Void) {
        guard clientPort > 0 else { completion(nil); return }
        queue.async { [self] in
            // 按源端口认会话只在同一台主机上成立：面板连着别的主机时端口号可能撞上
            // 那台主机上另一个无关连接，探到的就是别人的 shell 目录
            guard let client, connectedTo == identity else {
                MainThread.perform { completion(nil) }
                return
            }
            let script = """
            pid=$(ss -Htnp 2>/dev/null | awk -v p=":\(clientPort)" '$1=="ESTAB" && substr($5, length($5)-length(p)+1)==p && $6 ~ /sshd/ { if (match($6, /pid=[0-9]+/)) { print substr($6, RSTART+4, RLENGTH-4); exit } }')
            [ -n "$pid" ] || exit 0
            ps -A -o pid= -o ppid= -o tty= 2>/dev/null | while read cpid cppid ctty; do
              [ "$cppid" = "$pid" ] || continue
              case "$ctty" in ""|"?"|"??") continue ;; esac
              readlink "/proc/$cpid/cwd" 2>/dev/null && exit 0
            done
            exit 0
            """
            let quoted = "'" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
            let result = try? client.exec("sh -c \(quoted)")
            let cwd = result?.output
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { $0.hasPrefix("/") }
            MainThread.perform { completion(cwd) }
        }
    }

    private func listInternal(sftp: OpaquePointer, path newPath: String, push: Bool = true) throws {
        do {
            try performList(sftp: sftp, path: newPath, push: push)
        } catch let error as SSHClientError {
            switch error {
            case .channelFailed, .sftpProtocol:
                // 通道失效或服务器 SFTP 层拒绝（UDM 等嵌入式设备偶发）：恢复通道后重试一次
                try recoverSftp()
                guard let fresh = self.sftp else { throw SSHClientError.disconnectedForSftp }
                do {
                    try performList(sftp: fresh, path: newPath, push: push)
                } catch SSHClientError.sftpProtocol(let status) where status == 2 {
                    // 直拼路径打不开但目录实际可达（符号链接/别名/尾斜杠兼容，如 /boot）：
                    // realpath 解析真实路径后重试
                    let resolved = client?.sftpRealpath(fresh, path: newPath) ?? ""
                    if resolved.hasPrefix("/"), resolved != newPath {
                        try performList(sftp: fresh, path: resolved, push: push)
                    } else {
                        note(L("读取目录失败（%@）：文件或目录不存在", newPath))
                    }
                }
            default:
                throw error
            }
        }
    }

    private func performList(sftp: OpaquePointer, path newPath: String, push: Bool) throws {
        let listed = try client?.sftpList(sftp, path: newPath) ?? []
        // 存储路径统一带尾斜杠，后续拼子路径/面包屑都依赖它
        let canonical = newPath.hasSuffix("/") ? newPath : newPath + "/"
        path = canonical
        // 点开头为隐藏文件，列表不展示（TODO 75）；地址栏直接输入隐藏目录仍可进入
        entries = listed
            .filter { !$0.name.hasPrefix(".") }
            .map { entry in
                Entry(name: entry.name, isDir: entry.isDir, size: entry.size, mtime: entry.mtime,
                      permText: String(format: "%o", entry.permissions & 0o7777),
                      owner: ownerNames[entry.uid] ?? String(entry.uid))
            }
        if push, history.last != canonical {
            while historyIndex < history.count - 1 { history.removeLast() }
            history.append(canonical)
            historyIndex = history.count - 1
        }
        canGoBack = historyIndex > 0
        canGoForward = historyIndex < history.count - 1
        // 目标快照与列表同步替换：主线程之后取到的 target 必然对应界面上这份列表
        target = connectedTo.flatMap { identity in
            lastConfig.map { PanelTarget(identity: identity, config: $0, dir: canonical) }
        }
        notify()
    }

    /// SFTP 通道失效恢复：先同连接重开子系统，不行则整条重连（认证沿用存储凭据）
    private func recoverSftp() throws {
        if let sftp { client?.sftpShutdown(sftp) }
        self.sftp = nil
        if let client, let fresh = try? client.sftpInit() {
            self.sftp = fresh
            return
        }
        guard let config = lastConfig else { throw SSHClientError.disconnectedForSftp }
        disconnectInternal()
        let c = try Self.makeConnectedClient(config: config)
        let fresh = try c.sftpInit()
        client = c
        sftp = fresh
        connectedTo = config.connectionIdentity
        startKeepalive()
        note(L("SFTP 连接已自动恢复"))
    }

    /// 面板下载：走 TransferRunner 独立连接（切会话不断传），断点续传 + 底部进度栏展示
    func download(entry: Entry, to local: URL, target snapshot: PanelTarget? = nil) {
        // 目标取点击时的快照：保存面板开着期间面板可能已切到别的主机/目录，
        // 按执行时的当前连接取会下到另一台主机上的同名文件（2026-12-03 探针复现）
        guard let target = resolve(snapshot) else {
            note(L("SFTP 未连接，无法下载"))
            return
        }
        note(L("下载 %@ …", entry.name))
        TransferRunner.download(config: target.config, host: target.identity,
                                remote: target.remotePath(for: entry.name),
                                name: entry.name, total: entry.size, to: local) { [weak self] ok, message in
            self?.note(message)
            self?.refreshListIfStill(on: target, when: ok)
        }
    }

    /// 传输完成后刷新来源目录——仅当面板仍停在这台主机的这个目录。list 会切走当前目录，
    /// 用户已导航到别处时再刷会把面板拽回旧目录
    private func refreshListIfStill(on target: PanelTarget, when ok: Bool) {
        guard ok, self.target?.identity == target.identity, self.target?.dir == target.dir else { return }
        list(target.dir)
    }

    /// 面板上传：走 TransferRunner 独立连接（切会话不断传），断点续传 + 底部进度栏展示。
    /// resume=false 用于本地编辑回传（内容已变，续传会写坏远端文件；其覆盖确认在 uploadEdited 内做）。
    /// 目标取点击时的快照：传输连接按快照里的配置建立，面板之后切到哪台主机都不影响落点。
    /// 远端已有同名文件且不是上次中断的断点时，TransferRunner 在传输连接上判定并经确认框问过才覆盖，
    /// 防止误拖/误选静默覆盖服务器上的既有文件
    func upload(local: URL, name: String, target snapshot: PanelTarget? = nil, remotePath: String? = nil,
                resume: Bool = true, completion: ((Bool) -> Void)? = nil) {
        guard let target = resolve(snapshot) else {
            note(L("SFTP 未连接，无法上传"))
            completion?(false)
            return
        }
        let remote = remotePath ?? target.remotePath(for: name)
        note(L("上传 %@ …", name))
        TransferRunner.upload(config: target.config, host: target.identity, local: local, remote: remote,
                              name: name, allowResume: resume, confirmOverwrite: { message in
            // 回传路径（resume=false）的覆盖确认已在 uploadEdited 里按远端基线问过，这里直接放行
            guard resume else { return true }
            return PicotermDialog.run(title: L("目标已存在"), content: PicotermDialog.message(message),
                                      primaryTitle: L("覆盖上传"), cancelTitle: L("取消")) == .OK
        }) { [weak self] ok, message in
            self?.note(message)
            self?.refreshListIfStill(on: target, when: ok)
            if let completion { MainThread.perform { completion(ok) } }
        }
    }

    func makeDirectory(named name: String, target snapshot: PanelTarget? = nil) {
        guard let target = resolve(snapshot) else { note(L("未连接，已取消本次操作")); return }
        queue.async { [self] in
            guard let (client, sftp) = panelConnection(for: target) else { return }
            do {
                try client.sftpMkdir(sftp, path: target.remotePath(for: name))
                try listInternal(sftp: sftp, path: target.dir)
                note(L("已创建目录 %@", name))
            } catch {
                note(L("创建目录失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    func createFile(named name: String, target snapshot: PanelTarget? = nil) {
        guard let target = resolve(snapshot) else { note(L("未连接，已取消本次操作")); return }
        queue.async { [self] in
            guard let (client, sftp) = panelConnection(for: target) else { return }
            do {
                try client.sftpCreateFile(sftp, path: target.remotePath(for: name))
                try listInternal(sftp: sftp, path: target.dir)
                note(L("已创建文件 %@", name))
            } catch {
                note(L("创建文件失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    /// 批量删除：同一条队列任务里删完只列一次目录（多选 N 项不再 N 次网络列目录 + N 次全表刷新）
    func remove(entries: [Entry], target snapshot: PanelTarget? = nil) {
        guard !entries.isEmpty else { return }
        note(entries.count == 1 ? L("删除 %@ …", entries[0].name) : L("删除 %ld 项 …", entries.count))
        guard let target = resolve(snapshot) else { note(L("未连接，已取消本次操作")); return }
        // 条目与目录都来自点击时的快照：确认框开着期间面板可能已切到别的主机/目录，
        // 按执行时的当前连接和目录删，删掉的是另一台主机/目录里的同名文件（2026-12-03 探针复现）
        let dir = target.dir
        queue.async { [self] in
            guard let (client, sftp) = panelConnection(for: target) else { return }
            var failed: [String] = []
            for entry in entries {
                let remote = dir + entry.name
                do {
                    if entry.isDir {
                        // 非空目录递归删除走远端 rm（UI 层已确认）
                        _ = try client.exec("rm -rf -- '\(remote.replacingOccurrences(of: "'", with: "'\\''"))'")
                    } else {
                        try client.sftpUnlink(sftp, path: remote)
                    }
                } catch {
                    failed.append(entry.name)
                }
            }
            // 即使有失败项也重列一次：成功的那些已生效，列表要与远端一致
            try? listInternal(sftp: sftp, path: dir)
            if failed.isEmpty {
                note(entries.count == 1 ? L("已删除 %@", entries[0].name) : L("已删除 %ld 项", entries.count))
            } else {
                note(L("删除失败：%@", failed.joined(separator: ", ")))
            }
        }
    }

    func rename(entry: Entry, to newName: String, target snapshot: PanelTarget? = nil) {
        guard let target = resolve(snapshot) else { note(L("未连接，已取消本次操作")); return }
        queue.async { [self] in
            guard let (client, sftp) = panelConnection(for: target) else { return }
            // 新名含 / 会变成移动语义（跨目录改名），且底层 rename 是覆盖语义，
            // 可能覆盖子目录里的同名文件——直接拒绝
            guard !newName.isEmpty, newName != ".", newName != "..", !newName.contains("/") else {
                note(L("重命名失败：名称不能为空、不能包含 /"))
                return
            }
            do {
                // sftpRename 是覆盖语义：目标已存在时先拒绝，防静默覆盖丢文件
                let destination = target.remotePath(for: newName)
                if (try? client.sftpStat(sftp, path: destination)) != nil {
                    note(L("重命名失败：「%@」已存在", newName))
                    return
                }
                try client.sftpRename(sftp, from: target.remotePath(for: entry.name), to: destination)
                try listInternal(sftp: sftp, path: target.dir)
                note(L("已重命名为 %@", newName))
            } catch {
                note(L("重命名失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    /// 远端 tar.gz 压缩（走 exec，压缩包出现在当前目录）。
    /// 压缩包名先做避让：与被压缩条目同名（tar 会边读边截断源文件）或与远端已有
    /// 文件撞名（tar czf 直接覆盖旧档）都自动追加「 2」「 3」…直到不冲突
    func compress(entries: [Entry], archiveName: String, target snapshot: PanelTarget? = nil) {
        guard let target = resolve(snapshot) else { note(L("未连接，已取消本次操作")); return }
        let names = entries.map { entry in
            "'\(entry.name.replacingOccurrences(of: "'", with: "'\\''"))'"
        }.joined(separator: " ")
        let dir = target.dir
        let sourceNames = Set(entries.map(\.name))
        note(L("压缩 %ld 项 …", entries.count))
        queue.async { [self] in
            guard let (client, sftp) = panelConnection(for: target) else { return }
            do {
                // 名字避让：候选名不得是被压缩条目本身，也不得在远端已存在（上限 100 次防死循环）
                let ext = (archiveName as NSString).pathExtension
                let stem = ext.isEmpty ? archiveName : String(archiveName.dropLast(ext.count + 1))
                var finalName = archiveName
                var counter = 2
                while counter < 100,
                      sourceNames.contains(finalName)
                      || (try? client.sftpStat(sftp, path: dir + finalName)) != nil {
                    finalName = ext.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(ext)"
                    counter += 1
                }
                let (code, output) = try client.exec("cd '\(dir.replacingOccurrences(of: "'", with: "'\\''"))' && tar czf '\(finalName.replacingOccurrences(of: "'", with: "'\\''"))' -- \(names)")
                try listInternal(sftp: sftp, path: dir)
                note(code == 0 ? L("已压缩为 %@", finalName) : L("压缩失败：%@", output))
            } catch {
                note(L("压缩失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    // MARK: 本地编辑器打开 + 改动回传

    private struct WatchedFile {
        let remote: String
        let local: URL
        let name: String
        /// 打开时的目标快照：回传与基线核对都绑定这台主机。编辑要持续几分钟，
        /// 期间面板多半已切到别的主机——按「当前连接」回传会用这份内容覆盖另一台主机的同路径文件
        let target: PanelTarget
        var size: Int
        var mtime: Date
        /// 下载完成时的远端基线（mtime 秒 / size）：回传前核对，防覆盖编辑期间服务端的改动
        var remoteSize: UInt64
        var remoteMtime: UInt64
        /// 回传中的查重键（主机 + 远端路径）：两台主机上的同路径文件是两份，不能互相顶掉
        var key: String { target.identity + "\n" + remote }
    }

    private var watched: [WatchedFile] = []
    private var watchTimer: Timer?

    func openInLocalEditor(entry: Entry, target snapshot: PanelTarget? = nil) {
        guard let target = resolve(snapshot) else { note(L("未连接，已取消本次操作")); return }
        let remote = target.remotePath(for: entry.name)
        // 远端文件名只取最后一段落到临时目录（防御恶意文件名携带 ../ 逃出临时目录）
        let safeName = (entry.name as NSString).lastPathComponent
        guard !safeName.isEmpty, safeName != "." , safeName != ".." else {
            note(L("文件名无效，无法打开"))
            return
        }
        // 每次打开一个 UUID 独立子目录：不同目录的同名文件各用各的本地副本，
        // 否则第二次打开会覆盖第一次的副本，两份 watch 条目盯同一文件互相串台（改错文件）
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("Picoterm", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(safeName)
        note(L("打开 %@ …", entry.name))
        queue.async { [self] in
            guard let (client, sftp) = panelConnection(for: target) else { return }
            do {
                try client.sftpDownload(sftp, remote: remote, to: tmp)
                let attrs = (try? FileManager.default.attributesOfItem(atPath: tmp.path)) ?? [:]
                // 记录远端基线（下载完成瞬间的 size/mtime），回传前核对用
                let baseline = try? client.sftpStat(sftp, path: remote)
                let info = WatchedFile(remote: remote, local: tmp, name: entry.name, target: target,
                                       size: (attrs[.size] as? Int) ?? 0,
                                       mtime: (attrs[.modificationDate] as? Date) ?? Date(),
                                       remoteSize: baseline?.size ?? 0,
                                       remoteMtime: baseline?.mtime ?? 0)
                MainThread.perform {
                    self.watched.append(info)
                    self.startWatching()
                    if let fallbackNote = FileOpener.open(tmp) {
                        self.note(fallbackNote)
                    }
                }
                note(L("已在本地编辑器打开 %@（修改后可回传）", entry.name))
            } catch {
                note(L("打开失败：%@", (error as? SSHClientError)?.description ?? "\(error)"))
            }
        }
    }

    private func startWatching() {
        guard watchTimer == nil else { return }
        watchTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.checkWatchedFiles()
        }
    }

    private func stopWatching() {
        watchTimer?.invalidate()
        watchTimer = nil
    }

    /// 启动时清理上次运行遗留的本地编辑临时目录。
    /// 只清 7 天前的：整目录清空会误删并存的另一实例正盯着的编辑副本（未回传改动静默丢失）
    static func purgeEditorTemp() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Picoterm", isDirectory: true)
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for child in children {
            let date = (try? child.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let date, date < cutoff {
                try? FileManager.default.removeItem(at: child)
            }
        }
    }

    /// 主线程定时检查：本地文件变化 → 提示回传
    private func checkWatchedFiles() {
        for (index, file) in watched.enumerated().reversed() {
            let attrs = (try? FileManager.default.attributesOfItem(atPath: file.local.path)) ?? [:]
            let size = (attrs[.size] as? Int) ?? -1
            let mtime = (attrs[.modificationDate] as? Date) ?? Date.distantPast
            if !FileManager.default.fileExists(atPath: file.local.path) {
                watched.remove(at: index)
                // 被跟踪文件全部消失（用户删了临时副本）也要停表，定时器不能空转
                if watched.isEmpty { stopWatching() }
                continue
            }
            guard size != file.size || mtime > file.mtime, !uploading.contains(file.key) else { continue }
            watched[index] = WatchedFile(remote: file.remote, local: file.local, name: file.name, target: file.target,
                                         size: size, mtime: mtime,
                                         remoteSize: file.remoteSize, remoteMtime: file.remoteMtime)
            let response = PicotermDialog.run(title: L("检测到修改"),
                                              content: PicotermDialog.message(L("「%@」已在本地被修改，是否回传到服务器？", file.name)),
                                              primaryTitle: L("回传"), cancelTitle: L("忽略"))
            if response == .OK {
                uploadEdited(watched[index])
            }
        }
    }

    /// 编辑回传专用路径：先在 queue 上 stat 远端与下载时基线核对——编辑期间被服务器端
    /// 改过的文件先弹确认再覆盖（防静默丢更新）；stat 失败不阻塞回传（连接断了上传自会报错）。
    /// 成功后若本地又出现更新的改动（弹窗/上传期间用户继续编辑）则保留跟踪不删副本；
    /// 清理按本地副本路径匹配，不影响同一远端文件的其他独立编辑副本。
    /// 全程绑定打开时的主机：基线核对走 access（面板连着同一主机才复用，否则临时开连接），
    /// 回传连接按快照配置建立——面板此刻连着谁都不影响落点
    private func uploadEdited(_ file: WatchedFile) {
        let target = file.target
        queue.async { [self] in
            var stale = false
            if let stat = try? access(target, { client, sftp in try client.sftpStat(sftp, path: file.remote) }),
               file.remoteMtime > 0 {
                // mtime 基线拿得到才核对；size 变化而 mtime 不变几乎不可能，mtime 为主判
                stale = UInt64(stat.mtime) != file.remoteMtime || stat.size != file.remoteSize
            }
            MainThread.perform { [weak self] in
                guard let self else { return }
                func start() {
                    self.uploading.insert(file.key)
                    self.upload(local: file.local, name: file.name, target: target,
                                remotePath: file.remote, resume: false) { [weak self] ok in
                        guard let self else { return }
                        if ok {
                            // 上传快照之后本地又保存过：不删副本、更新基线等下轮再弹（防丢最后一笔改动）
                            let attrs = (try? FileManager.default.attributesOfItem(atPath: file.local.path)) ?? [:]
                            let size = (attrs[.size] as? Int) ?? file.size
                            let mtime = (attrs[.modificationDate] as? Date) ?? file.mtime
                            if size != file.size || mtime > file.mtime,
                               let idx = self.watched.firstIndex(where: { $0.local.path == file.local.path }) {
                                self.watched[idx] = WatchedFile(remote: file.remote, local: file.local, name: file.name,
                                                                target: file.target,
                                                                size: size, mtime: mtime,
                                                                remoteSize: file.remoteSize, remoteMtime: file.remoteMtime)
                            } else {
                                try? FileManager.default.removeItem(at: file.local)
                                self.watched.removeAll { $0.local.path == file.local.path }
                            }
                        }
                        self.uploading.remove(file.key)
                        if self.watched.isEmpty { self.stopWatching() }
                    }
                }
                if stale {
                    let confirm = PicotermDialog.run(title: L("远端文件已变化"),
                                                     content: PicotermDialog.message(
                                                        L("「%@」在编辑期间被服务器端修改过，回传将覆盖远端内容，仍要回传？", file.name)),
                                                     primaryTitle: L("覆盖回传"), cancelTitle: L("取消"))
                    guard confirm == .OK else { return }
                }
                start()
            }
        }
    }

    private var uploading: Set<String> = []

    private func disconnectInternal() {
        // 只在列表确实属于这台主机时记忆浏览位置：连接刚建立、首次列目录还没完成时
        // path 还是上一台主机的，存到这台名下会把下一台带回错误的目录
        if let current = connectedTo, sftp != nil, target?.identity == current {
            browsingStates[current] = BrowsingState(path: path, history: history, historyIndex: historyIndex)
        }
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        if let sftp { client?.sftpShutdown(sftp) }
        sftp = nil
        client?.close()
        client?.teardown()
        client = nil
        entries = []
        connectedTo = nil
        homePath = nil
        ownerNames = [:]
        history = []
        historyIndex = -1
        canGoBack = false
        canGoForward = false
    }
    /// 拖拽下载承诺（2026-10-25 用户指定，Berth/Termind 拖出下载口径）：
    /// 返回该条目的文件承诺代理（仅文件；未连接返回 nil）。代理生命周期由
    /// 调用方（文件面板）持有到拖拽结束
    func promiseDelegate(for entry: Entry, target snapshot: PanelTarget? = nil) -> SFTPPromiseDelegate? {
        guard connectedTo != nil, let target = resolve(snapshot) else { return nil }
        return SFTPPromiseDelegate(fileName: entry.name, config: target.config, host: target.identity,
                                   remote: target.remotePath(for: entry.name), size: entry.size)
    }
}


// MARK: - 拖出下载的文件承诺（NSFilePromiseProvider）：
// 拖动瞬间只承诺文件类型，落进 Finder/桌面后按目标路径异步下载，
// 进度与取消走底部传输条

final class SFTPPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    let fileName: String
    let config: SSHConfig
    let host: String
    let remote: String
    let size: UInt64
    /// 状态提示（主线程回调；面板接走显示到汇总栏）
    var onStatus: ((String) -> Void)?

    init(fileName: String, config: SSHConfig, host: String, remote: String, size: UInt64) {
        self.fileName = fileName
        self.config = config
        self.host = host
        self.remote = remote
        self.size = size
        super.init()
    }

    func makeProvider() -> NSFilePromiseProvider {
        let ext = (fileName as NSString).pathExtension
        let type = ext.isEmpty ? UTType.data : (UTType(filenameExtension: ext) ?? .data)
        return NSFilePromiseProvider(fileType: type.identifier, delegate: self)
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                             fileNameForType fileType: String) -> String {
        fileName
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                             operationQueueForFilePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = "picoterm.sftp.promise"
        return queue
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                             writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        onStatus?(L("拖出下载 %@ …", fileName))
        // 完成回调由 TransferRunner 的结束信号驱动（传输条可见进度/可取消）
        TransferRunner.download(config: config, host: host, remote: remote, name: fileName,
                                total: size, to: url) { ok, message in
            self.onStatus?(message)
            MainThread.perform {
                completionHandler(ok ? nil : SFTPPromiseError.failed(message))
            }
        }
    }
}

enum SFTPPromiseError: Error, CustomStringConvertible {
    case failed(String)

    var description: String { L("拖出下载失败") }
}
