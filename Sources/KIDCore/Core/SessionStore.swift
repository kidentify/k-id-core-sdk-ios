import Foundation

/// Orders the reads and writes of each session: a request takes a ticket when it is sent, and its response may
/// commit only if no request sent after it has committed already. Send order is the only order a client knows.
@MainActor
package final class SessionOrder {
    private var sent: [String: Int] = [:]
    private var committed: [String: Int] = [:]

    package init() {}

    /// A ticket for a session request about to be sent.
    package func take(_ sessionId: String) -> Int {
        let ticket = sent[sessionId, default: 0] + 1
        sent[sessionId] = ticket
        return ticket
    }

    /// Whether the response to `ticket` may commit; if so, it becomes the session's newest commit.
    package func admit(_ sessionId: String, _ ticket: Int) -> Bool {
        if ticket <= committed[sessionId, default: 0] { return false }
        committed[sessionId] = ticket
        return true
    }
}

/// The latest copy of each session, shared by every controller on one client, so a permission changed through
/// settings reaches the permission gate on the same session.
@MainActor
package final class SessionStore {
    private var latest: [String: Session] = [:]
    private var listeners: [UUID: (Session) -> Void] = [:]
    /// One order for every controller on the client, so a gate and each settings screen commit sessions in it.
    package let order = SessionOrder()

    package init() {}

    package func publish(_ session: Session) {
        if latest[session.sessionId] == session { return }
        latest[session.sessionId] = session
        for listener in listeners.values { listener(session) }
    }

    package func current(_ sessionId: String) -> Session? {
        latest[sessionId]
    }

    package func subscribe(_ listener: @escaping (Session) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = listener
        return id
    }

    package func unsubscribe(_ id: UUID) {
        listeners[id] = nil
    }
}
