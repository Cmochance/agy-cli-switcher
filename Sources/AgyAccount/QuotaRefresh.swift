import Darwin
import Foundation

// request：面板自动启动的那一次带上的编号（refresh quota --if-stale <编号>）。查询进程拿到 usage.lock 之后按 quotaLookupTargets
// 再算一次，只查还该查的账号；查完或者不用查，都把这个编号记进 usage-status.json，面板看到自己的编号就知道这一次结束了。
// nil 是普通的查询。
protocol QuotaRefreshStarting {
    func startDetached(request: String?)
    func spawnWorker(request: String?)
}

extension QuotaRefreshStarting {
    func startDetached() {
        startDetached(request: nil)
    }
}

// 额度记录查过不到这么久就算新的。面板自动启动查询也至少隔这么久，上一次没查到也一样，免得断网时每次打开都发请求。
public let quotaFreshness: TimeInterval = 60

// 一个账号（名字和它现在存的邮箱），以及对得上这个邮箱的额度记录是什么时候查的。还没有这样的记录时是 nil。
struct QuotaRecord: Equatable {
    var name: String
    var email: String
    var fetchedAt: Date?
}

// 一个账号：名字和它当时存的邮箱。
struct CheckedAccount: Hashable {
    var name: String
    var email: String
}

// 某一次查询里没查到的账号。旧格式的 usage-status.json 只记了名字，email 和 at 是 nil，不能凭它跳过一个账号。
struct FailedLookup: Equatable {
    var name: String
    var email: String?
    var at: Date?
}

// 现在该查哪些账号。面板打开时（不为空就启动）和 refresh quota --if-stale 拿到锁之后（只查这些）都按这一条。
// 一个账号不用查：它的记录是 60 秒内查的，或者 60 秒内查过它（同一个名字、同一个邮箱）而没查到。
// 按名字加邮箱认人：名字后来存成了另一个邮箱，就是一个新的账号，前一个邮箱的结果不算它的。
// “60 秒内”只认 0 到 60 秒：时钟往回拨之后，记在将来的时间不算新。
func quotaLookupTargets(_ records: [QuotaRecord], failed: [FailedLookup], at now: Date) -> [String] {
    func recent(_ date: Date?) -> Bool {
        guard let date else {
            return false
        }
        let age = now.timeIntervalSince(date)
        return age >= 0 && age < quotaFreshness
    }
    return records.filter { record in
        !recent(record.fetchedAt)
            && !failed.contains { $0.name == record.name && $0.email == record.email && recent($0.at) }
    }.map(\.name)
}

// 面板打开时要不要在后台查一次额度。due 是 quotaLookupTargets 不为空；sinceLastStart 是面板上一次自动启动查询过了多久，
// 没启动过是 nil。面板自己再限一次流：同一种账号 60 秒内最多自动启动一次。
public func shouldRefreshQuota(due: Bool, sinceLastStart: TimeInterval?) -> Bool {
    due && (sinceLastStart.map { $0 >= quotaFreshness } ?? true)
}

// 切换完成后另起一个进程去查额度。切换不等查询结束，也不受它的结果影响。
// startDetached 启动一个只负责转手的进程并等它退出；真正查询的进程由它启动，
// 自成一个会话，标准输入输出都接到 /dev/null，不再有父进程。
// 这样菜单里随后换成 agy 的那个进程下面不会留下僵尸进程。
struct SelfSpawner: QuotaRefreshStarting {
    var executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
    var prefix: [String] = []

    func startDetached(request: String?) {
        spawnDetachedHandoff(executable: executable, arguments: prefix + ["refresh", "quota", "--detach"] + staleFlag(request))
    }

    func spawnWorker(request: String?) {
        _ = spawnDetachedProcess(executable: executable, arguments: prefix + ["refresh", "quota"] + staleFlag(request), ownSession: true)
    }

    private func staleFlag(_ request: String?) -> [String] {
        request.map { ["--if-stale", $0] } ?? []
    }
}

func spawnDetachedHandoff(executable: String, arguments: [String]) {
    guard let pid = spawnDetachedProcess(executable: executable, arguments: arguments, ownSession: false) else {
        return
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
}

func spawnDetachedProcess(executable: String, arguments: [String], ownSession: Bool) -> pid_t? {
    var actions: posix_spawn_file_actions_t?
    guard posix_spawn_file_actions_init(&actions) == 0 else {
        return nil
    }
    defer { posix_spawn_file_actions_destroy(&actions) }
    var attributes: posix_spawnattr_t?
    guard posix_spawnattr_init(&attributes) == 0 else {
        return nil
    }
    defer { posix_spawnattr_destroy(&attributes) }
    for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
        posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0)
    }
    if ownSession {
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
    }
    let strings = ([executable] + arguments).map { strdup($0) }
    defer { strings.forEach { free($0) } }
    var argv = strings + [nil]
    var pid: pid_t = 0
    let started = argv.withUnsafeMutableBufferPointer { buffer in
        posix_spawn(&pid, executable, &actions, &attributes, buffer.baseAddress, environ)
    }
    return started == 0 ? pid : nil
}
