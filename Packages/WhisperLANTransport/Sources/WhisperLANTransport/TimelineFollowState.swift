/// Display-only scroll policy, independent of scroll geometry and inference.
/// Layout changes never pull a reader away from history. Only finishing a user
/// scroll near the bottom, pressing Latest, or a new session resumes following.
public struct TimelineFollowState: Equatable, Sendable {
    public private(set) var followsLatest = true
    public private(set) var userIsScrolling = false
    public init() {}
    public mutating func beginUserScroll() {
        userIsScrolling = true
        followsLatest = false
    }
    public mutating func endUserScroll(nearBottom: Bool) {
        guard userIsScrolling else { return }
        userIsScrolling = false
        followsLatest = nearBottom
    }
    public mutating func resume() {
        followsLatest = true
        userIsScrolling = false
    }
    public mutating func reset() { self = Self() }
}
