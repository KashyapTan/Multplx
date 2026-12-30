/// Presentation only. A control may stay interactive during synchronization
/// so a click can reconcile the exact reviewed intent. Never authorize writes
/// from this state. NativeHostStore.dispatch owns that boundary.
enum HostControlState: Equatable, Sendable {
    case ready, synchronizing, busy, pending, unavailable, disconnected, readOnly

    var isEnabled: Bool { self == .ready || self == .synchronizing }

    func applying(available: Bool, readOnly: Bool, busy: Bool, pending: Bool) -> Self {
        guard isEnabled else { return self }
        if readOnly { return .readOnly }
        if !available { return .unavailable }
        if pending { return .pending }
        if busy { return .busy }
        return self
    }
}

enum AstraControlAppearance {
    static func opacity(enabled: Bool) -> Double { enabled ? 1 : 0.45 }

    static func hoverOpacity(enabled: Bool, selected: Bool, hovered: Bool, increasedContrast: Bool) -> Double {
        guard enabled, hovered, !selected else { return 1 }
        return increasedContrast ? 0.94 : 0.82
    }
}
