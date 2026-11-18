import Foundation

/// Events that flow between capture, transcription, extraction, storage and UI.
/// Cases for later phases are declared now so the contract is stable.
public enum AppEvent: Equatable {
    case meetingDetected(app: String, title: String)
    case meetingEnded(app: String, duration: TimeInterval)
    case recordingStarted(eventID: UUID)
    case recordingStopped(eventID: UUID, duration: TimeInterval)
    case processingStateChanged(eventID: UUID, state: ProcessingState)
    /// Live transcript segment (Phase 1). Partial segments are revised until `isFinal`.
    case transcriptSegment(StoredSegment)
    case actionItemsChanged(eventID: UUID?)
    case messageIngested(source: MessageSource, id: UUID)
    case failure(category: LogCategory, message: String)
}

public protocol EventPublishing: AnyObject {
    func publish(_ event: AppEvent)
}

/// Cancels a subscription. Subscriptions live until `cancel()` is called.
public final class EventSubscription {
    private let onCancel: () -> Void
    private let lock = NSLock()
    private var cancelled = false

    fileprivate init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }

    public func cancel() {
        lock.lock()
        let already = cancelled
        cancelled = true
        lock.unlock()
        if !already { onCancel() }
    }
}

/// Thread-safe publish/subscribe hub.
/// Handlers run synchronously on the publishing thread unless a queue is given.
public final class EventBus: EventPublishing {
    private struct Handler {
        let queue: DispatchQueue?
        let body: (AppEvent) -> Void
    }

    private let lock = NSLock()
    private var handlers: [UUID: Handler] = [:]

    public init() {}

    public var subscriberCount: Int {
        lock.lock(); defer { lock.unlock() }
        return handlers.count
    }

    @discardableResult
    public func subscribe(on queue: DispatchQueue? = nil, _ body: @escaping (AppEvent) -> Void) -> EventSubscription {
        let id = UUID()
        lock.lock()
        handlers[id] = Handler(queue: queue, body: body)
        lock.unlock()
        return EventSubscription { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.handlers.removeValue(forKey: id)
            self.lock.unlock()
        }
    }

    public func publish(_ event: AppEvent) {
        lock.lock()
        let current = Array(handlers.values)
        lock.unlock()
        for handler in current {
            if let queue = handler.queue {
                queue.async { handler.body(event) }
            } else {
                handler.body(event)
            }
        }
    }

    /// Async sequence of events. The subscription is released when the stream value is
    /// released (or the consuming task is cancelled), not on `break`, so don't keep the
    /// stream in a long-lived variable after you stop reading it.
    public func stream() -> AsyncStream<AppEvent> {
        AsyncStream { continuation in
            let subscription = self.subscribe { continuation.yield($0) }
            continuation.onTermination = { _ in subscription.cancel() }
        }
    }
}
