import Foundation

private let minPollIntervalMs = 30000
private let maxPollBackoffMs = 300_000

/// A grownup ask waiting on an answer, emailed or shown as a code; `fail` once it failed, expired, or passed with asked
/// permissions still off.
package struct PendingAsk: Equatable, Sendable {
    package enum Status: Sendable { case pending, fail }
    package var status: Status
    package var challengeId: String
    package var permissions: [PermissionName]
    package var challengeKind: KIDChallengeKind?
    package var parentCode: ParentCode?
    /// False while the ask is shown only as a code, so an email can still be sent for it.
    package var emailed: Bool = true
    /// Why the last email for this ask failed, while it still waits; nil once one is sent or none failed.
    package var sendError: KIDError?

    package static func == (lhs: PendingAsk, rhs: PendingAsk) -> Bool {
        lhs.status == rhs.status && lhs.challengeId == rhs.challengeId && lhs.permissions == rhs.permissions
            && lhs.challengeKind == rhs.challengeKind && lhs.parentCode == rhs.parentCode && lhs.emailed == rhs.emailed
            && sameError(lhs.sendError, rhs.sendError)
    }
}

/// Whether two optional errors say the same thing; KIDError has no equality of its own.
package func sameError(_ lhs: KIDError?, _ rhs: KIDError?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): return true
    case let (l?, r?): return l.status == r.status && l.code == r.code && l.message == r.message
    default: return false
    }
}

/// The kind of a settings challenge, from its server type; nil while the type is unknown.
package func settingsChallengeKindOf(_ type: String?) -> KIDChallengeKind? {
    guard let type else { return nil }
    if type == "CHALLENGE_SESSION_UPGRADE_BY_AGE_ASSURANCE" { return .ageAssurance }
    if type == "CHALLENGE_SESSION_UPGRADE" || type.contains("PARENTAL_CONSENT") { return .parentalConsent }
    return nil
}

/// A re-read of the session: the session read, or `gone` once k-ID no longer has it. A failed read is nil.
package enum SessionReread: Sendable {
    case read(Session)
    case gone
}

/// Watches each session's pending grownup ask until it is answered, so a grant reaches the session store whether or
/// not a settings screen is mounted.
@MainActor
package final class AskWatcher {
    private struct Polling {
        var backoff: Int
        var timer: AnyObject?
        var inFlight = false
        var granted = false
    }

    private let client: any KIDClient
    private let sessions: SessionStore?
    private let now: () -> Date
    private let setTimer: SetTimer
    private let clearTimer: ClearTimer
    private let log: KIDLog
    private let interval: Int
    package let tasks: TaskTracker

    private var started = false
    private var asks: [String: PendingAsk] = [:]
    private var polling: [String: Polling] = [:]
    private var rereads: [String: (id: UUID, reread: () async -> SessionReread?)] = [:]
    private var listeners: [UUID: () -> Void] = [:]
    private var streams: [String: (challengeId: String, watch: ChallengeWatch)] = [:]
    private var fallbackDelays: [String: Int] = [:]
    private var generations: [String: Int] = [:]
    private let refreshes = ParentCodeRefreshes()

    package init(
        client: any KIDClient,
        sessions: SessionStore? = nil,
        pollIntervalMs: Int? = nil,
        now: @escaping () -> Date = Date.init,
        setTimer: SetTimer? = nil,
        clearTimer: ClearTimer? = nil,
        log: KIDLog? = nil,
        tasks: TaskTracker = TaskTracker()
    ) {
        self.client = client
        self.sessions = sessions
        self.now = now
        self.setTimer = setTimer ?? defaultSetTimer
        self.clearTimer = clearTimer ?? defaultClearTimer
        self.log = log ?? defaultLog
        self.tasks = tasks
        interval = max(minPollIntervalMs, pollIntervalMs ?? minPollIntervalMs)
    }

    package func get(_ sessionId: String) -> PendingAsk? { asks[sessionId] }

    package func subscribe(_ listener: @escaping () -> Void) -> UUID {
        let id = UUID()
        listeners[id] = listener
        return id
    }

    package func unsubscribe(_ id: UUID) {
        listeners[id] = nil
    }

    private func emit() {
        for listener in listeners.values { listener() }
    }

    /// Watches `challengeId`, replacing the session's earlier ask; without a stream it polls after `delay` ms (one
    /// poll interval by default).
    package func watch(
        _ sessionId: String, challengeId: String, permissions: [PermissionName], delay: Int? = nil,
        challengeKind: KIDChallengeKind? = nil, parentCode: ParentCode? = nil, emailed: Bool = true
    ) {
        asks[sessionId] = PendingAsk(
            status: .pending, challengeId: challengeId, permissions: permissions, challengeKind: challengeKind,
            parentCode: parentCode, emailed: emailed)
        polling[sessionId, default: Polling(backoff: interval)].backoff = interval
        polling[sessionId]?.granted = false
        stopTimer(sessionId)
        emit()
        watchAsk(sessionId, delay ?? interval)
    }

    /// Records that the session's ask was emailed, if it is still `challengeId` and pending; returns whether it was.
    @discardableResult
    package func markEmailed(_ sessionId: String, challengeId: String) -> Bool {
        guard let ask = asks[sessionId], ask.challengeId == challengeId, ask.status == .pending else { return false }
        asks[sessionId]?.emailed = true
        asks[sessionId]?.sendError = nil
        emit()
        return true
    }

    /// Starts a new ask on the session and returns its generation: from then on, only the newest one owns the
    /// session's ask, and an older call may return its result but changes nothing.
    package func begin(_ sessionId: String) -> Int {
        let generation = generations[sessionId, default: 0] + 1
        generations[sessionId] = generation
        emit()
        return generation
    }

    /// Whether `generation` is still the session's newest ask.
    package func owns(_ sessionId: String, _ generation: Int) -> Bool {
        generations[sessionId] == generation
    }

    /// Gets a new parent code for the session's ask, if it is still `challengeId`. One request runs per challenge: a
    /// second call while it runs gets the same result, so an older response can never replace a newer code.
    package func refreshParentCode(_ sessionId: String, challengeId: String) async -> KIDResult {
        await refreshes.run(challengeId) { await requestParentCode(sessionId, challengeId) }
    }

    private func requestParentCode(_ sessionId: String, _ challengeId: String) async -> KIDResult {
        let res = await client.challengeGenerateOtp(challengeId)
        guard let otp = res.otp else {
            let error = res.error ?? toKIDError(nil)
            log(.error, "could not get a new parent code \(error)")
            return KIDResult(ok: false, error: error)
        }
        if let parentCode = ParentCode(otp), asks[sessionId]?.challengeId == challengeId {
            asks[sessionId]?.parentCode = parentCode
            emit()
        }
        return KIDResult(ok: true)
    }

    /// Records why an email for the session's ask failed, or nil once one is sent, if it is still `challengeId`.
    package func setSendError(_ sessionId: String, challengeId: String, _ error: KIDError?) {
        guard asks[sessionId]?.challengeId == challengeId else { return }
        asks[sessionId]?.sendError = error
        emit()
    }

    package func clear(_ sessionId: String) {
        stopTimer(sessionId)
        streams[sessionId]?.watch.stop()
        if asks.removeValue(forKey: sessionId) != nil { emit() }
    }

    /// While attached, a granted ask is re-read through `reread`, so a mounted settings screen keeps its own read.
    /// A failed re-read is retried; a gone session clears the ask.
    package func attach(_ sessionId: String, reread: @escaping () async -> SessionReread?) -> UUID {
        let id = UUID()
        rereads[sessionId] = (id, reread)
        return id
    }

    package func detach(_ sessionId: String, _ id: UUID) {
        if rereads[sessionId]?.id == id { rereads[sessionId] = nil }
    }

    package func start() {
        if started { return }
        started = true
        for sessionId in asks.keys
        where polling[sessionId]?.inFlight != true && streams[sessionId]?.watch.active != true {
            watchAsk(sessionId, 0)
        }
    }

    package func stop() {
        for sessionId in polling.keys { stopTimer(sessionId) }
        for stream in streams.values { stream.watch.stop() }
        started = false
    }

    private func watchAsk(_ sessionId: String, _ delay: Int) {
        guard started, let ask = asks[sessionId], ask.status == .pending else { return }
        fallbackDelays[sessionId] = delay
        if !stream(sessionId, ask.challengeId).start(ask.challengeId) { schedule(sessionId, delay) }
    }

    private func stream(_ sessionId: String, _ challengeId: String) -> ChallengeWatch {
        if let stream = streams[sessionId] {
            streams[sessionId]?.challengeId = challengeId
            return stream.watch
        }
        let watch = ChallengeWatch(
            client: client,
            onStatus: { [weak self] status in
                guard let self, let challengeId = streams[sessionId]?.challengeId else { return false }
                return await handleStatus(sessionId, challengeId, status)
            },
            onFallback: { [weak self] in
                guard let self else { return }
                schedule(sessionId, fallbackDelays[sessionId] ?? interval)
            },
            now: now,
            log: log,
            tasks: tasks
        )
        streams[sessionId] = (challengeId, watch)
        return watch
    }

    // A poll or stream result for an ask the session has since replaced is dropped, so it never lands on the new one.
    private func isCurrent(_ sessionId: String, _ challengeId: String) -> Bool {
        asks[sessionId]?.challengeId == challengeId
    }

    private func stopTimer(_ sessionId: String) {
        if let timer = polling[sessionId]?.timer {
            clearTimer(timer)
            polling[sessionId]?.timer = nil
        }
    }

    private func schedule(_ sessionId: String, _ delay: Int) {
        guard started else { return }
        stopTimer(sessionId)
        polling[sessionId, default: Polling(backoff: interval)].timer = setTimer(
            { [weak self] in self?.firePoll(sessionId) }, delay)
    }

    private func firePoll(_ sessionId: String) {
        polling[sessionId]?.timer = nil
        polling[sessionId]?.inFlight = true
        tasks.spawn { [weak self] in
            await self?.poll(sessionId)
            self?.polling[sessionId]?.inFlight = false
        }
    }

    private func reread(_ sessionId: String) async -> SessionReread? {
        if let attached = rereads[sessionId] { return await attached.reread() }
        do {
            // In the store's order: a response older than one already committed is dropped, then read once more,
            // since the dropped one may hold the grant the newer read missed. A read dropped both times answers with
            // the committed session, which a request sent after it brought in; never with the dropped read.
            for _ in 0..<2 {
                let ticket = sessions?.order.take(sessionId) ?? 0
                guard let session = try await client.sessionGet(sessionId, etag: nil).session else { return .gone }
                guard let sessions else { return .read(session) }
                if sessions.order.admit(sessionId, ticket) {
                    sessions.publish(session)
                    return .read(session)
                }
            }
            return sessions?.current(sessionId).map(SessionReread.read)
        } catch {
            log(.error, "could not load the session \(error)")
            return nil
        }
    }

    // The grant only counts once the granted session reached the store, so a failed read is retried, not dropped.
    // A PASS can still leave asked permissions off (the grownup switched them off); those settle as fail.
    private func finishGranted(_ sessionId: String, _ challengeId: String) async {
        polling[sessionId]?.granted = true
        let reread = await reread(sessionId)
        guard isCurrent(sessionId, challengeId) else { return }
        guard let reread else {
            let backoff = min((polling[sessionId]?.backoff ?? interval) * 2, maxPollBackoffMs)
            polling[sessionId]?.backoff = backoff
            schedule(sessionId, backoff)
            return
        }
        polling[sessionId]?.granted = false
        guard case .read(let session) = reread else {
            asks[sessionId] = nil
            emit()
            return
        }
        let enabled = Set(session.permissions.filter(\.enabled).map(\.permissionName))
        let stillOff = (asks[sessionId]?.permissions ?? []).filter { !enabled.contains($0) }
        if !stillOff.isEmpty {
            asks[sessionId]?.status = .fail
            asks[sessionId]?.permissions = stillOff
            emit()
            return
        }
        asks[sessionId] = nil
        emit()
    }

    private func poll(_ sessionId: String) async {
        guard let ask = asks[sessionId], ask.status == .pending else { return }
        if polling[sessionId]?.granted == true { return await finishGranted(sessionId, ask.challengeId) }
        do {
            let status = try await client.challengeGetStatus(ask.challengeId)
            if await handleStatus(sessionId, ask.challengeId, status) { schedule(sessionId, interval) }
        } catch {
            log(.error, "could not check for the grownup's answer; will retry \(error)")
            guard isCurrent(sessionId, ask.challengeId) else { return }
            let backoff = min((polling[sessionId]?.backoff ?? interval) * 2, maxPollBackoffMs)
            polling[sessionId]?.backoff = backoff
            schedule(sessionId, backoff)
        }
    }

    private func handleStatus(_ sessionId: String, _ challengeId: String, _ status: ChallengeStatus) async -> Bool {
        guard let ask = asks[sessionId], ask.challengeId == challengeId, ask.status == .pending else { return false }
        polling[sessionId, default: Polling(backoff: interval)].backoff = interval
        if ask.permissions.isEmpty, let asked = status.permissionNames, !asked.isEmpty {
            asks[sessionId]?.permissions = asked
            emit()
        }
        if let kind = settingsChallengeKindOf(status._type), kind != ask.challengeKind {
            asks[sessionId]?.challengeKind = kind
            emit()
        }
        if status.status == "PASS" {
            await finishGranted(sessionId, challengeId)
            return false
        }
        if status.status == "FAIL" || status.expiresAt.map({ now() > $0 }) == true {
            asks[sessionId]?.status = .fail
            emit()
            return false
        }
        return true
    }
}
