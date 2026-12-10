import Foundation

/// Cancels the provider or reader owned by the current preparation, even if
/// the user replaced it before the provider returned its cancellation handle.
final class TransferPreparation {
    private let lock = NSLock()
    private var current: UUID?
    private var stop: (() -> Void)?
    private var lastActivity = ContinuousClock.now

    func begin() -> UUID {
        lock.lock()
        let previous = stop
        let attempt = UUID()
        current = attempt
        stop = nil
        lastActivity = .now
        lock.unlock()
        previous?()
        return attempt
    }

    func cancel(_ attempt: UUID? = nil) {
        lock.lock()
        guard attempt == nil || current == attempt else { lock.unlock(); return }
        let cancel = stop
        current = nil
        stop = nil
        lock.unlock()
        cancel?()
    }

    func isCancelled(_ attempt: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current != attempt
    }

    func track(_ attempt: UUID, cancel: @escaping () -> Void) -> Bool {
        lock.lock()
        guard current == attempt else { lock.unlock(); cancel(); return false }
        stop = cancel
        lock.unlock()
        return true
    }

    func untrack(_ attempt: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if current == attempt { stop = nil }
    }

    func touch(_ attempt: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if current == attempt { lastActivity = .now }
    }

    func isIdle(_ attempt: UUID, for duration: Duration) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current == attempt && lastActivity.duration(to: .now) >= duration
    }
}
