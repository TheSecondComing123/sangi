import Accessibility

/// Only the latest settled form is spoken. The delay and delivery are injectable so
/// tests can release the delay explicitly, even when the main actor is busy.
@MainActor
final class FormAnnouncement {
    private let delay: @MainActor () async -> Void
    private var pending: Task<Void, Never>?

    init(delay: @escaping @MainActor () async -> Void = {
        try? await Task.sleep(for: .milliseconds(250))
    }) {
        self.delay = delay
    }

    @discardableResult
    func schedule(_ deliver: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        cancel()
        let delay = self.delay
        let task = Task {
            guard !Task.isCancelled else { return }
            await delay()
            if !Task.isCancelled { deliver() }
        }
        pending = task
        return task
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}
