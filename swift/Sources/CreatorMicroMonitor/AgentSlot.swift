/// A dedicated agent slot has exactly one independent switch. The manual
/// key editor separately supports assigning actions to merged keycaps.
package enum AgentSlot: Equatable, Sendable {
    case unavailable, merged, free
    case assigned(KeyBinding)
}

extension InputLayout {
    package func agentSlot(for key: PhysicalKey, preferences: PadPreferences) -> AgentSlot {
        guard KeypadGeometry.liveLayers.contains(key.position.layer),
              KeypadGeometry.agentKeys.contains(key.number), let layer = self[key.position] else { return .unavailable }
        guard preferences.cap(at: key.number) == nil else { return .merged }
        guard layer.rehearsalEligibility(for: key.number) == .eligible else { return .unavailable }
        guard let pin = preferences.binding(for: key) else { return .free }
        return .assigned(pin)
    }
}
