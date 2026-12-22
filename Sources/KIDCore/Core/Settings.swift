import Foundation

/// `error`: the player's own request failed and nothing was sent. `fail`: a sent challenge failed, expired, or passed
/// with asked permissions still off.
public enum SettingsChallengeStatus: String, Sendable {
    case idle, sending, pending, error, fail
}

public struct SettingsChallengeState: Equatable, Sendable {
    public var status: SettingsChallengeStatus
    public var permissions: [PermissionName]
    public var challengeId: String?
    /// What the challenge asks for: a grownup's approval, or the player's own age check. Nil until known.
    public var challengeKind: KIDChallengeKind?
    /// While pending, what a grownup with the player needs to approve on their own phone; nil when there is none.
    public var parentCode: ParentCode? = nil
}

package struct SettingsState: Sendable {
    package var session: Session?
    package var isLoaded: Bool
    package var error: KIDError?
    package var challenge: SettingsChallengeState
    /// Whether the pending ask has been emailed, so a view stops offering to email it.
    package var askEmailed = false
    /// Why the ask on screen failed to send, while it is still on screen; a view shows it instead of keeping its own
    /// copy of a call's result. Nil once a newer ask starts, the email goes or the ask ends.
    package var askError: KIDError?
}

package struct SettingsInputs: Equatable, Sendable {
    package var sessionId: String
    package var challengeId: String?

    package init(sessionId: String, challengeId: String? = nil) {
        self.sessionId = sessionId
        self.challengeId = challengeId
    }
}

public struct KIDResult: Equatable, Sendable {
    public var ok: Bool
    public var error: KIDError?

    public static func == (lhs: KIDResult, rhs: KIDResult) -> Bool {
        guard lhs.ok == rhs.ok else { return false }
        switch (lhs.error, rhs.error) {
        case (nil, nil): return true
        case let (l?, r?):
            return l.status == r.status && l.code == r.code && l.message == r.message && l.rawCode == r.rawCode
                && l.retryAfter == r.retryAfter
        default: return false
        }
    }
}

@MainActor
public final class SettingsController: ObservableObject {
    @Published package private(set) var state: SettingsState {
        didSet { clearSettledOnceEnabled() }
    }

    private let client: any KIDClient
    private let initial: SettingsInputs
    private let onChallenge: (@MainActor (String) -> Void)?
    private let sessions: SessionStore?
    private let asks: AskWatcher
    private let ownsAsks: Bool
    private let log: KIDLog
    package let tasks: TaskTracker

    private var started = false
    private var resumed = false
    // Moves only with a committed session, so a read always asks about the newest one.
    private var etag: String?
    private let order: SessionOrder
    private var rereading = false
    private var rereadAgain = false
    private var sessionsSubscription: UUID?
    private var asksSubscription: UUID?
    private var attachment: UUID?
    // The ask while it is being sent, or once sending failed; after that the watcher holds it. It shows only while
    // the upgrade() that set it still owns the session's ask (`localGeneration`; nil for the resumed ask before start).
    private var local: SettingsChallengeState?
    private var localGeneration: Int?
    private var localError: KIDError?

    /// - Parameter asks: The app-wide watcher that keeps polling an ask after this controller is destroyed; without
    ///   one, the controller polls its own asks only while started.
    package init(
        client: any KIDClient,
        initial: SettingsInputs,
        onChallenge: (@MainActor (String) -> Void)? = nil,
        sessions: SessionStore? = nil,
        asks: AskWatcher? = nil,
        pollIntervalMs: Int? = nil,
        now: @escaping () -> Date = Date.init,
        setTimer: SetTimer? = nil,
        clearTimer: ClearTimer? = nil,
        log: KIDLog? = nil
    ) {
        let tasks = TaskTracker()
        self.tasks = tasks
        self.client = client
        self.initial = initial
        self.onChallenge = onChallenge
        self.sessions = sessions
        order = sessions?.order ?? SessionOrder()
        self.log = log ?? defaultLog
        ownsAsks = asks == nil
        self.asks =
            asks
            ?? AskWatcher(
                client: client, sessions: sessions, pollIntervalMs: pollIntervalMs, now: now, setTimer: setTimer,
                clearTimer: clearTimer, log: log, tasks: tasks)
        local = initial.challengeId.map { SettingsChallengeState(status: .pending, permissions: [], challengeId: $0) }
        state = SettingsState(
            session: nil, isLoaded: false, error: nil,
            challenge: SettingsChallengeState(status: .idle, permissions: [], challengeId: nil))
        state.challenge = challengeState()
    }

    private func shownLocal() -> SettingsChallengeState? {
        guard let local else { return nil }
        if let localGeneration, !asks.owns(initial.sessionId, localGeneration) { return nil }
        return local
    }

    private func challengeState() -> SettingsChallengeState {
        if let local = shownLocal() { return local }
        if let ask = asks.get(initial.sessionId) {
            return SettingsChallengeState(
                status: ask.status == .pending ? .pending : .fail, permissions: ask.permissions,
                challengeId: ask.challengeId, challengeKind: ask.challengeKind,
                parentCode: ask.status == .pending ? ask.parentCode : nil)
        }
        return SettingsChallengeState(status: .idle, permissions: [], challengeId: nil)
    }

    private func syncChallenge() {
        let next = challengeState()
        if next != state.challenge { state.challenge = next }
        let shown = shownLocal()
        let ask = shown == nil ? asks.get(initial.sessionId) : nil
        let emailed = ask?.status == .pending && ask?.emailed == true
        if emailed != state.askEmailed { state.askEmailed = emailed }
        let askError = shown.map { $0.status == .error ? localError : nil } ?? (ask?.status == .pending ? ask?.sendError : nil)
        if !sameError(askError, state.askError) { state.askError = askError }
    }

    private func setLocal(_ generation: Int, _ next: SettingsChallengeState?, error: KIDError? = nil) {
        local = next
        localGeneration = generation
        localError = error
        syncChallenge()
    }

    // A session response commits only if no request sent after it has committed (one order per client, in the
    // session store). A dropped one may still hold a write the newer read missed, so the session is read once more.
    // Returns whether it committed.
    @discardableResult
    private func commitSession(_ ticket: Int, _ session: Session, etag nextEtag: String?) -> Bool {
        guard order.admit(initial.sessionId, ticket) else {
            tasks.spawn { [weak self] in await self?.readAgain() }
            return false
        }
        etag = nextEtag
        commitSession(session)
        return true
    }

    private func readAgain() async {
        if rereading {
            rereadAgain = true
            return
        }
        rereading = true
        repeat {
            rereadAgain = false
            await loadSession()
        } while rereadAgain
        rereading = false
    }

    private func commitSession(_ session: Session?) {
        let prev = state.session
        var next = state
        next.session = session
        next.isLoaded = true
        next.error = nil
        state = next
        if let session, session != prev { sessions?.publish(session) }
    }

    // Once all its permissions are on, a failure no longer applies. Reads the watcher's live ask: the cached challenge
    // can be stale and point at another screen's pending ask.
    private func clearSettledOnceEnabled() {
        guard let session = state.session else { return }
        let enabled = Set(session.permissions.filter(\.enabled).map(\.permissionName))
        let allOn = { (names: [PermissionName]) in !names.isEmpty && names.allSatisfy(enabled.contains) }
        if let local, local.status == .error, allOn(local.permissions) {
            self.local = nil
            localGeneration = nil
            localError = nil
            syncChallenge()
        }
        if let ask = asks.get(initial.sessionId), ask.status == .fail, allOn(ask.permissions) {
            asks.clear(initial.sessionId)
        }
    }

    private func adoptSession(_ session: Session) {
        guard session != state.session, session.sessionId == initial.sessionId else { return }
        etag = nil
        commitSession(session)
    }

    // A restarted controller missed what was published while it was stopped.
    private func catchUpSession() {
        guard state.session != nil, let cached = sessions?.current(initial.sessionId) else { return }
        adoptSession(cached)
    }

    @discardableResult
    /// Answers with the session as committed: a dropped response answers with the committed copy, never itself.
    private func loadSession() async -> SessionReread? {
        let ticket = order.take(initial.sessionId)
        do {
            let read = try await client.sessionGet(initial.sessionId, etag: etag)
            if read.notModified { return state.session.map(SessionReread.read) }
            guard let session = read.session else {
                state.error = read.notFound ?? toKIDError(nil)
                return .gone
            }
            let committed = commitSession(ticket, session, etag: read.etag) ? session : state.session
            return committed.map(SessionReread.read)
        } catch {
            log(.error, "could not load the session \(error)")
            state.error = toKIDError(error)
            return nil
        }
    }

    package func startingSoon() -> Self {
        DispatchQueue.main.async { [weak self] in self?.start() }
        return self
    }

    package func start() {
        if started { return }
        started = true
        if sessionsSubscription == nil {
            sessionsSubscription = sessions?.subscribe { [weak self] in self?.adoptSession($0) }
        }
        catchUpSession()
        if asksSubscription == nil { asksSubscription = asks.subscribe { [weak self] in self?.syncChallenge() } }
        if attachment == nil {
            attachment = asks.attach(initial.sessionId) { [weak self] in await self?.loadSession() }
        }
        if ownsAsks { asks.start() }
        tasks.spawn { [weak self] in await self?.loadSession() }
        if !resumed {
            resumed = true
            if let challengeId = initial.challengeId, asks.get(initial.sessionId) == nil {
                asks.watch(initial.sessionId, challengeId: challengeId, permissions: [], delay: 0)
            }
            local = nil
            localGeneration = nil
        }
        syncChallenge()
    }

    @discardableResult
    package func change(_ name: PermissionName, enabled: Bool) async -> KIDResult {
        let ticket = order.take(initial.sessionId)
        switch await client.sessionChange(initial.sessionId, name: name, enabled: enabled) {
        case .failed(let error):
            return KIDResult(ok: false, error: error)
        case .ok(let session):
            commitSession(ticket, session, etag: nil)
            return KIDResult(ok: true)
        }
    }

    @discardableResult
    package func upgrade(_ names: [PermissionName], approverEmail: String? = nil) async -> KIDResult {
        let approverEmail = approverEmail?.isEmpty == false ? approverEmail : nil
        let sessionId = initial.sessionId
        // This call owns the session's ask until a newer upgrade() starts. After every await, a call that no longer
        // owns it still returns its result, but changes nothing.
        let generation = asks.begin(sessionId)
        let owns = { [asks] in asks.owns(sessionId, generation) }
        // An email for the ask already shown as a code goes to that same challenge, so the code stays valid: to the
        // given grownup, or with none given, to the linked one.
        if approverEmail != nil || state.session?.hasApproverEmail != false,
            let shown = asks.get(sessionId), shown.status == .pending, !shown.emailed,
            Set(shown.permissions) == Set(names), shown.permissions.count == names.count
        {
            asks.setSendError(sessionId, challengeId: shown.challengeId, nil)
            let sent = await client.challengeSendEmail(shown.challengeId, email: approverEmail)
            if !sent.ok {
                let error = sent.error ?? toKIDError(nil)
                log(.error, "could not send the challenge email \(error)")
                // An email typed for this ask is sent from the form that shows its own failure; the ask itself keeps
                // the failure of an email to the linked grownup, which has no form.
                if owns(), approverEmail == nil { asks.setSendError(sessionId, challengeId: shown.challengeId, error) }
                return KIDResult(ok: false, error: error)
            }
            // The ask may have a newer code, or have ended, by now: mark only the ask still waiting, as it stands.
            if owns(), asks.markEmailed(sessionId, challengeId: shown.challengeId) { onChallenge?(shown.challengeId) }
            return KIDResult(ok: true)
        }
        asks.clear(sessionId)
        setLocal(generation, SettingsChallengeState(status: .sending, permissions: names, challengeId: nil))
        var challengeKind: KIDChallengeKind?
        func fail(_ challengeId: String?, _ error: KIDError) -> KIDResult {
            if owns() {
                setLocal(
                    generation,
                    SettingsChallengeState(
                        status: .error, permissions: names, challengeId: challengeId, challengeKind: challengeKind),
                    error: error)
            }
            return KIDResult(ok: false, error: error)
        }
        func watch(_ challengeId: String, _ parentCode: ParentCode?, emailed: Bool, sendError: KIDError?) {
            guard owns() else { return }
            local = nil
            asks.watch(
                sessionId, challengeId: challengeId, permissions: names, challengeKind: challengeKind,
                parentCode: parentCode, emailed: emailed)
            if let sendError { asks.setSendError(sessionId, challengeId: challengeId, sendError) }
        }
        do {
            let result = try await client.sessionUpgrade(sessionId, permissionNames: names)
            guard let challenge = result.challenge else {
                await loadSession()
                if owns() { setLocal(generation, nil) }
                return KIDResult(ok: true)
            }
            challengeKind = settingsChallengeKindOf(challenge.type)
            // Nothing is sent without the player's email; the next call asks again, and this challenge just expires.
            if challengeKind == .ageAssurance, approverEmail == nil {
                return fail(
                    nil,
                    KIDError(status: 0, code: .invalidRequest, message: "The player's email is needed to verify their age."))
            }
            let parentCode = challengeKind == .parentalConsent ? ParentCode(challenge) : nil
            if approverEmail == nil, state.session?.hasApproverEmail == false {
                guard let parentCode else {
                    return fail(
                        nil,
                        KIDError(
                            status: 0, code: .invalidRequest, message: "The grownup's email is needed to send the request."))
                }
                // Not reported to onChallenge: only an emailed ask is resumable.
                watch(challenge.challengeId, parentCode, emailed: false, sendError: nil)
                return KIDResult(ok: true)
            }
            let sent = await client.challengeSendEmail(challenge.challengeId, email: approverEmail)
            if !sent.ok {
                let error = sent.error ?? toKIDError(nil)
                // With a code the ask stays up; asking again with the same permissions retries the email.
                if let parentCode {
                    watch(challenge.challengeId, parentCode, emailed: false, sendError: error)
                    return KIDResult(ok: false, error: error)
                }
                return fail(challenge.challengeId, error)
            }
            // Reported only after the email is sent, so a resume never picks up an un-emailed challenge.
            if owns() { onChallenge?(challenge.challengeId) }
            watch(challenge.challengeId, parentCode, emailed: true, sendError: nil)
            return KIDResult(ok: true)
        } catch {
            log(.error, "could not start the settings challenge \(error)")
            return fail(nil, toKIDError(error))
        }
    }

    /// Replaces the pending ask's expired parent code with a new one for the same request.
    @discardableResult
    package func refreshParentCode() async -> KIDResult {
        guard let ask = asks.get(initial.sessionId), ask.status == .pending, ask.parentCode != nil else {
            return KIDResult(
                ok: false, error: KIDError(status: 0, code: .invalidRequest, message: "There is no code to replace."))
        }
        return await asks.refreshParentCode(initial.sessionId, challengeId: ask.challengeId)
    }

    package func refresh() async {
        await loadSession()
    }

    package func destroy() {
        if ownsAsks { asks.stop() }
        if let attachment { asks.detach(initial.sessionId, attachment) }
        attachment = nil
        if let asksSubscription { asks.unsubscribe(asksSubscription) }
        asksSubscription = nil
        if let sessionsSubscription { sessions?.unsubscribe(sessionsSubscription) }
        sessionsSubscription = nil
        started = false
    }
}
