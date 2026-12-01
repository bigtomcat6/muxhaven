import Dispatch

/// Producer-side encode budget, independent of the client's display refresh.
/// Confined to the hosted terminal's serial queue, like the presentation encoder.
struct PresentationCadence {
    // Round up so sustained encodes never exceed 120 starts per second.
    private static let interval: DispatchTimeInterval = .nanoseconds(8_333_334)
    private var nextEncode: DispatchTime?

    func deadline(at now: DispatchTime) -> DispatchTime {
        guard let nextEncode, nextEncode > now else { return now }
        return nextEncode
    }

    mutating func beganEncoding(at now: DispatchTime) {
        // Charge from the actual start, not the finish or an overdue timer deadline.
        nextEncode = now + Self.interval
    }
}
