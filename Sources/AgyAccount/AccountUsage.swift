import Foundation

struct UsageBucket: Equatable {
    var id: String
    var remaining: Double
    var resetTime: String
}

struct ColabUsageData: Equatable {
    var balance: Double
    var rateHourly: Double
    var activeAssignments: Int
}

struct UsageSnapshot: Equatable {
    var planID: String
    var planName: String
    var buckets: [UsageBucket]
    // 付费订阅才开放的 Gemini 4 模型对这个账号是不是锁着的。nil 表示没取到模型列表或无法判定。
    var modelsLocked: Bool? = nil
    // 这个账号在 Cloud Code 那边的 project。下次查询用它提前发额度请求。
    var project = ""
    var colab: ColabUsageData? = nil
}

struct UsagePlan {
    var id: String
    var name: String
    var project: String
}

protocol UsageFetching {
    // 一次查询从开始到结束最多用多久。等别的进程查完也用这个时限。
    var budget: TimeInterval { get }
    func fetch(
        _ logins: [(name: String, blob: String, project: String)],
        within seconds: TimeInterval
    ) -> [String: UsageSnapshot]
}

// loadCodeAssist 的回答。付费套餐在 paidTier，没有时用 currentTier。
func parsePlan(_ data: Data) -> UsagePlan? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    let tier = object["paidTier"] ?? object["currentTier"]
    let fields = tier as? [String: Any] ?? [:]
    let project = object["cloudaicompanionProject"]
    return UsagePlan(
        id: plain(tier as? String ?? fields["id"] as? String ?? ""),
        name: plain(fields["name"] as? String ?? ""),
        project: plain(project as? String ?? (project as? [String: Any])?["id"] as? String ?? "")
    )
}

// retrieveUserQuotaSummary 的回答。每组里的每一项是一个额度窗口。
func parseBuckets(_ data: Data) -> [UsageBucket]? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    var entries = object["buckets"] as? [[String: Any]] ?? []
    for group in object["groups"] as? [[String: Any]] ?? [] {
        entries += group["buckets"] as? [[String: Any]] ?? []
    }
    var buckets: [UsageBucket] = []
    for entry in entries {
        guard let id = entry["bucketId"] as? String,
              let remaining = (entry["remainingFraction"] as? NSNumber)?.doubleValue,
              entry["disabled"] as? Bool != true,
              !buckets.contains(where: { $0.id == plain(id) })
        else {
            continue
        }
        buckets.append(UsageBucket(
            id: plain(id),
            remaining: min(1, max(0, remaining)),
            resetTime: plain(entry["resetTime"] as? String ?? "")
        ))
    }
    return buckets
}

// fetchAvailableModels 的回答。套餐同样是 Pro，Google 只给付费订阅开放 Gemini 4 的 Carbon、Neon 等模型；
// 没开放的账号，列表里对应的是带 disabled 的占位项（实测；锁定账号里另有未禁用的内部项 gemini-4-hydrogen-sonar，所以不按 hydrogen 判）。
// loadCodeAssist 分不出这两种账号。
func parsePaidModelsLocked(_ data: Data) -> Bool? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let models = object["models"] as? [String: Any]
    else {
        return nil
    }
    let primary = models.compactMap { key, raw -> Bool? in
        let lower = key.lowercased()
        guard lower.hasPrefix("gemini-4-carbon") || lower.hasPrefix("gemini-4-neon") else {
            return nil
        }
        return (raw as? [String: Any])?["disabled"] as? Bool == true
    }
    if !primary.isEmpty {
        return !primary.contains(false)
    }
    let taggedPaidProLock = models.values.contains { raw in
        guard let entry = raw as? [String: Any],
              entry["disabled"] as? Bool == true,
              let description = entry["tagDescription"] as? String
        else {
            return false
        }
        return description.lowercased().contains("paid pro")
    }
    return taggedPaidProLock ? true : nil
}

// 记录带着邮箱。同一个名字后来存成了另一个登录时，旧记录不再显示。
func encodeUsage(_ snapshot: UsageSnapshot, email: String, fetchedAt: String) -> String {
    var object: [String: Any] = [
        "email": email,
        "fetched_at": fetchedAt,
        "plan_id": snapshot.planID,
        "plan_name": snapshot.planName,
        "project": snapshot.project,
        "buckets": snapshot.buckets.map { ["id": $0.id, "remaining": $0.remaining, "reset_time": $0.resetTime] },
    ]
    if let locked = snapshot.modelsLocked {
        object["models_locked"] = locked
    }
    if let colab = snapshot.colab {
        object["colab_balance"] = colab.balance
        object["colab_rate_hourly"] = colab.rateHourly
        object["colab_active_assignments"] = colab.activeAssignments
    }
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    return String(decoding: data, as: UTF8.self) + "\n"
}

func decodeUsage(_ data: Data, email: String) -> UsageSnapshot? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          object["email"] as? String == email
    else {
        return nil
    }
    let buckets = (object["buckets"] as? [[String: Any]] ?? []).compactMap { entry -> UsageBucket? in
        guard let id = entry["id"] as? String, let remaining = (entry["remaining"] as? NSNumber)?.doubleValue else {
            return nil
        }
        return UsageBucket(id: plain(id), remaining: min(1, max(0, remaining)), resetTime: plain(entry["reset_time"] as? String ?? ""))
    }
    var colab: ColabUsageData?
    if let balance = (object["colab_balance"] as? NSNumber)?.doubleValue,
       let rate = (object["colab_rate_hourly"] as? NSNumber)?.doubleValue,
       let active = (object["colab_active_assignments"] as? NSNumber)?.intValue
    {
        colab = ColabUsageData(balance: balance, rateHourly: rate, activeAssignments: max(0, active))
    }
    return UsageSnapshot(
        planID: plain(object["plan_id"] as? String ?? ""),
        planName: plain(object["plan_name"] as? String ?? ""),
        buckets: buckets,
        modelsLocked: (object["models_locked"] as? Bool) ?? (object["argon_locked"] as? Bool),
        project: plain(object["project"] as? String ?? ""),
        colab: colab
    )
}

// 记录是什么时候查的。读不出来时是 nil。
func usageFetchedAt(_ data: Data) -> Date? {
    let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    return (object?["fetched_at"] as? String).flatMap(parseTimestamp)
}

// agy 自己记下的当前登录的额度（~/.gemini/antigravity-cli/cache/quota_snapshot.json）。agy 用着的时候大约每分钟写一次，闲着时不写（实测）。
struct LiveQuota: Equatable {
    var updatedAt: Date
    var buckets: [UsageBucket]
}

func parseLiveQuota(_ data: Data) -> LiveQuota? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let updatedAt = (object["updated_at"] as? String).flatMap(parseTimestamp),
          let quota = object["quota"] as? [String: Any]
    else {
        return nil
    }
    // 一项不对就跳过这一项：剩余比例必须是 0 到 1 之间的数（JSON 的 true/false 也会被读成 NSNumber，不算），
    // 没用满时还要有读得出来的重置时间。跳过的那一项照记录显示；跳过的是周额度时整个快照都不用。
    let buckets = quota.keys.sorted().compactMap { id -> UsageBucket? in
        guard let entry = quota[id] as? [String: Any],
              let number = entry["remaining_fraction"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, (0 ... 1).contains(number.doubleValue)
        else {
            return nil
        }
        let reset = plain(entry["reset_time"] as? String ?? "")
        guard number.doubleValue >= 1 || parseTimestamp(reset) != nil else {
            return nil
        }
        return UsageBucket(id: plain(id), remaining: number.doubleValue, resetTime: reset)
    }
    return LiveQuota(updatedAt: updatedAt, buckets: buckets)
}

// 文件里没有邮箱，切换之后还开着的旧 agy 会话也会写它，所以只在它和这个账号的记录对得上时才用：
// 比记录新，并且周额度没用满、重置时间和记录里的一样。没用满时每次查询的重置时间都不变；
// 用满时重置时间跟着查询时间走，当不了凭据（实测）。只换记录里本来就有的几项，套餐和“非付费”仍按记录。
func applyLiveQuota(_ live: LiveQuota, to record: UsageSnapshot, fetchedAt: Date?) -> UsageSnapshot? {
    guard let fetchedAt, live.updatedAt > fetchedAt,
          let weekly = record.buckets.first(where: { $0.id == "gemini-weekly" }), weekly.remaining < 1,
          let reset = parseTimestamp(weekly.resetTime),
          let liveWeekly = live.buckets.first(where: { $0.id == "gemini-weekly" }),
          parseTimestamp(liveWeekly.resetTime) == reset
    else {
        return nil
    }
    var mixed = record
    mixed.buckets = record.buckets.map { bucket in live.buckets.first { $0.id == bucket.id } ?? bucket }
    return mixed
}

// g1-pro-tier 显示成 Pro，free-tier 显示成 Free。认不出来时用上游给的名字。
func planLabel(id: String, name: String) -> String {
    let words = id.split(separator: "-").map(String.init)
    if words.count >= 2, words.last == "tier", id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) {
        let core = words.dropLast().drop { $0 == "g1" }
        if !core.isEmpty {
            return core.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
    }
    let shown = String(plain(name).prefix(24))
    return shown.isEmpty ? "—" : shown
}

func parseTimestamp(_ text: String) -> Date? {
    let whole = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    return ISO8601DateFormatter().date(from: whole)
}

// 满额时不显示重置时间。过了重置时间，这一项已经恢复，按 100% 显示。
func bucketText(_ bucket: UsageBucket?, now: Date, timeZone: TimeZone) -> String {
    guard let bucket else {
        return "—"
    }
    let reset = parseTimestamp(bucket.resetTime)
    if let reset, now >= reset {
        return "100%"
    }
    var percent = Int((bucket.remaining * 100).rounded())
    if bucket.remaining < 1 {
        percent = min(percent, 99)
    }
    if bucket.remaining > 0 {
        percent = max(percent, 1)
    }
    guard percent < 100, let reset else {
        return "\(percent)%"
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "MM-dd HH:mm"
    return "\(percent)% \(formatter.string(from: reset))"
}

// 一个账号要显示的文字。list 和菜单栏面板用同一份。
// 没有的额度是 nil：不显示横线，也不占一列。有的几项合成最后一格，列对齐只保持到套餐名。
public struct UsageText: Equatable {
    public var plan: String
    public var fiveHour: String?
    public var weekly: String?
    public var colabBalance: String?
    public var colabRate: String?
    public var colabActive: String?
    public var colabActiveCount: Int
    public var isColab: Bool

    public init(
        plan: String,
        fiveHour: String? = nil,
        weekly: String? = nil,
        colabBalance: String? = nil,
        colabRate: String? = nil,
        colabActive: String? = nil,
        colabActiveCount: Int = 0,
        isColab: Bool = false
    ) {
        self.plan = plan
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.colabBalance = colabBalance
        self.colabRate = colabRate
        self.colabActive = colabActive
        self.colabActiveCount = colabActiveCount
        self.isColab = isColab
    }

    var cells: [String] {
        if isColab {
            return [colabBalance ?? "—", colabRate ?? "—", colabActive ?? "—"]
        }
        var row = [plan]
        let quotas = [
            fiveHour.map { "5h \($0)" },
            weekly.map { "7d \($0)" },
        ].compactMap { $0 }
        if !quotas.isEmpty {
            row.append(quotas.joined(separator: "  "))
        }
        return row
    }
}

// unpaid 给套餐名加上“非付费”的标记：套餐不是免费档，但付费订阅才开放的模型锁着。
func usageText(
    _ snapshot: UsageSnapshot,
    now: Date,
    timeZone: TimeZone,
    unpaid: (String) -> String = { $0 }
) -> UsageText {
    if let colab = snapshot.colab {
        let balance = String(format: "%.2f CU", colab.balance)
        let rate = String(format: "%.2f/hr", colab.rateHourly)
        let active = "\(colab.activeAssignments) active"
        return UsageText(
            plan: balance,
            colabBalance: balance,
            colabRate: rate,
            colabActive: active,
            colabActiveCount: colab.activeAssignments,
            isColab: true
        )
    }
    let label = planLabel(id: snapshot.planID, name: snapshot.planName)
    func text(_ match: (String) -> Bool) -> String? {
        guard let bucket = snapshot.buckets.first(where: { match($0.id) }) else {
            return nil
        }
        return bucketText(bucket, now: now, timeZone: timeZone)
    }
    return UsageText(
        plan: snapshot.modelsLocked == true && snapshot.planID != "free-tier" ? unpaid(label) : label,
        fiveHour: text { $0 == "gemini-5h" },
        weekly: text { $0 == "gemini-weekly" }
    )
}

// 没有任何一行带额度时，保持原来的两列写法，不补空格。
func alignedRows(_ rows: [[String]]) -> [String] {
    let columns = rows.map(\.count).max() ?? 0
    guard columns > 2 else {
        return rows.map { $0.joined(separator: "  ") }
    }
    let widths = (0 ..< columns).map { column in
        rows.compactMap { $0.count > column ? displayWidth($0[column]) : nil }.max() ?? 0
    }
    return rows.map { row in
        let padded = row.enumerated().map { column, cell in
            column == row.count - 1 ? cell : cell + String(repeating: " ", count: widths[column] - displayWidth(cell))
        }
        return padded.joined(separator: "  ")
    }
}

// 中日韩文字和全角标点在终端里占两列。
func displayWidth(_ text: String) -> Int {
    text.unicodeScalars.reduce(0) { width, scalar in
        switch scalar.value {
        case 0x1100 ... 0x115F, 0x2E80 ... 0xA4CF, 0xAC00 ... 0xD7A3, 0xF900 ... 0xFAFF, 0xFE30 ... 0xFE4F,
             0xFF00 ... 0xFF60, 0xFFE0 ... 0xFFE6:
            return width + 2
        default:
            return width + 1
        }
    }
}

// 这些字符串来自网络，会被写进记录并显示在终端里，所以去掉控制字符并限制长度。
private func plain(_ value: String) -> String {
    String(String.UnicodeScalarView(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }).prefix(64))
}
