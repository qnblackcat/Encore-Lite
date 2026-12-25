import Foundation

// Newer compilers call next(isolation:), which throws the sequence's own error type: the error comes back in a place the caller
// provides. An implementation that throws the ordinary way leaves that place as it was, and the client ends when it uses the error.
private struct Stop: Error, Equatable { let code: Int }

@inline(never) private func read(_ stream: AsyncThrowingStream<Int, any Error>) async -> (Int, (any Error)?) {
    var sum = 0
    do { for try await value in stream { sum += value } } catch { return (sum, error) }
    return (sum, nil)
}

@inline(never) private func gather(failing: Bool) async -> (Int, (any Error)?) {
    var sum = 0
    do {
        try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 1...4 { group.addTask { if failing && i == 3 { throw Stop(code: i) }; return i } }
            for try await value in group { sum += value }
        }
    } catch { return (sum, error) }
    return (sum, nil)
}

@main struct AsyncErrors {
    static func main() async {
        for round in 0..<64 {
            let (sum, error) = await read(AsyncThrowingStream { c in for i in 1...3 { c.yield(i) }; c.finish(throwing: Stop(code: round)) })
            guard sum == 6, (error as? Stop)?.code == round else { print("Stream gave", sum, String(describing: error)); exit(2) }
            let (all, none) = await read(AsyncThrowingStream { c in c.yield(5); c.finish() })
            guard all == 5, none == nil else { print("Stream without an error gave", all, String(describing: none)); exit(3) }
            let (_, failure) = await gather(failing: true)
            guard (failure as? Stop)?.code == 3 else { print("Group gave", String(describing: failure)); exit(4) }
            let (total, nothing) = await gather(failing: false)
            guard total == 10, nothing == nil else { print("Group without an error gave", total); exit(5) }
        }
        print("Async sequences passed 64 rounds of errors and ordinary ends")
    }
}
