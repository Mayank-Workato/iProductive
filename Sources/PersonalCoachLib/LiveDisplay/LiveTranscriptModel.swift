import Foundation
import SwiftUI

/// Feeds the live window from the event bus. Events are delivered on the main queue.
public final class LiveTranscriptModel: ObservableObject {
    @Published public private(set) var state = LiveTranscriptState()
    private var subscription: EventSubscription?

    public init(eventBus: EventBus) {
        subscription = eventBus.subscribe(on: .main) { [weak self] event in
            self?.state.apply(event)
        }
    }

    deinit { subscription?.cancel() }

    public func togglePause() { state.setPaused(!state.isPaused) }
    public func setPaused(_ paused: Bool) { state.setPaused(paused) }
    public func clear() { state.clear() }
}
