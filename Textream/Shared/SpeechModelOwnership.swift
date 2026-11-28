/// Access under LocalSpeechEngine's buffer lock. Tokens also fence queued model operations.
struct SpeechModelOwnership {
    private var generation = 0

    mutating func claim() -> Int {
        generation &+= 1
        return generation
    }

    func isCurrent(_ token: Int) -> Bool { generation == token }

    mutating func release(ownedBy token: Int? = nil) -> Int? {
        guard token == nil || token == generation else { return nil }
        return claim()
    }
}
