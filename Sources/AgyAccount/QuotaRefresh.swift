import Darwin
import Foundation

// onlyIfStale：拿到 usage.lock 之后再看一次，额度记录还新就不查（refresh quota --if-stale）。只给面板自动启动的那一次用。
protocol QuotaRefreshStarting {
    func startDetached(onlyIfStale: Bool)
    func spawnWorker(onlyIfStale: Bool)
}

extension QuotaRefreshStarting {
    func startDetached() {
        startDetached(onlyIfStale: false)
    }
}

// 额度记录查过不到这么久就算新的。面板自动启动查询也至少隔这么久，上一次没查到也一样，免得断网时每次打开都发请求。
public let quotaFreshness: TimeInterval = 60

// 一个账号对得上现在邮箱的额度记录是什么时候查的。还没有这样的记录时是 nil。
struct QuotaRecord: Equatable {
    var name: String
    var fetchedAt: Date?
}

// 现在要不要再查一次额度。面板打开时和 refresh quota --if-stale 拿到锁之后都按这一条判断。
// 60 秒内刚查完过一轮：那一轮见过的账号都算查过了，查到的记录是新的，没查到的在它的 failed 里；只有还没有记录、
// 也不在 failed 里的名字（这之后才存的）要查。没有这样一轮时，有账号还没有记录、或者记录查过 60 秒以上就要查。没有账号时不查。
func quotaLookupDue(_ records: [QuotaRecord], status: UsageStatus, at now: Date) -> Bool {
    let recent = status.finishedAt.map { now.timeIntervalSince($0) < quotaFreshness } ?? false
    return records.contains { record in
        guard let fetched = record.fetchedAt else {
            return !(recent && status.failed.contains(record.name))
        }
        return !recent && now.timeIntervalSince(fetched) >= quotaFreshness
    }
}

// 面板打开时要不要在后台查一次额度。due 是 quotaLookupDue 的结果；sinceLastStart 是面板上一次自动启动查询过了多久，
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

    func startDetached(onlyIfStale: Bool) {
        spawnDetachedHandoff(executable: executable, arguments: prefix + ["refresh", "quota", "--detach"] + staleFlag(onlyIfStale))
    }

    func spawnWorker(onlyIfStale: Bool) {
        _ = spawnDetachedProcess(executable: executable, arguments: prefix + ["refresh", "quota"] + staleFlag(onlyIfStale), ownSession: true)
    }

    private func staleFlag(_ onlyIfStale: Bool) -> [String] {
        onlyIfStale ? ["--if-stale"] : []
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
