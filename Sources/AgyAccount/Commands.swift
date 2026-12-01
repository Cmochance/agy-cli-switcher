import Foundation

enum AccountCommandKind {
    case current
    case list
    case save(String, force: Bool, expecting: String?)
    case choose
    case add(handoff: Bool)
    case change(String, RelaunchRequest, expecting: String?)
    case next
    case refreshQuota(request: String?)
    case refreshQuotaDetached(request: String?)
    case rename(from: String?, to: String)
    case move(String, to: String)
    case remove(String, force: Bool, expecting: String?)
    case guardStatus
    case guardSet(Bool)
    case guardDetach
    case guardWorker
    case stats(
        range: UsageRangePreset,
        accountFilter: String?,
        sourceFilter: TelemetrySourceFilter,
        pricingMode: PricingMode,
        jsonOutput: Bool
    )
    case session(
        conversationId: String?,
        sourceFilter: TelemetrySourceFilter,
        pricingMode: PricingMode,
        jsonOutput: Bool
    )
    case statusBarStatus
    case statusBarSet(Bool)
    case relaunchStatus
    case relaunchSet(Bool)
    case help
    case languageShow
    case languageSet(String)
}

// list 和面板看到的账号。quotaDue：按 quotaLookupTargets，现在有没有账号该查额度，面板打开时用它决定要不要查。
struct AccountListing {
    var rows: [AccountRow]
    var quotaDue: Bool
}

struct AccountCommands {
    var files: AccountFiles
    var profile: ToolProfile
    var keychain: any KeychainStoring
    var processes: any ProcessListing
    var terminal: any LineReading
    var launcher: any AgyLaunching
    var usage: any UsageFetching
    var refresher: any QuotaRefreshStarting
    var guarder: any GuardStarting = NoopGuardStarter()
    var stateWait: TimeInterval = 5
    var provider: AccountProvider = .antigravity
    var codec: any LoginDecoding = AntigravityLoginCodec()
    var stateSync: any ProviderStateSyncing
    var signer: (any ColabSigning)? = nil
    var environment: [String: String] = ProcessInfo.processInfo.environment
    var clock: () -> Date = Date.init
    var relauncher: any SessionRelaunching = NoopSessionRelauncher()
    var text: Localizer
    var stdout: (String) -> Void
    var stderr: (String) -> Void

    private func spoken(_ key: TextKey, _ arguments: String...) -> String {
        spoken(key, argumentList: arguments)
    }

    private func spoken(_ key: TextKey, argumentList: [String]) -> String {
        text.line(providerTextKey(key, provider: provider), argumentList: argumentList)
    }

    func initializeIfNeeded() throws {
        if profile.isInitialized() {
            return
        }
        if !profile.names().isEmpty {
            try profile.markInitialized()
            return
        }
        let blob: String
        let meta: LoginMeta
        do {
            (blob, meta) = try readKeychainLogin()
        } catch let error as AccountFailure where error.key == .keychainMissing {
            try profile.markInitialized()
            stderr(spoken(.initializedNoLogin))
            return
        }
        let name: String
        do {
            name = try defaultAccountName(email: meta.email)
        } catch {
            try profile.markInitialized()
            stderr(text.line(.initializedNameRejected, meta.email))
            return
        }
        try files.writeSaved(name: name, blob: blob, meta: meta)
        try profile.write(name: name, meta: meta)
        try files.setActive(name)
        try profile.setActive(name)
        profile.recordAccountTimeline(email: meta.email)
        try profile.markInitialized()
        stdout(text.line(.initializedSaved, name, meta.email))
    }

    func run(_ command: AccountCommandKind) throws {
        switch command {
        case .current:
            try current()
        case .list:
            try list()
            reportFailedRefresh()
        case .save(let name, let force, let expecting):
            try locked { try save(name, force: force, expecting: expecting) }
        case .choose:
            try choose()
        case .add(let handoff):
            try addFromCommand(handoff: handoff)
        case .change(let name, let request, let expecting):
            try changeAccount(to: name, request: request, expecting: expecting)
        case .next:
            try changeAccount(to: nil, request: .decideHere)
        case .refreshQuota(let request):
            try refreshQuota(request: request)
        case .refreshQuotaDetached(let request):
            refresher.spawnWorker(request: request)
        case .rename(let from, let to):
            try locked { try rename(from: from, to: to) }
        case .move(let name, let position):
            try locked { try move(name, to: position) }
        case .remove(let name, let force, let expecting):
            try locked { try remove(name, force: force, expecting: expecting) }
        case .guardStatus:
            try guardStatus()
        case .guardSet(let enabled):
            try guardSet(enabled)
        case .guardDetach:
            try guardProviderOnly()
            guarder.spawnWorker()
        case .guardWorker:
            try guardProviderOnly()
            guarder.runWorker()
        case .stats(let range, let accountFilter, let sourceFilter, let pricingMode, let jsonOutput):
            try runStats(
                range: range,
                accountFilter: accountFilter,
                sourceFilter: sourceFilter,
                pricingMode: pricingMode,
                jsonOutput: jsonOutput
            )
        case .session(let conversationId, let sourceFilter, let pricingMode, let jsonOutput):
            try runSession(
                conversationId: conversationId,
                sourceFilter: sourceFilter,
                pricingMode: pricingMode,
                jsonOutput: jsonOutput
            )
        case .statusBarStatus:
            try statusBarStatus()
        case .statusBarSet(let enabled):
            try statusBarSet(enabled)
        case .relaunchStatus:
            try relaunchStatus()
        case .relaunchSet(let enabled):
            try relaunchSet(enabled)
        case .help:
            stdout(text.line(.help))
        case .languageShow:
            showLanguage(text)
        case .languageSet(let code):
            try setLanguage(code)
        }
    }

    private func choose() throws {
        guard terminal.isInteractive else {
            throw UsageFailure(.switchNeedsTerminal)
        }
        while true {
            let live = currentLogin()
            let activeName = live.name
            let activeEmail = live.email
            let others = profile.names().filter { $0 != activeName }
            if activeName.isEmpty || activeEmail.isEmpty {
                stdout("  1. " + text.line(.menuNoCurrent))
            } else {
                stdout("  1. \(activeName)  \(activeEmail)" + text.line(.menuCurrentSuffix))
            }
            stdout("  2. " + text.line(.menuAddAccount))
            for (offset, name) in others.enumerated() {
                let email = try profile.read(name).email
                stdout("  \(offset + 3). \(name)  \(email)")
            }
            stdout(text.line(.menuPrompt))
            guard let answer = terminal.readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return
            }
            if answer == "q" || answer == "Q" {
                return
            }
            guard let number = Int(answer) else {
                stderr(text.line(.menuBadChoice))
                continue
            }
            if number == 1 {
                stderr(text.line(.menuCurrentLocked))
                continue
            }
            if number == 2 {
                if provider == .colab {
                    try addColabAccount(handoff: false)
                } else {
                    try addAccount()
                }
                return
            }
            let index = number - 3
            guard others.indices.contains(index) else {
                stderr(text.line(.menuBadChoice))
                continue
            }
            try changeAccount(to: others[index], request: .decideHere)
            try launchToolIfNeeded()
            return
        }
    }

    private func addFromCommand(handoff: Bool) throws {
        if provider == .colab {
            try addColabAccount(handoff: handoff)
            return
        }
        if handoff {
            throw UsageFailure(.commandNoExtra, "switch")
        }
        guard terminal.isInteractive else {
            throw UsageFailure(.switchAddNeedsTerminal)
        }
        try addAccount()
    }

    // 浏览器登录期间不拿锁，也不删钥匙串。拿到 token 之后才写。取消或进程没了，原来的登录还在。
    private func addColabAccount(handoff: Bool) throws {
        if !handoff, !terminal.isInteractive {
            throw UsageFailure(.switchAddNeedsTerminal)
        }
        let blob: String
        let committed: (name: String, email: String, notices: [ProviderNotice])
        do {
            blob = try colabSigner().signIn(handoff: handoff)
            if handoff {
                stdout("\(colabLoginLinePrefix) committing")
            }
            committed = try commitColabLogin(blob)
        } catch let error as AccountFailure {
            if handoff {
                stdout("\(colabLoginLinePrefix) error \(error.key.rawValue)")
            }
            throw error
        }
        if handoff {
            for notice in committed.notices {
                stderr(text.line(providerTextKey(notice.key, provider: provider), argumentList: notice.arguments))
            }
            stdout("\(colabLoginLinePrefix) saved \(committed.name) \(committed.email)")
        } else {
            emitProviderNotices(committed.notices)
            stdout(text.line(.saved, committed.name, committed.email))
        }
        refresher.startDetached()
        try launchToolIfNeeded()
    }

    private func colabSigner() -> any ColabSigning {
        if let signer {
            return signer
        }
        return ColabBrowserSigner(
            stdout: stdout,
            speak: { self.text.line($0) }
        )
    }

    private func commitColabLogin(_ blob: String) throws -> (name: String, email: String, notices: [ProviderNotice]) {
        try locked {
            let meta = try decodeKeychainBlob(blob)
            try keychain.checkWritable(blob)
            let snapshot = try captureLogin()
            var previousNames: [String] = []
            let emailChanged = snapshot.map { $0.meta.email != meta.email } ?? false
            var keptRollback = false
            if let snapshot, snapshot.meta.email != meta.email {
                if profile.dismissedEmail() == snapshot.meta.email,
                   profile.slots(forEmail: snapshot.meta.email).isEmpty
                {
                    keptRollback = true
                } else {
                    // 不同邮箱先留住旧登录。它可能刚用同一个前缀占住名字。
                    try keepSnapshot(snapshot)
                    previousNames = profile.slots(forEmail: snapshot.meta.email)
                    try stateSync.prepareSwitch(from: previousNames, to: "", sameEmail: false)
                }
            }
            // 名字被占时还没写回滚文件，也还没把这次的新登录存下来。不改成 -2。
            let name = try availableDefaultName(meta.email)
            if let snapshot, snapshot.meta.email == meta.email {
                try keepSnapshot(ObservedLogin(blob: blob, meta: meta))
            }
            if keptRollback, let snapshot {
                do {
                    try files.writeRollback(snapshot.blob)
                    try files.writeRollbackNew(blob)
                } catch {
                    files.removeAddRollback()
                    throw error
                }
            }
            do {
                try keychain.writeBlob(blob)
                try storeLogin(name: name, blob: blob, meta: meta)
                files.removeAddRollback()
                let notices = emailChanged
                    ? stateSync.afterSwitch(from: previousNames, to: name, sameEmail: false)
                    : []
                return (name, meta.email, notices)
            } catch {
                if let snapshot {
                    do {
                        try keychain.writeBlob(snapshot.blob)
                        files.removeAddRollback()
                        stderr(text.line(.loginRestored))
                    } catch {
                        // 写回失败时两份都留着：钥匙串空了能从 rollback 恢复；删不掉、仍是这次新登录时也能对上 rollback-new。
                        try? keychain.deleteBlob()
                    }
                } else {
                    try? keychain.deleteBlob()
                }
                throw error
            }
        }
    }

    // 从移开钥匙串那一项到新登录存好（或者原来的登录写回去）一直拿着锁：这段时间钥匙串是空的或者是还没存的新登录，
    // 别的进程不能切换，面板的自动保存也不能抢在前面把新登录存掉。重新启动 agy 之前放开。
    private func addAccount() throws {
        let (name, observed, notices, guardedPIDs, previousEmail): (String, ObservedLogin, [ProviderNotice], [Int], String?) = try locked {
            let snapshot = try captureLogin()
            var previousNames: [String] = []
            if let snapshot {
                try keychain.checkWritable(snapshot.blob)
                // 用户带着 --force 删掉过的登录不存回账号名单，但登录期间要留一份在 rollbackURL：
                // 进程中途被杀掉时，下一条指令从那里把它写回钥匙串。新登录存好或者原登录写回去之后删掉。
                if profile.dismissedEmail() == snapshot.meta.email, profile.slots(forEmail: snapshot.meta.email).isEmpty {
                    try files.writeRollback(snapshot.blob)
                } else {
                    try keepSnapshot(snapshot)
                    previousNames = profile.slots(forEmail: snapshot.meta.email)
                    try stateSync.prepareSwitch(from: previousNames, to: "", sameEmail: false)
                }
            }
            try keychain.deleteBlob()
            do {
                stdout(spoken(.loginOpening))
                let outcome = try launcher.runUntilLoggedIn {
                    try self.observeLogin()
                }
                guard case .loggedIn(let login) = outcome else {
                    throw AccountFailure(snapshot == nil ? .loginNotFinished : .loginCancelled)
                }
                let name = try availableDefaultName(login.meta.email)
                try storeLogin(name: name, blob: login.blob, meta: login.meta)
                profile.recordAccountTimeline(email: login.meta.email)
                files.removeRollback()
                let notices: [ProviderNotice]
                if let snapshot {
                    notices = stateSync.afterSwitch(
                        from: previousNames,
                        to: name,
                        sameEmail: snapshot.meta.email == login.meta.email
                    )
                } else {
                    notices = []
                }
                let guarded = armGuardAfterEmailChange(
                    targetName: name,
                    targetEmail: login.meta.email,
                    previousEmail: snapshot?.meta.email
                )
                return (name, login, notices, guarded, snapshot?.meta.email)
            } catch {
                if let snapshot {
                    try keychain.writeBlob(snapshot.blob)
                    files.removeRollback()
                    if (error as? AccountFailure)?.key != .loginCancelled {
                        stderr(text.line(.loginRestored))
                    }
                }
                throw error
            }
        }
        emitProviderNotices(notices)
        stdout(text.line(.saved, name, observed.meta.email))
        if !guardedPIDs.isEmpty {
            stdout(text.line(.agyGuardedRunning, guardedPIDs.map(String.init).joined(separator: ", ")))
            guarder.startDetached()
        } else {
            reportOtherAgyIfNeeded()
        }
        refresher.startDetached()
        try relaunchAfterAdd(newBlob: observed.blob, newEmail: observed.meta.email, previousEmail: previousEmail)
        try launchToolIfNeeded()
    }

    // 联网查询已保存账号的套餐和额度。联网只用保存的副本；开始前读一次钥匙串里的当前登录，手动查询列出结果时再读一次。
    // 切换之后由另一个进程执行这条指令，所以这里出什么问题都不影响切换。
    // 这一次查哪些账号：
    // - 面板自动启动的那一次（request，refresh quota --if-stale <编号>）：拿到锁之后按 quotaLookupTargets 再算，只查还该查的；
    //   别的账号的记录和没查到的结果（连同没查到的时间）原样留着。一个也不用查时只记下编号，不加轮次。
    // - 拿锁前后轮次变了：等锁期间另一个进程查完了一轮。只有那一轮真的查过的账号（round_accounts，同名同邮箱，
    //   查到没查到都算）照它的结果算，别的账号照查，哪怕已经有记录、或者更早没查到过：那一轮可能只查了面板要查的几个。
    //   等锁期间查完了不止一轮时只认最后一轮。持锁的进程没写完就没了时轮次不变，照常全部查。
    // - 其余：全部查一遍。
    // 一个都没查（另一个进程那一轮全包了）时不写 usage-status.json：不加轮次，也不续上没查到的时间。
    private func refreshQuota(request: String?) throws {
        let started = DispatchTime.now()
        // 当前登录还没保存过的话先存下来，这一次就把它一起查了，不用再另起一个进程。
        _ = currentLogin(refreshing: false)
        let roundBefore = profile.usageStatus().round
        guard let lock = profile.lockUsage(wait: usage.budget) else {
            throw AccountFailure(.usageBusy)
        }
        defer { close(lock) }
        let moment = parseTimestamp(profile.now()) ?? Date()
        let status = profile.usageStatus()
        let records = quotaRecords()
        let emails = Dictionary(records.map { ($0.name, $0.email) }, uniquingKeysWith: { first, _ in first })
        func sameAccount(_ entry: FailedLookup) -> Bool {
            entry.email != nil && entry.email == emails[entry.name]
        }
        let scope: Set<String>
        if let request {
            scope = Set(quotaLookupTargets(records, failed: status.failed, at: moment))
            if scope.isEmpty {
                try profile.writeUsageStatus(failed: status.failed, request: request, newRound: false)
                return
            }
        } else if status.round != roundBefore {
            scope = Set(records.filter { !status.checked.contains(CheckedAccount(name: $0.name, email: $0.email)) }.map(\.name))
        } else {
            scope = Set(records.map(\.name))
        }
        var failed = status.failed.filter { !scope.contains($0.name) && sameAccount($0) }
        var saved: [(name: String, blob: String, email: String)] = []
        for name in profile.names() where scope.contains(name) {
            guard let login = try? files.readSaved(name) else {
                failed.append(FailedLookup(name: name, email: emails[name], at: moment))
                continue
            }
            saved.append((name, login.blob, login.meta.email))
        }
        let spent = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000_000
        let fetched = saved.isEmpty
            ? [:]
            : usage.fetch(
                saved.map { login in
                    let known = profile.readUsage(login.name, email: login.email)?.project ?? ""
                    return (name: login.name, blob: login.blob, project: known)
                },
                within: usage.budget - spent
            )
        failed += saved.filter { login in
            // 查询期间这个名字可能已经被删掉或改存成别的登录。
            guard var snapshot = fetched[login.name], (try? profile.read(login.name).email) == login.email else {
                return true
            }
            // 模型列表这次没取到或无法判定时，沿用上次记下的结果。
            snapshot.modelsLocked = snapshot.modelsLocked ?? profile.readUsage(login.name, email: login.email)?.modelsLocked
            return (try? profile.writeUsage(login.name, snapshot, email: login.email)) == nil
        }.map { FailedLookup(name: $0.name, email: $0.email, at: moment) }
        if !scope.isEmpty {
            // 这一轮查过的账号：这次查的，加上照前一轮的结果算的那些（它们的结果和前一轮一样新）。
            let reusedAccounts = request == nil && status.round != roundBefore
                ? status.checked.filter { emails[$0.name] == $0.email && !scope.contains($0.name) }
                : []
            let checked = scope.sorted().map { CheckedAccount(name: $0, email: emails[$0] ?? "") } + reusedAccounts
            try profile.writeUsageStatus(failed: failed, checked: checked, request: request)
        }
        if request == nil {
            try list()
        }
        let names = Array(Set(failed.map(\.name))).sorted()
        if !names.isEmpty {
            throw AccountFailure(.usageFailed, names.joined(separator: ", "))
        }
    }

    // 后台那次查询没有终端可以报错，所以把结果记下来，在 list 里提示。
    private func reportFailedRefresh() {
        if let notice = failedRefreshNotice() {
            stderr(notice)
        }
    }

    func failedRefreshNotice() -> String? {
        let failed = failedRefresh()
        return failed.isEmpty ? nil : text.line(.usageFailed, failed.joined(separator: ", "))
    }

    // 上一次没查到、而且还是同一个账号的名字。名字后来存成了另一个邮箱时，前一个邮箱的提示不挂在它上面；
    // 旧格式只记了名字，照旧按名字提示。
    private func failedRefresh() -> [String] {
        let failed = profile.usageStatus().failed
        return profile.names().filter { name in
            let email = try? profile.read(name).email
            return failed.contains { $0.name == name && ($0.email == nil || $0.email == email) }
        }
    }

    private func keepSnapshot(_ snapshot: ObservedLogin) throws {
        let recorded = profile.slots(forEmail: snapshot.meta.email)
        var backedUp = false
        for name in recorded {
            let tokenPath = files.locations.tokenURL(name).path
            if !FileManager.default.fileExists(atPath: tokenPath) {
                try files.writeSaved(name: name, blob: snapshot.blob, meta: snapshot.meta)
                try profile.write(name: name, meta: snapshot.meta)
                backedUp = true
                continue
            }
            guard let saved = try? files.readSaved(name), saved.meta.email == snapshot.meta.email else {
                continue
            }
            if saved.blob != snapshot.blob {
                try files.writeSaved(name: name, blob: snapshot.blob, meta: snapshot.meta)
                try profile.write(name: name, meta: snapshot.meta)
            }
            backedUp = true
        }
        if !backedUp {
            try saveUnsaved(snapshot)
        }
    }

    private func rename(from sourceName: String?, to targetName: String) throws {
        let target = try checkNewName(targetName)
        let source: String
        if let sourceName {
            source = try checkName(sourceName)
        } else {
            let active = currentLogin(holdingLock: true).name
            guard !active.isEmpty else {
                throw AccountFailure(.noCurrentAccount)
            }
            source = try checkName(active)
        }
        guard profile.names().contains(source) else {
            throw missingAccount(source)
        }
        let meta = try profile.read(source)
        if source == target {
            stdout(text.line(.renameUnchanged, source, meta.email))
            return
        }
        if profile.names().contains(target) {
            throw AccountFailure(.nameTaken, target, try profile.read(target).email)
        }
        if files.secretExists(target) {
            throw AccountFailure(.nameTaken, target, meta.email)
        }
        let savedAt = profile.savedAt(source)
        let profileWasActive = profile.activeName() == source
        let filesWereActive = files.activeName() == source
        // 改名之后这个账号留在原来的位置。没记过顺序时它原来按字母排，新名字会排到别处，所以这里把顺序记下来。
        let sequence = profile.names().map { $0 == source ? target : $0 }
        try profile.write(name: target, meta: meta, savedAt: savedAt, placing: false)
        do {
            try files.renameSaved(from: source, to: target, meta: meta, savedAt: savedAt)
        } catch {
            try? profile.deleteRecord(target)
            throw error
        }
        try profile.deleteRecord(source)
        profile.moveUsage(from: source, to: target)
        stateSync.renameAuxiliary(from: source, to: target)
        try? profile.setOrder(sequence)
        if profileWasActive {
            try profile.setActive(target)
        }
        if filesWereActive {
            try files.setActive(target)
        }
        syncGuardAfterRename(from: source, to: target)
        stdout(text.line(.renamed, source, target, meta.email))
    }

    // 把一个账号移到列表的第几位。list、不带名字的 switch 和 next 都按这个顺序。只改 ~/.agy-cs/order。
    private func move(_ name: String, to position: String) throws {
        let checked = try checkName(name)
        var names = profile.names()
        guard let from = names.firstIndex(of: checked) else {
            throw missingAccount(checked)
        }
        guard let place = Int(position), (1 ... names.count).contains(place) else {
            throw AccountFailure(.moveBadPosition, String(names.count))
        }
        names.remove(at: from)
        names.insert(checked, at: place - 1)
        try profile.setOrder(names)
        stdout(text.line(.moved, checked, String(place)))
    }

    private func current() throws {
        let live = currentLogin(announcing: false)
        guard !live.email.isEmpty else {
            throw AccountFailure(live.missing ? .currentNoLogin : .noCurrentAccount)
        }
        live.notices.forEach(stderr)
        stdout(live.email)
    }

    struct CurrentLogin {
        var email = ""
        var name = ""
        var missing = false
        var notices: [String] = []
        // 邮箱是这一次从钥匙串里读出来的。读不出来、退回 active 的记录时为假：那只是上次记下的，不一定是现在的登录。
        var verified = false
    }

    // 当前账号是谁，只看钥匙串里那一项的邮箱，不看 ~/.agy-cs/active：别的进程（比如还开着的 agy）会改钥匙串。
    // active 只在同一个邮箱存了几个名字时决定指的是哪个名字，和钥匙串对不上就改正它。
    // 钥匙串里的邮箱还没保存过时直接保存，不提示。钥匙串读不出来时退回 active 的记录并说一声。
    // holdingLock：调用的指令已经拿着改账号的锁。没拿着时，保存和改正 active 只在拿得到锁的时候做，拿不到就留给下一次。
    func currentLogin(
        holdingLock: Bool = false, saving: Bool = true, announcing: Bool = true, refreshing: Bool = true
    ) -> CurrentLogin {
        var result = CurrentLogin()
        let login: ObservedLogin
        do {
            if files.readRollback() != nil {
                if holdingLock {
                    recoverInterruptedAdd()
                } else if let descriptor = profile.lockState(wait: 0) {
                    recoverInterruptedAdd()
                    close(descriptor)
                }
            }
            let read = try readKeychainLogin()
            login = ObservedLogin(blob: read.blob, meta: read.meta)
        } catch let error as AccountFailure where error.key == .keychainMissing {
            result.missing = true
            if announcing {
                result.notices.append(spoken(.currentNoLogin))
            }
            return result
        } catch let error as AccountFailure where error.key == .colabMissingEmail || error.key == .colabEmailFailed {
            result.name = profile.activeName()
            result.email = profileEmail(result.name)
            result.notices.append(spoken(error.key, argumentList: error.arguments))
            return result
        } catch {
            result.name = profile.activeName()
            result.email = profileEmail(result.name)
            result.notices.append(text.line(.currentUnreadable))
            return result
        }
        result.email = login.meta.email
        result.verified = true
        if provider == .antigravity,
           profile.accountTimelineLastEmail() != login.meta.email.lowercased()
        {
            if holdingLock {
                profile.recordAccountTimeline(email: login.meta.email)
            } else if let tlDescriptor = profile.lockState(wait: 0) {
                profile.recordAccountTimeline(email: login.meta.email)
                close(tlDescriptor)
            }
        }
        if profile.dismissedEmail() != "", profile.dismissedEmail() != login.meta.email {
            profile.clearDismissed()
        }
        let active = profile.activeName()
        var slots = profile.slots(forEmail: login.meta.email)
        if slots.contains(active) {
            result.name = active
            return result
        }
        guard saving else {
            result.name = slots.first ?? ""
            return result
        }
        let descriptor = holdingLock ? nil : profile.lockState(wait: 0)
        guard holdingLock || descriptor != nil else {
            result.name = slots.first ?? ""
            return result
        }
        defer {
            if let descriptor {
                close(descriptor)
            }
        }
        slots = profile.slots(forEmail: login.meta.email)
        if slots.isEmpty, profile.dismissedEmail() != login.meta.email {
            if (try? saveUnsaved(login)) != nil {
                if refreshing {
                    refresher.startDetached()
                }
            } else {
                result.notices.append(text.line(.autoSaveFailed, login.meta.email))
            }
            slots = profile.slots(forEmail: login.meta.email)
        }
        result.name = slots.first ?? ""
        if !result.name.isEmpty, profile.activeName() != result.name {
            try? files.setActive(result.name)
            try? profile.setActive(result.name)
        }
        return result
    }

    // 名字用邮箱 @ 前面的字符；被另一个邮箱占着时试 -2、-3…，不动别人的副本。
    private func saveUnsaved(_ login: ObservedLogin) throws {
        let base = try defaultAccountName(email: login.meta.email)
        for number in 1 ... 99 {
            // 名字最长 64 个字符，加后缀时把前面截短，留出后缀的位置。
            let suffix = number == 1 ? "" : "-\(number)"
            let head = String(String.UnicodeScalarView(base.unicodeScalars.prefix(64 - suffix.unicodeScalars.count)))
            guard let name = try? checkNewName(head + suffix),
                  (try? checkHolder(of: name, allowed: [login.meta.email])) != nil
            else {
                continue
            }
            try storeLogin(name: name, blob: login.blob, meta: login.meta)
            return
        }
        throw AccountFailure(.invalidName)
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        guard let descriptor = profile.lockState(wait: stateWait) else {
            throw AccountFailure(.stateBusy)
        }
        defer { close(descriptor) }
        recoverInterruptedAdd()
        return try body()
    }

    // 上一次新增做到一半进程就没了。拿着锁的时候调用。
    // Antigravity：钥匙串空着就把 rollback 写回去；已经有登录就删掉这份回滚。
    // Colab 的 .add-rollback 是旧登录，.add-rollback-new 是当时写进钥匙串的那一份。
    // 钥匙串空着仍写回旧登录。钥匙串等于旧登录、不是 Colab、或已经是保存过的副本时，两份都删掉。
    // 只有钥匙串仍等于记下的那一份、并且它还不是已保存副本时，才把旧登录写回去。
    // 没有这份记录，或者钥匙串已经是别的登录时，不覆盖，两份都删掉。
    private func recoverInterruptedAdd() {
        guard let blob = files.readRollback() else {
            files.removeRollbackNew()
            return
        }
        do {
            let current = try keychain.readBlob()
            if current == blob || provider != .colab || savedLogin(current) {
                files.removeAddRollback()
                return
            }
            guard let replacement = files.readRollbackNew(), current == replacement else {
                files.removeAddRollback()
                return
            }
            guard codec.canRecover(blob), (try? keychain.writeBlob(blob)) != nil else {
                return
            }
            files.removeAddRollback()
        } catch let error as AccountFailure where error.key == .keychainMissing {
            guard codec.canRecover(blob), (try? keychain.writeBlob(blob)) != nil else {
                return
            }
            files.removeAddRollback()
        } catch {
            return
        }
    }

    private func savedLogin(_ blob: String) -> Bool {
        files.savedNames().contains { name in
            (try? files.readSaved(name))?.blob == blob
        }
    }

    // 读 ~/.agy-cs/ 里的记录和钥匙串里的邮箱，不联网。list 和菜单栏面板都从这里取。
    func listing() throws -> [AccountRow] {
        try accountListing().rows
    }

    // 当前账号那一行如果 agy 在本机记下了更新的额度，并且和这个账号的记录对得上，显示 agy 记下的；不写回记录。
    func accountListing() throws -> AccountListing {
        let live = currentLogin()
        live.notices.forEach(stderr)
        let activeEmail = live.email
        let moment = parseTimestamp(profile.now()) ?? Date()
        // agy 的快照没有邮箱，只能靠钥匙串里现在的邮箱认人。钥匙串读不出来时，退回的 active 邮箱不一定是现在的登录，不叠加。
        let liveQuota = live.verified
            ? files.locations.liveQuotaFile.flatMap { try? Data(contentsOf: $0) }.flatMap(parseLiveQuota)
            : nil
        var records: [QuotaRecord] = []
        let rows: [AccountRow] = try profile.names().compactMap { name in
            // 面板每两秒读一次，别的进程可能正在改名或删除：列出名字之后、读它之前，这条记录没了就跳过。
            let meta: LoginMeta
            do {
                meta = try profile.read(name)
            } catch let error as AccountFailure
                where error.key == .accountMissing || error.key == .accountMissingNone || !profile.names().contains(name)
            {
                return nil
            }
            let isCurrent = !activeEmail.isEmpty && meta.email == activeEmail
            let record = profile.readUsageRecord(name, email: meta.email)
            records.append(QuotaRecord(name: name, email: meta.email, fetchedAt: record?.fetchedAt))
            var shown = record?.snapshot
            if isCurrent, let record, let liveQuota,
               let mixed = applyLiveQuota(liveQuota, to: record.snapshot, fetchedAt: record.fetchedAt)
            {
                shown = mixed
            }
            return AccountRow(
                name: name,
                email: meta.email,
                isCurrent: isCurrent,
                usage: shown.map { snapshot in
                    usageText(snapshot, now: moment, timeZone: .current) { text.line(.planUnpaid, $0) }
                }
            )
        }
        let due = !quotaLookupTargets(records, failed: profile.usageStatus().failed, at: moment).isEmpty
        return AccountListing(rows: rows, quotaDue: due)
    }

    // 每个账号现在存的邮箱，以及对得上这个邮箱的那条额度记录是什么时候查的。查询拿到锁之后用它重新算要查谁。
    private func quotaRecords() -> [QuotaRecord] {
        profile.names().map { name in
            let email = (try? profile.read(name).email) ?? ""
            return QuotaRecord(name: name, email: email, fetchedAt: profile.readUsageRecord(name, email: email)?.fetchedAt)
        }
    }

    private func list() throws {
        let accounts = try listing()
        if accounts.isEmpty {
            stdout(spoken(.noSavedAccounts))
            return
        }
        let rows = accounts.map { account in
            ["\(account.isCurrent ? "*" : " ") \(account.name)", account.email] + (account.usage?.cells ?? [])
        }
        alignedRows(rows).forEach(stdout)
    }

    // 名字下面已经存着另一个登录时不替换，那一份保存的登录换掉就找不回来。带 --force 才替换。
    // expecting 是面板上这个名字下面显示的邮箱：带着它时，--force 只替换这个邮箱存的那一份。
    private func save(_ name: String, force: Bool, expecting: String?) throws {
        let checked = try checkNewName(name)
        let (blob, meta) = try readKeychainLogin()
        if !force || expecting != nil {
            let replaceable = force ? [expecting].compactMap { $0 } : []
            do {
                try checkHolder(of: checked, allowed: [meta.email] + replaceable)
            } catch let error as AccountFailure where error.key == .nameTaken {
                throw AccountFailure(.saveWouldReplace, checked, error.arguments.last ?? "")
            }
        }
        let previousEmail = (try? profile.read(checked).email) ?? (try? files.readSaved(checked).meta.email)
        try files.writeSaved(name: checked, blob: blob, meta: meta)
        try profile.write(name: checked, meta: meta)
        if let previousEmail, previousEmail != meta.email {
            stateSync.removeAuxiliary(checked)
        }
        try files.setActive(checked)
        try profile.setActive(checked)
        profile.recordAccountTimeline(email: meta.email)
        profile.clearDismissed()
        let savedGuardedPIDs = syncGuardAfterSave(name: checked, email: meta.email)
        stdout(text.line(.saved, checked, meta.email))
        if !savedGuardedPIDs.isEmpty {
            guarder.startDetached()
        }
    }

    // relaunching 表示这次切换一起处理了还开着的 agy 会话：会话全都重新打开了时，不再提示“退出已打开的 agy”。
    private func switchTo(_ name: String, relaunching: Bool = false) throws {
        let checked = try checkName(name)
        let target = try files.readSaved(checked)
        let (currentBlob, current) = try readKeychainLogin()
        if current.email == target.meta.email {
            let unrestoredWriteback = unrestoredWritebackExists(for: target.meta.email)
            let updated = unrestoredWriteback ? [] : try persistCurrentRefresh(blob: currentBlob, meta: current)
            if unrestoredWriteback {
                _ = files.clearQuotaCache()
            }
            try files.setActive(checked)
            try profile.setActive(checked)
            profile.recordAccountTimeline(email: target.meta.email)
            let retargetedPIDs = syncGuardSameEmail(targetName: checked, targetEmail: target.meta.email)
            stdout(text.line(.alreadyActive, checked, current.email))
            if !updated.isEmpty {
                stdout(text.line(.refreshedTokens, updated.joined(separator: ", ")))
            }
            if !retargetedPIDs.isEmpty {
                guarder.startDetached()
            }
            return
        }
        // 当前登录还没保存过就先存下来再切走。用户带着 --force 删掉的那一个不再存。
        if profile.slots(forEmail: current.email).isEmpty, profile.dismissedEmail() != current.email {
            do {
                try saveUnsaved(ObservedLogin(blob: currentBlob, meta: current))
            } catch {
                throw AccountFailure(.currentNotSaved, current.email)
            }
        }
        let previousNames = profile.slots(forEmail: current.email)
        try stateSync.prepareSwitch(from: previousNames, to: checked, sameEmail: false)
        let updated = try persistCurrentRefresh(blob: currentBlob, meta: current)
        try keychain.writeBlob(target.blob)
        try files.setActive(checked)
        try profile.setActive(checked)
        profile.recordAccountTimeline(email: target.meta.email)
        let notices = stateSync.afterSwitch(from: previousNames, to: checked, sameEmail: false)
        emitProviderNotices(notices)
        stdout(text.line(.switched, checked, target.meta.email))
        if !updated.isEmpty {
            stdout(text.line(.refreshedBeforeSwitch, updated.joined(separator: ", ")))
        }
        if provider == .antigravity {
            let guardedPIDs = armGuardAfterEmailChange(
                targetName: checked,
                targetEmail: target.meta.email,
                previousEmail: current.email
            )
            if !guardedPIDs.isEmpty {
                stdout(text.line(.agyGuardedRunning, guardedPIDs.map(String.init).joined(separator: ", ")))
                stdout(text.line(.reopenAgy))
                guarder.startDetached()
            } else if !relaunching || !processes.runningAgyPIDs().isEmpty {
                reportOtherAgy()
                stdout(text.line(.reopenAgy))
            }
        }
        refresher.startDetached()
    }

    // next 要切到的名字。只读记录和钥匙串，不改任何东西：设置开着时，拿锁之前先用它确定要问的是哪个邮箱。
    private func upcomingName() throws -> String {
        let names = profile.names()
        guard names.count >= 2 else {
            throw AccountFailure(.needTwoAccounts)
        }
        let (_, current) = try readKeychainLogin()
        let matched = profile.slots(forEmail: current.email)
        guard !matched.isEmpty else {
            throw AccountFailure(.currentNotInSaved, current.email)
        }
        let active = profile.activeName()
        var start = matched.contains(active) ? active : matched[0]
        if !names.contains(start) {
            start = matched[0]
        }
        guard let startIndex = names.firstIndex(of: start) else {
            throw AccountFailure(.needTwoAccounts)
        }
        var upcoming = names[(startIndex + 1) % names.count]
        if try profile.read(upcoming).email == current.email {
            var found = false
            for offset in 1 ... names.count {
                let candidate = names[(startIndex + offset) % names.count]
                if try profile.read(candidate).email != current.email {
                    upcoming = candidate
                    found = true
                    break
                }
            }
            if !found {
                throw AccountFailure(.sameEmailOnly)
            }
        }
        return upcoming
    }

    private func remove(_ name: String, force: Bool, expecting: String?) throws {
        let checked = try checkName(name)
        let tokenExists = FileManager.default.fileExists(atPath: files.locations.tokenURL(checked).path)
        let recorded = profile.names().contains(checked)
        guard tokenExists || recorded else {
            throw AccountFailure(.accountMissingNone, checked)
        }
        guard recorded else {
            let existing = profile.names()
            if existing.isEmpty {
                throw AccountFailure(.accountMissingNone, checked)
            }
            throw AccountFailure(.accountMissing, checked, existing.joined(separator: ", "))
        }
        let meta = try profile.read(checked)
        // 面板上的确认可能是对着旧的一行点的。这个名字后来存成了别的登录时不删，带着 --force 也一样。
        if let expecting, meta.email != expecting {
            throw AccountFailure(.accountChanged, checked, meta.email)
        }
        let currentEmail = currentLogin(holdingLock: true, saving: false, announcing: false).email
        let others = profile.slots(forEmail: meta.email).filter { $0 != checked }
        if meta.email == currentEmail, others.isEmpty {
            if !force {
                throw AccountFailure(.onlyCopy, checked, meta.email)
            }
            // 不然下一次 list 又会把它自动存回来。
            profile.setDismissed(meta.email)
        }
        if tokenExists {
            try files.removeSaved(checked)
        }
        try profile.remove(checked)
        stateSync.removeAuxiliary(checked)
        syncGuardAfterRemove(removedName: checked, email: meta.email)
        stdout(text.line(.removed, checked, meta.email))
        stdout(text.line(.keychainUnchanged))
    }

    private func showLanguage(_ spoken: Localizer) {
        let code = spoken.language.rawValue
        let name = spoken.language.nativeName
        if profile.languageIsExplicit() {
            stdout(spoken.line(.languageChosen, code, name))
        } else {
            stdout(spoken.line(.languageFollowing, code, name))
        }
        stdout(spoken.line(.languageAvailableHeader))
        for language in AppLanguage.allCases {
            let label = language.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0)
            stdout("  \(label)\(language.nativeName)")
        }
        stdout(spoken.line(.languageHint))
    }

    private func setLanguage(_ code: String) throws {
        guard let selected = AppLanguage.parse(code) else {
            throw UsageFailure(.languageUnknown, code)
        }
        try profile.setLanguage(selected)
        showLanguage(Localizer(language: selected))
        stdout(Localizer(language: selected).line(.languageSet, selected.rawValue, selected.nativeName))
    }

    private func profileEmail(_ name: String) -> String {
        guard !name.isEmpty else {
            return ""
        }
        return (try? profile.read(name).email) ?? ""
    }

    private func launchToolIfNeeded() throws {
        guard launcher.launchesAfterSwitch else {
            return
        }
        stdout(text.line(.startingAgy))
        try launcher.startInCurrentTerminal()
    }

    private func reportOtherAgyIfNeeded() {
        guard provider == .antigravity else {
            return
        }
        reportOtherAgy()
    }

    private func reportOtherAgy() {
        let pids = processes.runningAgyPIDs()
        if !pids.isEmpty {
            stdout(text.line(.agyStillRunning, pids.map(String.init).joined(separator: ", ")))
        }
    }

    private func emitProviderNotices(_ notices: [ProviderNotice]) {
        for notice in notices {
            let mapped = providerTextKey(notice.key, provider: provider)
            let line = text.line(mapped, argumentList: notice.arguments)
            if mapped == .quotaFailed {
                stderr(line)
            } else {
                stdout(line)
            }
        }
    }

    private func captureLogin() throws -> ObservedLogin? {
        do {
            let (blob, meta) = try readKeychainLogin()
            return ObservedLogin(blob: blob, meta: meta)
        } catch let error as AccountFailure where error.key == .keychainMissing {
            return nil
        }
    }

    private func observeLogin() throws -> ObservedLogin? {
        let blob: String
        do {
            blob = try keychain.readBlob()
        } catch let error as AccountFailure where error.key == .keychainMissing {
            return nil
        }
        do {
            return ObservedLogin(blob: blob, meta: try decodeKeychainBlob(blob))
        } catch let error as AccountFailure where error.key == .colabMissingEmail || error.key == .colabEmailFailed {
            throw error
        } catch {
            return nil
        }
    }

    private func availableDefaultName(_ email: String) throws -> String {
        let name = try defaultAccountName(email: email)
        try checkHolder(of: name, allowed: [email])
        return name
    }

    // 名字下面已经有记录或副本时，它的邮箱要在 allowed 里。副本读不出邮箱也算被别人占着。
    private func checkHolder(of name: String, allowed: [String]) throws {
        if profile.names().contains(name) {
            let existing = try profile.read(name).email
            if !allowed.contains(existing) {
                throw AccountFailure(.nameTaken, name, existing)
            }
        }
        if files.secretExists(name) {
            let saved = try? files.readSaved(name).meta.email
            if saved.map(allowed.contains) != true {
                throw AccountFailure(.nameTaken, name, saved ?? "")
            }
        }
    }

    private func storeLogin(name: String, blob: String, meta: LoginMeta) throws {
        let checked = try checkName(name)
        try files.writeSaved(name: checked, blob: blob, meta: meta)
        try profile.write(name: checked, meta: meta)
        try files.setActive(checked)
        try profile.setActive(checked)
        profile.recordAccountTimeline(email: meta.email)
        profile.clearDismissed()
    }

    private func missingAccount(_ name: String) -> AccountFailure {
        let existing = profile.names()
        if existing.isEmpty {
            return AccountFailure(.accountMissingNone, name)
        }
        return AccountFailure(.accountMissing, name, existing.joined(separator: ", "))
    }

    private func readKeychainLogin() throws -> (blob: String, meta: LoginMeta) {
        let blob = try keychain.readBlob()
        let meta = try decodeKeychainBlob(blob)
        return (blob, meta)
    }

    private func decodeKeychainBlob(_ blob: String) throws -> LoginMeta {
        try codec.decodeKeychain(blob) { [files, codec] candidateBlob in
            guard let refreshToken = codec.refreshToken(in: candidateBlob) else {
                return nil
            }
            return files.emailMatchingRefreshToken(refreshToken)
        }
    }

    private func persistCurrentRefresh(blob: String, meta: LoginMeta) throws -> [String] {
        var updated: [String] = []
        for name in files.slots(forEmail: meta.email) {
            let saved = try files.readSaved(name)
            if saved.blob != blob {
                try files.writeSaved(name: name, blob: blob, meta: meta)
                try profile.write(name: name, meta: meta)
                updated.append(name)
            }
        }
        return updated
    }

    private func guardProviderOnly() throws {
        guard provider == .antigravity else {
            throw UsageFailure(.guardAntigravityOnly)
        }
    }

    private func guardStatus() throws {
        try guardProviderOnly()
        let enabled = profile.blockOldWritebackEnabled()
        stdout(text.line(enabled ? .guardStatusOn : .guardStatusOff))
        if enabled, let state = profile.readGuardState() {
            let alive = state.processes.filter { processes.isProcessAlive($0) }
            if !alive.isEmpty {
                stdout(text.line(.guardWatching, alive.map { String($0.pid) }.joined(separator: ", ")))
            }
        }
        stdout(text.line(.guardHint))
    }

    private func guardSet(_ enabled: Bool) throws {
        try guardProviderOnly()
        let armedPIDs: [Int] = try locked {
            try profile.setBlockOldWriteback(enabled)
            guard enabled else {
                profile.removeGuardState()
                return []
            }
            let running = processes.runningAgyProcesses()
            guard !running.isEmpty, let login = try? captureLogin() else {
                profile.removeGuardState()
                return []
            }
            if profile.slots(forEmail: login.meta.email).isEmpty, profile.dismissedEmail() != login.meta.email {
                try? saveUnsaved(login)
            }
            guard let targetName = files.slots(forEmail: login.meta.email).first else {
                profile.removeGuardState()
                return []
            }
            let guarded = candidateGuardedEmails(excluding: login.meta.email)
            guard !guarded.isEmpty else {
                profile.removeGuardState()
                return []
            }
            let state = GuardState(
                targetName: targetName,
                targetEmail: login.meta.email,
                guardedEmails: guarded,
                processes: running,
                updatedAt: profile.now()
            )
            guard (try? profile.writeGuardState(state)) != nil else {
                return []
            }
            return running.map { Int($0.pid) }
        }
        stdout(text.line(enabled ? .guardEnabled : .guardDisabled))
        if !armedPIDs.isEmpty {
            stdout(text.line(.guardWatching, armedPIDs.map(String.init).joined(separator: ", ")))
            guarder.startDetached()
        }
    }

    private func armGuardAfterEmailChange(
        targetName: String,
        targetEmail: String,
        previousEmail: String?
    ) -> [Int] {
        guard provider == .antigravity, profile.blockOldWritebackEnabled() else {
            if provider == .antigravity {
                profile.removeGuardState()
            }
            return []
        }
        let running = processes.runningAgyProcesses()
        guard !running.isEmpty else {
            profile.removeGuardState()
            return []
        }
        let guarded = candidateGuardedEmails(including: [previousEmail], excluding: targetEmail)
        guard !guarded.isEmpty else {
            profile.removeGuardState()
            return []
        }
        let state = GuardState(
            targetName: targetName,
            targetEmail: targetEmail,
            guardedEmails: guarded,
            processes: running,
            updatedAt: profile.now()
        )
        guard (try? profile.writeGuardState(state)) != nil else {
            return []
        }
        return running.map { Int($0.pid) }
    }

    private func unrestoredWritebackExists(for email: String) -> Bool {
        guard provider == .antigravity,
              profile.blockOldWritebackEnabled(),
              let existing = profile.readGuardState(),
              existing.targetEmail != email,
              existing.processes.contains(where: { processes.isProcessAlive($0) })
        else {
            return false
        }
        return true
    }

    private func syncGuardSameEmail(targetName: String, targetEmail: String) -> [Int] {
        guard provider == .antigravity else {
            return []
        }
        guard profile.blockOldWritebackEnabled() else {
            profile.removeGuardState()
            return []
        }
        if var existing = profile.readGuardState(), existing.targetEmail == targetEmail {
            let alive = existing.processes.filter { processes.isProcessAlive($0) }
            guard !alive.isEmpty, !existing.guardedEmails.isEmpty else {
                profile.removeGuardState()
                return []
            }
            existing.processes = alive
            existing.targetName = targetName
            existing.updatedAt = profile.now()
            try? profile.writeGuardState(existing)
            return []
        }
        let previousTarget = profile.readGuardState()?.targetEmail
        return armGuardAfterEmailChange(
            targetName: targetName,
            targetEmail: targetEmail,
            previousEmail: previousTarget
        )
    }

    private func syncGuardAfterSave(name: String, email: String) -> [Int] {
        guard provider == .antigravity else {
            return []
        }
        guard profile.blockOldWritebackEnabled() else {
            profile.removeGuardState()
            return []
        }
        if var existing = profile.readGuardState() {
            let alive = existing.processes.filter { processes.isProcessAlive($0) }
            guard !alive.isEmpty else {
                profile.removeGuardState()
                return armGuardAfterEmailChange(targetName: name, targetEmail: email, previousEmail: nil)
            }
            if existing.targetEmail == email {
                existing.targetName = name
                existing.processes = alive
                existing.updatedAt = profile.now()
                try? profile.writeGuardState(existing)
                return []
            }
            return armGuardAfterEmailChange(targetName: name, targetEmail: email, previousEmail: existing.targetEmail)
        }
        return armGuardAfterEmailChange(targetName: name, targetEmail: email, previousEmail: nil)
    }

    private func candidateGuardedEmails(including extra: [String?] = [], excluding targetEmail: String) -> [String] {
        var candidates: [String] = files.savedNames().compactMap { name in
            try? files.readSaved(name).meta.email
        }
        candidates.append(contentsOf: profile.names().compactMap { name in
            try? profile.read(name).email
        })
        if let existing = profile.readGuardState(), existing.processes.contains(where: { processes.isProcessAlive($0) }) {
            candidates.append(contentsOf: existing.guardedEmails)
            if !existing.targetEmail.isEmpty {
                candidates.append(existing.targetEmail)
            }
        }
        for email in extra {
            if let email, !email.isEmpty {
                candidates.append(email)
            }
        }
        return mergedGuardedEmails(candidates, excluding: targetEmail)
    }

    private func syncGuardAfterRename(from source: String, to target: String) {
        guard provider == .antigravity, var existing = profile.readGuardState(), existing.targetName == source else {
            return
        }
        existing.targetName = target
        existing.updatedAt = profile.now()
        try? profile.writeGuardState(existing)
    }

    private func syncGuardAfterRemove(removedName: String, email: String) {
        guard provider == .antigravity, var existing = profile.readGuardState(), existing.targetEmail == email else {
            return
        }
        let remaining = files.slots(forEmail: email)
        guard let fallback = remaining.first else {
            profile.removeGuardState()
            return
        }
        if existing.targetName == removedName {
            existing.targetName = fallback
            existing.updatedAt = profile.now()
            try? profile.writeGuardState(existing)
        }
    }

    private func mergedGuardedEmails(_ candidates: [String], excluding targetEmail: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for email in candidates where !email.isEmpty && email != targetEmail {
            if seen.insert(email).inserted {
                result.append(email)
            }
        }
        return result
    }

    private func telemetryAntigravityOnly() throws {
        guard provider == .antigravity else {
            throw UsageFailure(.telemetryAntigravityOnly)
        }
    }

    private func runStats(
        range: UsageRangePreset,
        accountFilter: String?,
        sourceFilter: TelemetrySourceFilter,
        pricingMode: PricingMode,
        jsonOutput: Bool
    ) throws {
        try telemetryAntigravityOnly()
        let snapshot = UsageAnalyticsEngine.loadOverview(
            home: profile.home,
            profile: profile,
            environment: environment,
            range: range,
            accountFilter: accountFilter,
            sourceFilter: sourceFilter,
            pricingMode: pricingMode,
            now: clock()
        )
        if jsonOutput {
            stdout(try encodeTelemetryJSON(snapshot))
        } else {
            formatUsageOverview(snapshot, text: text).forEach(stdout)
        }
    }

    private func runSession(
        conversationId: String?,
        sourceFilter: TelemetrySourceFilter,
        pricingMode: PricingMode,
        jsonOutput: Bool
    ) throws {
        try telemetryAntigravityOnly()
        let locations = ToolLocations(home: profile.home, provider: .antigravity)
        let result = SessionTelemetryEngine.load(
            requestedId: conversationId,
            home: profile.home,
            environment: environment,
            sourceFilter: sourceFilter,
            pricingMode: pricingMode,
            pricingFile: locations.pricingFile,
            now: clock()
        )
        switch result {
        case .loaded(let snapshot):
            if jsonOutput {
                stdout(try encodeTelemetryJSON(snapshot))
            } else {
                formatSessionTelemetry(snapshot, text: text).forEach(stdout)
            }
        case .empty, .unchanged:
            if conversationId != nil {
                throw AccountFailure(.sessionNotFound)
            }
            if jsonOutput {
                stdout("{}")
            } else {
                stdout(text.line(.telemetryNoSessions))
            }
        }
    }

    private func statusBarStatus() throws {
        try telemetryAntigravityOnly()
        let enabled = profile.statusTelemetryEnabled()
        stdout(text.line(enabled ? .statusBarStatusOn : .statusBarStatusOff))
        stdout(text.line(.statusBarHint))
    }

    private func statusBarSet(_ enabled: Bool) throws {
        try telemetryAntigravityOnly()
        try profile.setStatusTelemetry(enabled)
        stdout(text.line(enabled ? .statusBarEnabled : .statusBarDisabled))
    }

    private func encodeTelemetryJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }
}

enum RelaunchRequest: Equatable {
    // 命令行：交互终端里逐个问，非交互时全部不切换。
    case decideHere
    // 面板第一次：有会话可以一起切换时什么都不改，以 relaunchNeedsChoice 退出，面板据此提问。
    case ask
    // 面板确认之后：用户选了切换的会话的令牌。
    case chosen([String])
}

private struct RelaunchPlan {
    // 提问时说的是哪个账号。next 在拿锁之后不再重算，免得问的是 A、切的却是 B。
    var targetName: String
    var targetEmail: String
    // 用户选了切换的会话，以及当时显示的状态。
    var decisions: [TrackedProcess: RelaunchSessionState]
}

private struct RelaunchReport {
    var restarted: [RelaunchResult] = []
    var stuck: [RelaunchCandidate] = []
    var kept: [RelaunchCandidate] = []
    var becameBusy: [RelaunchCandidate] = []
    var skipped: [RelaunchSkip] = []
    var reverted: (from: String, to: String)?
    var revertFailed: (from: String, to: String)?
    var changed = false
}

// CHX-26：切换账号时一起切换还开着的 agy 会话。设置关着、Colab、或者目标和当前是同一个邮箱时，什么都不多做。
extension AccountCommands {
    // 先问（不拿锁，什么都不改）；拿锁之后重新扫描，结束选中的会话，再写钥匙串，防止它们退出时把旧登录写回去；
    // 放开锁之后在原面板里重新打开。写钥匙串失败时，已经结束的会话仍然重新打开，用的是原来的登录。
    // expecting 是面板提问时显示的邮箱：确认之前这个名字被改存成了别的登录，就什么都不做。
    fileprivate func changeAccount(to name: String?, request: RelaunchRequest, expecting: String? = nil) throws {
        var plan = try relaunchPlan(for: name, request: request)
        var report = RelaunchReport()
        var ended: [RelaunchCandidate] = []
        var failure: Error?
        try locked {
            let target = try plan?.targetName ?? name ?? upcomingName()
            // 提问时说的是哪个邮箱（面板带着 --expect，终端里是 plan 记下的），这个名字现在存的不是它就不切换。
            if let asked = expecting ?? plan?.targetEmail {
                let saved = try files.readSaved(checkName(target)).meta.email
                guard saved == asked else {
                    throw AccountFailure(.switchTargetChanged, target, saved)
                }
            }
            // 没有当前登录（比如 /logout 之后），切换本身就会失败，不能先把会话结束掉；
            // 提问之后别的进程已经切到了这个邮箱，这次也不会换钥匙串。两种情况都不动任何会话。
            if let planned = plan {
                let live = (try? captureLogin())?.meta.email
                if live == nil || live == planned.targetEmail {
                    plan = nil
                }
            }
            if let plan {
                let result = relauncher.terminate(settle(plan, into: &report))
                ended = result.exited
                report.stuck = result.stuck
            }
            do {
                try switchTo(target, relaunching: plan != nil)
            } catch {
                guard !ended.isEmpty || !report.stuck.isEmpty else {
                    throw error
                }
                failure = error
            }
        }
        guard plan != nil else {
            return
        }
        report.restarted = relauncher.resume(ended)
        speak(report)
        if let failure {
            stderr(text.line(.relaunchSwitchFailed))
            throw failure
        }
    }

    // 新增账号时钥匙串已经换成了新登录，这里只问还开着的会话要不要一起切换。
    fileprivate func relaunchAfterAdd(newBlob: String, newEmail: String, previousEmail: String?) throws {
        guard provider == .antigravity, profile.relaunchSessionsEnabled(), previousEmail != newEmail else {
            return
        }
        let survey = relauncher.survey(askPermission: true)
        let plan = RelaunchPlan(
            targetName: "",
            targetEmail: newEmail,
            decisions: try decide(survey.candidates, name: "", email: newEmail, request: .decideHere)
        )
        var report = RelaunchReport()
        guard !plan.decisions.isEmpty else {
            report.kept = survey.candidates
            report.skipped = survey.skipped
            speak(report)
            return
        }
        var ended: [RelaunchCandidate] = []
        try locked {
            // 提问期间别的终端或面板又切换了账号：会话不管重启还是改回钥匙串都会和那次切换打架，一律不动。
            guard (try? captureLogin())?.meta.email == newEmail else {
                report.changed = true
                report.kept = survey.candidates
                report.skipped = survey.skipped
                return
            }
            let settled = settle(plan, into: &report)
            guard !settled.isEmpty else {
                return
            }
            let result = relauncher.terminate(settled)
            ended = result.exited
            report.stuck = result.stuck
            if let previousEmail {
                do {
                    report.reverted = try revertWriteback(to: newBlob, email: newEmail, from: previousEmail)
                } catch {
                    report.revertFailed = (previousEmail, newEmail)
                }
            }
        }
        report.restarted = relauncher.resume(ended)
        speak(report)
        // 改不回去时钥匙串里还是旧登录，刚重新打开的会话也在用它。不能装作成功。
        if let failed = report.revertFailed {
            throw AccountFailure(.relaunchRevertFailed, failed.from, failed.to)
        }
    }

    private func relaunchPlan(for name: String?, request: RelaunchRequest) throws -> RelaunchPlan? {
        guard provider == .antigravity, profile.relaunchSessionsEnabled() else {
            return nil
        }
        // next 要先恢复中断的新增账号再算目标，和不开设置时一样在锁里做；算完就放开，提问期间不拿锁。
        let targetName = try name.map { try checkName($0) } ?? locked { try upcomingName() }
        let targetEmail = try files.readSaved(targetName).meta.email
        guard let current = try? captureLogin(), current.meta.email != targetEmail else {
            return nil
        }
        let survey = relauncher.survey(askPermission: true)
        return RelaunchPlan(
            targetName: targetName,
            targetEmail: targetEmail,
            decisions: try decide(survey.candidates, name: targetName, email: targetEmail, request: request)
        )
    }

    // 默认全部不切换：只有用户明确选了切换的会话才会被结束。
    private func decide(
        _ candidates: [RelaunchCandidate],
        name: String,
        email: String,
        request: RelaunchRequest
    ) throws -> [TrackedProcess: RelaunchSessionState] {
        guard !candidates.isEmpty else {
            return [:]
        }
        switch request {
        case .ask:
            throw AccountFailure(
                .relaunchNeedsChoice,
                argumentList: RelaunchPromptDetails.encode(name: name, email: email, candidates: candidates)
            )
        case .chosen(let tokens):
            var chosen: [TrackedProcess: RelaunchSessionState] = [:]
            for token in tokens.compactMap(RelaunchToken.init) {
                chosen[token.process] = token.state
            }
            return chosen
        case .decideHere:
            guard terminal.isInteractive else {
                return [:]
            }
            stdout(text.line(.relaunchAskHeader, email))
            for (offset, candidate) in candidates.enumerated() {
                stdout(text.line(
                    .relaunchAskItem,
                    String(offset + 1),
                    candidate.label,
                    relaunchStateText(candidate.state),
                    candidate.directory
                ))
            }
            var chosen: [TrackedProcess: RelaunchSessionState] = [:]
            for (offset, candidate) in candidates.enumerated() {
                stdout(text.line(.relaunchAskQuestion, String(offset + 1), candidate.label))
                guard let answer = terminal.readLine() else {
                    break
                }
                if ["y", "yes"].contains(answer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                    chosen[candidate.process] = candidate.state
                }
            }
            return chosen
        }
    }

    // 拿着锁重新扫描一次，以这次为准。显示时不是运行中、现在却在运行的不重启；选择之后才出现的会话一律不切换。
    private func settle(_ plan: RelaunchPlan, into report: inout RelaunchReport) -> [RelaunchCandidate] {
        let survey = relauncher.survey(askPermission: false)
        report.skipped = survey.skipped
        var restart: [RelaunchCandidate] = []
        for candidate in survey.candidates {
            guard let shown = plan.decisions[candidate.process] else {
                report.kept.append(candidate)
                continue
            }
            if candidate.state == .running, shown != .running {
                report.becameBusy.append(candidate)
                continue
            }
            restart.append(candidate)
        }
        return restart
    }

    // 旧会话退出时可能把它的登录写回钥匙串（CHX-13）。只认原来那个邮箱：提问期间别的终端切到了第三个账号，
    // 那是正常的切换，不能改回去。写之前再核对一次钥匙串仍是刚才读到的那一份。
    // 读不出来、不是旧邮箱、或者写之前钥匙串又变了，都不改，返回 nil；真正去改却失败了才抛出来。
    private func revertWriteback(to blob: String, email: String, from previous: String) throws -> (from: String, to: String)? {
        guard previous != email,
              let current = try? keychain.readBlob(), current != blob,
              let meta = try? decodeKeychainBlob(current), meta.email == previous,
              try keychain.restoreBlob(blob, ifCurrentEquals: current)
        else {
            return nil
        }
        _ = files.clearQuotaCache()
        profile.recordAccountTimeline(email: email)
        return (meta.email, email)
    }

    private func relaunchStateText(_ state: RelaunchSessionState) -> String {
        switch state {
        case .running:
            return text.line(.relaunchStateRunning) + " · " + text.line(.relaunchRunningWarning)
        case .idle:
            return text.line(.relaunchStateIdle)
        case .blank:
            return text.line(.relaunchStateBlank)
        }
    }

    private func speak(_ report: RelaunchReport) {
        if report.changed {
            stdout(text.line(.relaunchAccountChanged))
        }
        if let reverted = report.reverted {
            stdout(text.line(.relaunchWritebackReverted, reverted.from, reverted.to))
        }
        for result in report.restarted {
            let candidate = result.candidate
            switch result.outcome {
            case .resumed:
                if let conversation = candidate.conversationID {
                    stdout(text.line(.relaunchResumed, candidate.label, String(conversation.prefix(8))))
                } else {
                    stdout(text.line(.relaunchReopened, candidate.label))
                }
            case .shellNotReady:
                stderr(text.line(.relaunchShellNotReady, candidate.label, candidate.command))
            case .typingFailed(let detail):
                stderr(text.line(.relaunchTypingFailed, candidate.label, detail, candidate.command))
            }
        }
        for candidate in report.stuck {
            stderr(text.line(.relaunchStuck, candidate.label, candidate.command))
        }
        for candidate in report.becameBusy {
            stdout(text.line(.relaunchBecameBusy, candidate.label))
        }
        for candidate in report.kept {
            stdout(text.line(.relaunchKept, candidate.label))
        }
        for skip in report.skipped {
            stdout(text.line(.relaunchSkipped, skip.label, text.line(skip.reason.key)))
        }
    }

    fileprivate func relaunchStatus() throws {
        try relaunchProviderOnly()
        stdout(text.line(profile.relaunchSessionsEnabled() ? .relaunchStatusOn : .relaunchStatusOff))
        stdout(text.line(.relaunchHint))
    }

    // 开启时如果 Ghostty 正在运行，顺带请求一次控制它的权限，免得第一次切换时才弹授权窗口。
    fileprivate func relaunchSet(_ enabled: Bool) throws {
        try relaunchProviderOnly()
        try profile.setRelaunchSessions(enabled)
        stdout(text.line(enabled ? .relaunchEnabled : .relaunchDisabled))
        guard enabled, let permission = relauncher.requestPermission() else {
            return
        }
        stdout(text.line(permission == .granted ? .relaunchPermissionGranted : .relaunchPermissionDenied))
    }

    private func relaunchProviderOnly() throws {
        guard provider == .antigravity else {
            throw UsageFailure(.relaunchAntigravityOnly)
        }
    }
}
