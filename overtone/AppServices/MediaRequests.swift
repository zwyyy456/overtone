import Foundation

actor MediaRequests<Value: Sendable> {
    private struct Key: Hashable {
        let identity: DerivedMediaIdentity
        let variant: String
    }

    private struct Job {
        let id: UUID
        let work: Task<Void, Never>
        var listeners: [UUID: CheckedContinuation<Value, any Error>]
    }

    private var jobs: [Key: Job] = [:]

    func load(_ identity: DerivedMediaIdentity, variant: String = "",
              operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let key = Key(identity: identity, variant: variant)
        let listener = UUID()
        let value: Value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if jobs[key] != nil {
                    jobs[key]?.listeners[listener] = continuation
                } else {
                    let id = UUID()
                    let work = Task(priority: .utility) { [weak self] in
                        let result: Result<Value, any Error>
                        do { result = .success(try await operation()) }
                        catch { result = .failure(error) }
                        await self?.finish(key, id: id, result: result)
                    }
                    jobs[key] = Job(id: id, work: work, listeners: [listener: continuation])
                }
            }
        } onCancel: {
            Task { await self.cancel(key, listener: listener) }
        }
        try Task.checkCancellation()
        return value
    }

    private func finish(_ key: Key, id: UUID, result: Result<Value, any Error>) {
        guard jobs[key]?.id == id, let job = jobs.removeValue(forKey: key) else { return }
        for listener in job.listeners.values { listener.resume(with: result) }
    }

    private func cancel(_ key: Key, listener: UUID) {
        guard let continuation = jobs[key]?.listeners.removeValue(forKey: listener) else { return }
        if jobs[key]?.listeners.isEmpty == true { jobs.removeValue(forKey: key)?.work.cancel() }
        continuation.resume(throwing: CancellationError())
    }
}
