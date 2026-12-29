/// One automatic load attempt per foreground visit. Manual operations win.
public struct ModelStartupPolicy: Sendable {
    public var modelID: String?
    public private(set) var active = false
    private var pending = false
    public init(modelID: String? = nil) { self.modelID = modelID }
    public mutating func enterForeground() {
        guard !active else { return }
        active = true; pending = true
    }
    public mutating func leaveForeground() { active = false; pending = false }
    public mutating func userOperation() { pending = false }
    public mutating func takeCandidate(installed: Set<String>, selected: String?, busy: Bool, inventoryReady: Bool) -> String? {
        guard active, pending, inventoryReady, !busy else { return nil }
        pending = false
        guard selected == nil, let modelID, installed.contains(modelID) else { return nil }
        return modelID
    }
}
