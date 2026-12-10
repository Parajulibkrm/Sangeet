import Foundation

@MainActor
final class MixTracklistParser {
    init() {}

    func parseTracklist(videoId _: String) async -> MixTracklist? {
        nil
    }

    func hasCachedResult(for _: String) -> Bool {
        false
    }
}

extension Task where Success == MixTracklist?, Failure == Never {
    func value(timeout: Duration) async -> MixTracklist? {
        let (stream, continuation) = AsyncStream<MixTracklist?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let waiter = Task<Void, Never> {
            await continuation.yield(self.value)
        }
        let timer = Task<Void, Never> {
            try? await Task<Never, Never>.sleep(for: timeout)
            continuation.yield(nil)
        }
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next().flatMap(\.self)
        waiter.cancel()
        timer.cancel()
        continuation.finish()
        return first?.isMix == true ? first : nil
    }
}
