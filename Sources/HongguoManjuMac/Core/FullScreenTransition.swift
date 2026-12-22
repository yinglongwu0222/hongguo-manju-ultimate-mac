/// Only AppKit completion ends a Space change. If the user goes back while
/// entering full screen, keep the newest intent and apply it once afterward.
struct FullScreenTransition {
    private(set) var destination: Bool?
    private var queued: Bool?
    var pending: Bool? { queued ?? destination }

    mutating func request(_ target: Bool, current: Bool) -> Bool {
        if let destination {
            queued = destination == target ? nil : target
            return false
        }
        guard current != target else { return false }
        destination = target
        return true
    }

    mutating func started(_ target: Bool) {
        destination = target
    }

    mutating func finished(_ actual: Bool) -> Bool? {
        defer { self = Self() }
        if let queued, queued != actual { return queued }
        return nil
    }
}
