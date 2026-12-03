import AppKit
import PicotermCore

/// 真实栈探针：`Picoterm --probe-sftp-switch`（退出码 = 失败项数）。
/// 验证「切换服务器/目录后，带着旧快照的文件操作不会落到新主机/新目录」与传输的续传判定——
/// 面板的文件操作在点击与执行之间隔着确认框/命名框或排在前面的连接任务，目标错位会改错文件。
/// 前置：本机两个用户态 sshd（127.0.0.1:2222 / 2223，同一 host key 与 authorized key），
/// 密钥与目录由环境变量 PICOTERM_E2E_DIR 给出（默认 /tmp/picoterm-e2e）：
///     D=$PWD/e2e; ssh-keygen -t ed25519 -N "" -f $D/hostkey; ssh-keygen -t ed25519 -N "" -f $D/client
///     cp $D/client.pub $D/authorized_keys
///     for p in 2222 2223; do printf 'Port %s\nListenAddress 127.0.0.1\nHostKey %s/hostkey\nAuthorizedKeysFile %s/authorized_keys\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPubkeyAuthentication yes\nUsePAM no\nStrictModes no\nSubsystem sftp /usr/libexec/sftp-server\n' $p $D $D > $D/sshd_$p.conf; /usr/sbin/sshd -D -f $D/sshd_$p.conf -E $D/$p.log & done
/// 纯文件系统断言；首次连接会把两台测试主机写进 ~/.ssh/known_hosts（跑完自行清理）。
/// 走不到确认框的路径才在这里测（探针不弹窗，需要确认的地方由调用方直接给答案）
@MainActor
enum SftpSwitchProbe {
    private static let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PICOTERM_E2E_DIR"]
                                  ?? "/tmp/picoterm-e2e", isDirectory: true)
    private static var failures = 0
    /// 状态栏提示流水：操作收尾以「收尾提示文本」为准（取消路径不刷列表，不能等 onChanged）
    private static var statuses: [String] = []

    static func run() {
        let fm = FileManager.default
        let key = base.appendingPathComponent("client").path
        guard fm.fileExists(atPath: key) else {
            print("缺少测试密钥 \(key)（见文件头注释起测试 sshd）")
            exit(2)
        }
        // /tmp 是 /private/tmp 的软链：断言比较的路径先取物理路径
        let rootA = canonical(base.appendingPathComponent("rootA"))
        let rootB = canonical(base.appendingPathComponent("rootB"))
        for root in [rootA, rootB] {
            try? fm.removeItem(at: root)
            do { try fm.createDirectory(at: root, withIntermediateDirectories: true) } catch {
                print("建测试目录失败 \(error)")
                exit(2)
            }
        }
        let user = NSUserName()
        let configA = SSHConfig(host: "127.0.0.1", port: 2222, user: user, auth: .key(path: key, passphrase: ""))
        let configB = SSHConfig(host: "127.0.0.1", port: 2223, user: user, auth: .key(path: key, passphrase: ""))
        let service = SFTPService.shared
        service.onStatus = { statuses.append($0) }
        func a(_ name: String) -> URL { rootA.appendingPathComponent(name) }
        func b(_ name: String) -> URL { rootB.appendingPathComponent(name) }
        func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }

        // ---------- R1：A 的列表项 + 已切到 B 的面板 → 删除不得落到 B ----------
        write(a("victim.txt"), "A-victim")
        write(b("victim.txt"), "B-victim")
        guard connect(service, configA, dir: rootA) else { finish() }
        // 用户在 A 的列表上点删除的瞬间定格的快照（FilePanelView 在确认框之前取）
        guard let snapshotA = service.target,
              let victimA = service.entries.first(where: { $0.name == "victim.txt" }) else {
            fail("R1 前置：A 列表里应有 victim.txt"); finish()
        }
        // 确认框开着时切到了 B → 用户点「删除」
        guard connect(service, configB, dir: rootB) else { finish() }
        var mark = statuses.count
        service.remove(entries: [victimA], target: snapshotA)
        waitStatus(after: mark, "已删除", "删除失败", "取消", "未连接")
        verify(exists(b("victim.txt")), "R1 切到 B 后带 A 旧快照的删除不得删掉 B 的同名文件",
               "B 的 victim.txt 被删了")
        verify(exists(a("victim.txt")), "R1 被取消的操作也不得动 A 的文件")

        // 对照：对着 B 当前列表的删除照常生效，且只动 B
        guard let victimB = service.entries.first(where: { $0.name == "victim.txt" }) else {
            fail("R1 对照前置：B 列表里应有 victim.txt"); finish()
        }
        mark = statuses.count
        service.remove(entries: [victimB])
        waitStatus(after: mark, "已删除", "删除失败", "取消", "未连接")
        verify(!exists(b("victim.txt")) && exists(a("victim.txt")), "R1 对照：对当前列表的删除正常生效且只动当前主机")

        // ---------- R2：A 的条目 + 保存面板期间面板切到 B → 下载内容必须是 A 的 ----------
        write(a("data.txt"), "A-DATA")
        write(b("data.txt"), "B-DATA")
        guard connect(service, configA, dir: rootA) else { finish() }
        guard let dataA = service.entries.first(where: { $0.name == "data.txt" }) else {
            fail("R2 前置：A 列表里应有 data.txt"); finish()
        }
        let snapshotA2 = service.target
        guard connect(service, configB, dir: rootB) else { finish() }
        let dl = fm.temporaryDirectory.appendingPathComponent("picoterm-e2e-dl-\(UUID().uuidString).txt")
        mark = statuses.count
        service.download(entry: dataA, to: dl, target: snapshotA2)
        waitStatus(after: mark, "已下载", "下载失败")
        verify(read(dl) == "A-DATA", "R2 切到 B 后下载 A 的条目必须拿到 A 的内容", "实际=\(read(dl) ?? "nil")")

        // ---------- R3：面板在 B，带 A 旧快照的上传必须落到 A ----------
        let up = fm.temporaryDirectory.appendingPathComponent("picoterm-e2e-up-\(UUID().uuidString).txt")
        write(up, "UP-CONTENT")
        try? fm.removeItem(at: a("stale-up.txt"))
        try? fm.removeItem(at: b("stale-up.txt"))
        mark = statuses.count
        service.upload(local: up, name: "stale-up.txt", target: snapshotA2)
        waitStatus(after: mark, "已上传", "上传失败", "已取消上传")
        verify(exists(a("stale-up.txt")), "R3 带 A 旧快照的上传必须落到 A", "A 上没有")
        verify(!exists(b("stale-up.txt")), "R3 带 A 旧快照的上传不得落到 B", "B 上出现了")

        // 连接窗口期（界面还是 A 的列表、面板正在连 B）松手拖入：目标仍是界面上那份 A 的列表
        try? fm.removeItem(at: a("torn-up.txt"))
        try? fm.removeItem(at: b("torn-up.txt"))
        guard connect(service, configA, dir: rootA) else { finish() }
        service.connectIfNeeded(config: configB)
        // 不泵运行循环，直接取拖入瞬间的快照（此时 B 的首次列目录还没开始）
        guard let torn = service.target else { fail("R3b 前置：应有目标快照"); finish() }
        mark = statuses.count
        service.upload(local: up, name: "torn-up.txt", target: torn)
        waitStatus(after: mark, "已上传", "上传失败", "已取消上传")
        verify(exists(a("torn-up.txt")), "R3b 连接窗口期拖入的文件必须落到界面所示的主机 A", "A 上没有")
        verify(!exists(b("torn-up.txt")), "R3b 连接窗口期拖入的文件不得落到正在连接的 B", "B 上出现了")
        guard switchTo(service, configB) else { finish() }

        // ---------- R4：上传落点判定（TransferRunner 独立连接，A） ----------
        let content = String(repeating: "L", count: 200_000)
        let local = fm.temporaryDirectory.appendingPathComponent("picoterm-e2e-big-\(UUID().uuidString).txt")
        write(local, content)
        /// 上传并回报结果与「是否问过覆盖」
        func runnerUpload(to remote: URL, allowResume: Bool = true, answer: Bool = true)
            -> (ok: Bool, asked: Int, message: String) {
            var result: (Bool, Int, String) = (false, 0, "")
            TransferRunner.upload(config: configA, host: configA.connectionIdentity, local: local,
                                  remote: remote.path, name: "cfg.txt", allowResume: allowResume,
                                  confirmOverwrite: { _ in result.1 += 1; return answer }) { ok, message in
                result.0 = ok
                result.2 = message
            }
            _ = spin { result.2.isEmpty == false }
            return result
        }
        // a) 远端是另一个更小的同名文件：必须问，确认后整体覆盖，不得拼接
        write(a("cfg.txt"), "SERVER-ORIGINAL")
        var r = runnerUpload(to: a("cfg.txt"))
        verify(r.asked == 1, "R4a 远端是另一个更小的同名文件时必须弹覆盖确认", "问了几次=\(r.asked)")
        verify(read(a("cfg.txt")) == content, "R4a 确认覆盖后远端必须整体等于本地文件",
               "远端内容开头=\(read(a("cfg.txt"))?.prefix(40) ?? "nil")")
        // b) 远端是本文件上次中断的前缀：不问，续传
        write(a("cfg.txt"), String(content.prefix(150_000)))
        r = runnerUpload(to: a("cfg.txt"))
        verify(r.asked == 0, "R4b 远端是本文件的半截时不弹确认直接续传", "问了几次=\(r.asked)")
        verify(r.ok && read(a("cfg.txt")) == content, "R4b 续传后远端必须完整等于本地文件")
        verify(r.message.contains("断点续传"), "R4b 续传应如实提示", r.message)
        // c) 远端不存在：不问直接传
        try? fm.removeItem(at: a("cfg.txt"))
        r = runnerUpload(to: a("cfg.txt"))
        verify(r.asked == 0 && r.ok && read(a("cfg.txt")) == content, "R4c 远端不存在时不弹确认直接上传")
        // d) 用户拒绝覆盖：远端原样保留
        write(a("cfg.txt"), "KEEP-ME")
        r = runnerUpload(to: a("cfg.txt"), answer: false)
        verify(r.asked == 1 && !r.ok && read(a("cfg.txt")) == "KEEP-ME", "R4d 拒绝覆盖后远端原样保留",
               "远端=\(read(a("cfg.txt")) ?? "nil")")
        // e) 尾部不同但开头相同的另一个文件（同格式日志）：靠尾段比对识别，不得当断点
        var lookAlike = String(content.prefix(150_000))
        lookAlike.removeLast(500)
        lookAlike += String(repeating: "X", count: 500)
        write(a("cfg.txt"), lookAlike)
        r = runnerUpload(to: a("cfg.txt"))
        verify(r.asked == 1, "R4e 开头相同、尾段不同的另一个文件不得当断点续传", "问了几次=\(r.asked)")
        verify(read(a("cfg.txt")) == content, "R4e 覆盖后远端必须整体等于本地文件")

        // ---------- R5：下载侧同款（本地已有更小的另一个同名文件不得被拼接） ----------
        let remoteBig = a("big.dat")
        write(remoteBig, content)
        let localOld = fm.temporaryDirectory.appendingPathComponent("picoterm-e2e-old-\(UUID().uuidString).dat")
        write(localOld, "OLD-LOCAL-CONTENT")
        TransferRunner.download(config: configA, host: configA.connectionIdentity, remote: remoteBig.path,
                                name: "big.dat", total: UInt64(content.utf8.count), to: localOld) { _, _ in }
        _ = spin { read(localOld)?.count == content.utf8.count }
        verify(read(localOld) == content, "R5a 本地是另一个更小的同名文件时必须整体重下，不得拼接",
               "本地内容开头=\(read(localOld)?.prefix(40) ?? "nil")")
        write(localOld, String(content.prefix(150_000)))
        TransferRunner.download(config: configA, host: configA.connectionIdentity, remote: remoteBig.path,
                                name: "big.dat", total: UInt64(content.utf8.count), to: localOld) { _, _ in }
        _ = spin { read(localOld)?.count == content.utf8.count }
        verify(read(localOld) == content, "R5b 本地是本文件的半截时续传后必须完整")

        // ---------- R6：带 A 旧快照的改名/新建，在面板切到 B 后一律取消 ----------
        guard connect(service, configA, dir: rootA) else { finish() }
        guard let cfgA = service.entries.first(where: { $0.name == "cfg.txt" }) else {
            fail("R6 前置：A 列表里应有 cfg.txt"); finish()
        }
        let snapshotA3 = service.target
        guard connect(service, configB, dir: rootB) else { finish() }
        mark = statuses.count
        service.rename(entry: cfgA, to: "renamed.txt", target: snapshotA3)
        waitStatus(after: mark, "已重命名", "重命名失败", "取消", "未连接")
        verify(exists(a("cfg.txt")) && !exists(a("renamed.txt")) && !exists(b("renamed.txt")),
               "R6a 带 A 旧快照的改名在切到 B 后必须取消")
        mark = statuses.count
        service.makeDirectory(named: "stale-dir", target: snapshotA3)
        waitStatus(after: mark, "已创建目录", "创建目录失败", "取消", "未连接")
        verify(!exists(a("stale-dir")) && !exists(b("stale-dir")), "R6b 带 A 旧快照的新建目录在切到 B 后必须取消")

        // ---------- R8：本地编辑回传的调用形态（resume=false + 打开时的远端路径 + 打开时的主机快照）----------
        // 面板在 B、A 与 B 上有同路径文件：回传只能改 A 的那份
        write(a("edit.txt"), "A-OLD")
        write(b("edit.txt"), "B-ORIGINAL")
        let edited = fm.temporaryDirectory.appendingPathComponent("picoterm-e2e-edit-\(UUID().uuidString).txt")
        write(edited, "A-EDITED")
        mark = statuses.count
        service.upload(local: edited, name: "edit.txt", target: snapshotA3,
                       remotePath: snapshotA3?.remotePath(for: "edit.txt"), resume: false)
        waitStatus(after: mark, "已上传", "上传失败", "已取消上传")
        verify(read(a("edit.txt")) == "A-EDITED", "R8 面板在 B 时编辑回传必须写回打开它的主机 A",
               "A=\(read(a("edit.txt")) ?? "nil")")
        verify(read(b("edit.txt")) == "B-ORIGINAL", "R8 编辑回传不得覆盖 B 上的同路径文件",
               "B=\(read(b("edit.txt")) ?? "nil")")

        // ---------- R9：「移动到…」的相对目标目录按面板目录解析（不是登录 home）----------
        write(a("move-me.txt"), "m")
        try? fm.createDirectory(at: a("inbox"), withIntermediateDirectories: true)
        guard connect(service, configA, dir: rootA) else { finish() }
        guard let moveMe = service.entries.first(where: { $0.name == "move-me.txt" }) else {
            fail("R9 前置：A 列表里应有 move-me.txt"); finish()
        }
        var movedFailed: [String] = []
        service.move(entries: [moveMe], toDirectory: "inbox") { movedFailed = $0 }
        _ = spin { exists(a("inbox/move-me.txt")) || !movedFailed.isEmpty }
        verify(exists(a("inbox/move-me.txt")) && !exists(a("move-me.txt")),
               "R9 相对目标目录应按面板当前目录解析", "inbox 里=\(exists(a("inbox/move-me.txt"))) 失败项=\(movedFailed)")

        // ---------- R10：导航 / 跟随 / 探测同样不得跨主机 ----------
        guard let snapshotA4 = service.target else { fail("R10 前置：应有目标快照"); finish() }
        guard connect(service, configB, dir: rootB) else { finish() }
        try? fm.createDirectory(at: b("sub"), withIntermediateDirectories: true)
        mark = statuses.count
        service.list(snapshotA4.dir, target: snapshotA4) // 双击 A 的目录时面板已切到 B
        waitStatus(after: mark, "取消", "未连接")
        verify(service.path == rootB.path + "/", "R10a 带 A 旧快照的导航在面板切到 B 后必须取消", "实际=\(service.path)")
        service.followTerminal(rootA.path + "/", identity: configA.connectionIdentity)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        verify(service.path == rootB.path + "/", "R10b A 会话报来的终端目录不得让面板离开 B", "实际=\(service.path)")
        service.followTerminal(rootB.path + "/sub/", identity: configB.connectionIdentity)
        _ = spin { service.path == rootB.path + "/sub/" }
        verify(service.path == rootB.path + "/sub/", "R10c 本主机报来的终端目录照常跟随", "实际=\(service.path)")
        var probed: String?? = .none
        service.probeTerminalDirectory(clientPort: 1, identity: configA.connectionIdentity) { probed = .some($0) }
        _ = spin { probed != .none }
        verify(probed == .some(nil), "R10d 面板不在会话主机上时不得做目录探测")

        // ---------- R11：同一路径的并发上传只放行一个（否则两份内容交错写坏远端）----------
        let race = a("race.txt")
        try? fm.removeItem(at: race)
        let one = String(repeating: "1", count: 300_000), two = String(repeating: "2", count: 300_000)
        let u1 = fm.temporaryDirectory.appendingPathComponent("picoterm-e2e-u1-\(UUID().uuidString).txt")
        let u2 = fm.temporaryDirectory.appendingPathComponent("picoterm-e2e-u2-\(UUID().uuidString).txt")
        write(u1, one)
        write(u2, two)
        var raced: [(ok: Bool, message: String)] = []
        for local in [u1, u2] {
            TransferRunner.upload(config: configA, host: configA.connectionIdentity, local: local,
                                  remote: race.path, name: "race.txt", allowResume: false,
                                  confirmOverwrite: { _ in true }) { ok, message in raced.append((ok, message)) }
        }
        _ = spin { raced.count == 2 }
        verify(raced.filter(\.ok).count == 1 && raced.contains { $0.message.contains("正在上传") },
               "R11 同一路径的并发上传只放行一个", "结果=\(raced.map { "\($0.ok):\($0.message)" })")
        verify([one, two].contains(read(race)), "R11 远端必须是其中一份完整内容")

        // ---------- R7：切回主机应恢复上次浏览的目录；目录没了则回 home ----------
        guard connect(service, configA, dir: rootA) else { finish() }
        guard switchTo(service, configB) else { finish() }
        guard switchTo(service, configA) else { finish() }
        verify(service.path == rootA.path + "/", "R7a 切回 A 应恢复到上次浏览的目录", "实际=\(service.path)")
        guard switchTo(service, configB) else { finish() }
        try? fm.removeItem(at: rootA)
        guard switchTo(service, configA) else { finish() }
        verify(service.connectedTo == configA.connectionIdentity && service.path != rootA.path + "/",
               "R7b 记忆的目录已被删除时应照常连上并回 home", "实际=\(service.path)")

        finish()
    }

    // MARK: 工具

    private static func finish() -> Never {
        print(failures == 0 ? "PROBE RESULT: all checks passed" : "PROBE RESULT: \(failures) check(s) failed")
        exit(failures > 0 ? 1 : 0)
    }

    private static func verify(_ ok: Bool, _ name: String, _ detail: String = "") {
        if ok { print("  ✓ \(name)") } else { failures += 1; print("  ✗ \(name) \(detail)") }
    }

    @discardableResult
    private static func fail(_ name: String) -> Bool {
        verify(false, name)
        return false
    }

    private static func write(_ url: URL, _ text: String) {
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func read(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    private static func canonical(_ url: URL) -> URL {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard realpath(url.path, &buffer) != nil else { return url }
        return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
    }

    /// 泵主运行循环等服务队列的异步收尾（服务的提示/刷新都经 MainThread.perform 回主线程）
    private static func spin(timeout: TimeInterval = 30, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    /// 等第 index 条之后出现含任一关键字的收尾提示
    private static func waitStatus(after index: Int, _ keywords: String...) {
        _ = spin { statuses.dropFirst(index).contains { s in keywords.contains { s.contains($0) } } }
    }

    /// 连上并进入指定目录
    private static func connect(_ service: SFTPService, _ config: SSHConfig, dir: URL) -> Bool {
        guard switchTo(service, config) else { return false }
        service.list(dir.path + "/")
        return spin({ service.path == dir.path + "/" && !service.entries.isEmpty })
            ? true : fail("列目录 \(dir.path)")
    }

    /// 只切主机，等首次列目录完成（切回时即恢复的目录，不额外 list）
    private static func switchTo(_ service: SFTPService, _ config: SSHConfig) -> Bool {
        // 已停在这台主机且列好了：没有新的「已连接」提示可等，直接算切换完成。
        // 以目标快照为准而不是「列表非空」——空目录的列表本来就没有条目
        let settledState = { service.connectedTo == config.connectionIdentity
            && service.target?.identity == config.connectionIdentity }
        if settledState() { return true }
        let mark = statuses.count
        service.connectIfNeeded(config: config)
        // 「已连接」提示排在首次列目录之后，等它才算切换收尾（之后取的快照不会再被切换流程改写）
        let settled = spin(timeout: 15) {
            if statuses.dropFirst(mark).contains(where: { $0.contains("连接失败") }) { return true }
            return settledState() && statuses.dropFirst(mark).contains { $0.contains("已连接") }
        }
        guard settled, service.connectedTo == config.connectionIdentity else {
            return fail("连接 \(config.connectionIdentity)")
        }
        return true
    }
}
