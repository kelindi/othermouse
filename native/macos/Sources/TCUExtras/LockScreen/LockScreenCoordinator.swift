import Foundation

/// Attempt lifecycle and guardian rule of lock-screen auto-unlock. Pure state, clock injected.
///
/// The broker answers allow only when: an attempt this driver started is pending (≤ 10 s old, not yet used),
/// the driver watched this locked episode from its start with the guardian armed, no physical input was seen
/// since the lock, and fewer than 3 attempts were made in the episode.
final class LockScreenCoordinator: @unchecked Sendable {
    enum Resolution: String, Sendable { case consumed, revoked, timedOut = "timed_out" }
    enum Denial: Error, Equatable { case notInstalled, notLocked, noSession, guardianUnarmed, paused, attemptsExhausted, attemptPending }

    static let maxAttempts = 3
    static let attemptLifetime: TimeInterval = 10
    /// Input this soon after the lock is the tail of the gesture that locked (⌃⌘Q, a hot corner), not a person.
    static let lockGrace: TimeInterval = 1

    struct Episode { var started: Date; var guardianArmed = false; var attempts = 0; var paused = false }
    struct Attempt { var id: UUID; var started: Date; var conversation: String; var authorized = false }

    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private var episode: Episode?
    private var attempt: Attempt?
    private var resolutions: [(UUID, Resolution)] = []

    init(now: @escaping @Sendable () -> Date = Date.init) { self.now = now }

    var isPaused: Bool { lock.withLock { episode?.paused ?? false } }
    var resolutionLog: [Resolution] { lock.withLock { resolutions.map(\.1) } }

    func screenLocked() {
        lock.withLock {
            if let a = attempt { resolve(a, .revoked) }
            episode = Episode(started: now())
        }
    }

    func screenUnlocked() {
        lock.withLock {
            if let a = attempt { resolve(a, a.authorized ? .consumed : .revoked) }
            episode = nil
        }
    }

    /// The guardian tap is running for the current episode; without it nothing can be allowed.
    func guardianArmed() { lock.withLock { episode?.guardianArmed = true } }

    /// Physical key/mouse input while locked. True when this input just paused auto-unlock for the episode.
    @discardableResult
    func physicalInput() -> Bool {
        lock.withLock {
            guard let e = episode, !e.paused, now().timeIntervalSince(e.started) >= Self.lockGrace else { return false }
            episode?.paused = true
            if let a = attempt { resolve(a, .revoked) }
            return true
        }
    }

    func begin(conversation: String, hasSession: Bool) -> Result<UUID, Denial> {
        lock.withLock {
            guard let e = episode else { return .failure(.notLocked) }
            guard hasSession else { return .failure(.noSession) }
            guard e.guardianArmed else { return .failure(.guardianUnarmed) }
            guard !e.paused else { return .failure(.paused) }
            if let a = attempt {
                if now().timeIntervalSince(a.started) <= Self.attemptLifetime { return .failure(.attemptPending) }
                resolve(a, .timedOut)
            }
            guard e.attempts < Self.maxAttempts else { return .failure(.attemptsExhausted) }
            episode?.attempts += 1
            let a = Attempt(id: UUID(), started: now(), conversation: conversation)
            attempt = a
            return .success(a.id)
        }
    }

    /// The broker's answer to one plug-in query. Each attempt authorizes at most once.
    func authorize() -> Bool {
        lock.withLock {
            guard let e = episode, e.guardianArmed, !e.paused, let a = attempt, !a.authorized else { return false }
            guard now().timeIntervalSince(a.started) <= Self.attemptLifetime else {
                resolve(a, .timedOut)
                return false
            }
            attempt?.authorized = true
            return true
        }
    }

    /// The unlock sequence finished; an attempt still open here did not unlock in time.
    func finish(_ id: UUID, unlocked: Bool) {
        lock.withLock {
            guard let a = attempt, a.id == id else { return }
            resolve(a, unlocked && a.authorized ? .consumed : .timedOut)
            if unlocked { episode = nil }
        }
    }

    /// Must hold `lock`.
    private func resolve(_ a: Attempt, _ r: Resolution) {
        resolutions.append((a.id, r))
        if resolutions.count > 32 { resolutions.removeFirst() }
        attempt = nil
    }
}
