package enum PadLink: Equatable, Sendable {
    case stopped, waiting, connected, multiple, unavailable, needsAccess, otherController

    package var running: Bool {
        self == .waiting || self == .connected || self == .multiple
    }
}

package enum Transport: String, Sendable {
    case usb = "USB"
    case bluetooth = "Bluetooth"

    init?(hidName: String) {
        switch hidName.lowercased() {
        case "usb": self = .usb
        case "bluetooth low energy", "bluetooth", "ble": self = .bluetooth
        default: return nil
        }
    }
}

/// From the last matched device.status reply. A USB transport alone does
/// not establish charging, and missing data must never be rendered as 0%.
package struct PadPower: Equatable, Sendable {
    package let percent: Int?
    package let charging: Bool?

    init?(percent: Int?, charging: Bool?) {
        let valid = percent.flatMap { (0...100).contains($0) ? $0 : nil }
        guard valid != nil || charging != nil else { return nil }
        self.percent = valid
        self.charging = charging
    }
}

package struct PhysicalKey: Equatable, Hashable, Sendable {
    package let position: LayerPosition
    package let number: Int

    package init(position: LayerPosition, number: Int) {
        self.position = position
        self.number = number
    }
}

package struct Reading: Identifiable, Sendable {
    package let id: Int
    package let position: LayerPosition?
    package let key: Int?
    package let pair: KeyPair?
    package let route: String?
    package let duration: Int?
    package let transport: Transport?
    package let kind: Kind

    package enum Kind: String, Sendable {
        case down = "Pressed"
        case up = "Released"
        case ignored = "Unmatched"
        case cancelled = "Cancelled"
        case layer = "Layer"
        case attached = "Connected"
        case detached = "Disconnected"
    }
}

/// The first and last contacts of a cap form one press. A foreign down
/// cancels the gesture even if it has no unique key to show in the UI.
enum ContactTransition: Equatable, Sendable {
    case down(PhysicalKey)
    case up(PhysicalKey)
    case overlap
}

/// Counts complete input pairs, including real short pulses.
/// The sampled events cannot establish how many presses the user intended.
package struct MonitorSession: Sendable {
    private struct Hold: Sendable {
        let firstRoute: String
        let started: Int
        var routes: Set<String>
    }
    private struct InterruptedHold: Sendable {
        var members: Set<String>
        var down: Set<String>
    }
    private var held: [PhysicalKey: Hold] = [:]
    private var interrupted: [InterruptedHold] = []
    private var joinedGroups: [LayerPosition: [KeyPair]] = [:]
    private var joined = JoinedSwitches()
    private var caps = Set<KeyPair>()
    package private(set) var capAttributionSuspended = false
    private var nextID = 0
    private var connection: UInt64?
    package private(set) var link: PadLink = .stopped
    package private(set) var transport: Transport?
    package internal(set) var power: PadPower?
    package private(set) var layout: InputLayout?
    package private(set) var layoutProblem: InputLayout.Problem?
    package private(set) var active: LayerPosition?
    package private(set) var control: LayerControl = .browseOnly
    package private(set) var keyHeld = false
    var connectionToken: UInt64? { connection }
    /// Live follows each attributable down, including repeated presses of the same key.
    /// Neither raw edges nor clearing the displayed counts should move the inspector.
    package private(set) var pressSequence: UInt64 = 0
    package private(set) var lastKey: PhysicalKey?
    package private(set) var history: [Reading] = []
    package private(set) var counts: [PhysicalKey: Int] = [:]
    package private(set) var durations: [PhysicalKey: Int] = [:]
    package private(set) var rawEdges = 0
    package private(set) var cancelled = 0
    package private(set) var completed = 0

    package init() {}

    package var canSelectLayer: Bool {
        link == .connected && active != nil && control.selectable && !keyHeld && !capAttributionSuspended
    }

    mutating func update(_ state: LayerControl, keyHeld: Bool, connection token: UInt64) {
        guard connection == token else { return }
        control = state
        self.keyHeld = keyHeld
    }

    /// Keep raw holds separate from logical contacts. Both members of a joined
    /// cap share a single held entry. An ambiguous route stays in interrupted
    /// until it releases, so it can cancel a tap without taking the selection.
    mutating func observe(_ event: PadEvent?, control state: LayerControl, keyHeld nowHeld: Bool,
                          connection token: UInt64, at time: Int) -> ContactTransition? {
        guard connection == token else { return nil }
        defer { update(state, keyHeld: nowHeld, connection: token) }
        if state == .layoutChanged {
            if control != state { receive(.invalidLayer, connection: token, at: time) }
            return nil
        }
        guard let event else { return nil }
        let contact = receive(event, connection: token, at: time)
        // A route with no safe physical attribution still interrupts a
        // pending double tap, even between its two presses.
        if !interrupted.isEmpty && (!held.isEmpty || (!keyHeld && nowHeld)) { return .overlap }
        switch contact {
        case .down where keyHeld, .up where nowHeld: return .overlap
        default: return contact
        }
    }

    func exclusivelyHolds(_ key: PhysicalKey) -> Bool {
        active == key.position && held.count == 1 && held[key] != nil && interrupted.isEmpty
    }

    package func isDown(_ key: PhysicalKey) -> Bool {
        held[canonical(key)] != nil
    }

    package func canonical(_ key: PhysicalKey) -> PhysicalKey {
        joined.canonical(key)
    }

    mutating func suspendCapAttribution() {
        capAttributionSuspended = true
        clearHolds(recordCancellation: true)
        lastKey = nil
    }

    mutating func configureCaps(_ preferences: PadPreferences) {
        capAttributionSuspended = false
        let updated = Set(preferences.caps)
        let changed = Set(caps.symmetricDifference(updated).flatMap(\.numbers))
        if !changed.isEmpty {
            counts = counts.filter { !changed.contains($0.key.number) }
            durations = durations.filter { !changed.contains($0.key.number) }
            if let lastKey, changed.contains(lastKey.number) { self.lastKey = nil }
        }
        caps = updated
        configureJoined(preferences.resolvedJoins(for: layout))
        // A mixed cap may have only one usable route. Never count that half as its own action.
        for key in Array(held.keys) where changed.contains(key.number) {
            if let hold = held.removeValue(forKey: key) {
                interrupted.append(InterruptedHold(members: hold.routes, down: hold.routes))
                recordCancellation(key, hold)
            }
        }
    }

    mutating func configureJoined(_ groups: [LayerPosition: [KeyPair]]) {
        joinedGroups = groups
        let updated = JoinedSwitches(groups, layout: layout)
        let affected = Set(joined.pairs.keys).union(updated.pairs.keys).filter {
            joined.pairs[$0] != updated.pairs[$0]
        }
        for key in affected {
            if let hold = held.removeValue(forKey: key) {
                let members = joined.pairs[key]?.routes ?? hold.routes
                interrupted.append(InterruptedHold(members: members, down: hold.routes))
                recordCancellation(key, hold)
            }
            // A count for the old membership would appear under a different cap.
            counts[key] = nil
            durations[key] = nil
        }
        if let lastKey, affected.contains(lastKey) { self.lastKey = nil }
        joined = updated
    }

    package mutating func resetCounts() {
        counts.removeAll()
        durations.removeAll()
        completed = 0
        rawEdges = 0
        cancelled = 0
        history.removeAll()
        lastKey = nil
        clearHolds()
    }

    mutating func disconnect(_ state: PadLink) {
        let wasConnected = connection != nil
        connection = nil
        link = state
        control = .browseOnly
        keyHeld = false
        clearHolds(recordCancellation: true)
        interrupted.removeAll()
        active = nil
        lastKey = nil
        if wasConnected { record(.detached) }
        transport = nil
        power = nil
    }

    mutating func attach(_ token: UInt64, transport: Transport = .usb, cache: Result<InputLayout, InputLayout.Problem>) {
        if connection != nil { disconnect(.waiting) }
        connection = token
        self.transport = transport
        link = .connected
        control = .browseOnly
        keyHeld = false
        active = nil
        lastKey = nil
        // Counts never transfer to a different cache revision or another physical pad.
        counts.removeAll()
        durations.removeAll()
        switch cache {
        case .success(let layout): self.layout = layout; layoutProblem = nil
        case .failure(let problem): layout = nil; layoutProblem = problem
        }
        joined = JoinedSwitches(joinedGroups, layout: layout)
        record(.attached)
    }

    @discardableResult
    mutating func receive(_ event: PadEvent, connection token: UInt64, at milliseconds: Int) -> ContactTransition? {
        guard connection == token else { return nil }
        switch event {
        case .reply: return nil
        case .layer(let position):
            guard active != position else { return nil }
            clearHolds(recordCancellation: true)
            active = position
            lastKey = nil
            record(.layer)
        case .invalidLayer:
            clearHolds(recordCancellation: true)
            active = nil
            lastKey = nil
        case .edge(let route, let down):
            rawEdges += 1
            let physical = active.flatMap { position in
                layout?[position]?.key(for: route).map { PhysicalKey(position: position, number: $0) }
            }
            if !interrupted.isEmpty,
               discard(route, down: down, among: physical.flatMap { joined.pairs[$0]?.routes } ?? [route]) {
                record(.ignored, route: route)
                return nil
            }
            guard !capAttributionSuspended, let physical,
                  joined.pairs[physical] != nil || !caps.contains(where: { $0.contains(physical.number) }) else {
                // A down seen before status (or on an ambiguous route) cannot begin a later press.
                if down { interrupted.append(InterruptedHold(members: [route], down: [route])) }
                record(.ignored, route: route)
                return nil
            }
            let key = canonical(physical)
            if down {
                if held[key] != nil {
                    // A second switch can join a wide cap. Repeating a down on
                    // the same switch might mean we missed its previous up.
                    if held[key]?.routes.insert(route).inserted == false, let start = held[key]?.started {
                        // Tolerate contact chatter only in the first 20 ms of
                        // the original press. Never extend this window.
                        return (0..<20).contains(milliseconds - start) ? nil : .overlap
                    }
                    return nil
                }
                held[key] = Hold(firstRoute: route, started: milliseconds, routes: [route])
                lastKey = key
                pressSequence += 1
                record(.down, key: key.number, route: route)
                return .down(key)
            } else if var hold = held[key], hold.routes.remove(route) != nil {
                guard hold.routes.isEmpty else { held[key] = hold; return nil }
                held[key] = nil
                completed += 1
                counts[key, default: 0] += 1
                let duration = max(0, milliseconds - hold.started)
                durations[key] = duration
                record(.up, key: key.number, route: route, duration: duration)
                return .up(key)
            } else {
                record(.ignored, route: route)
            }
        }
        return nil
    }

    private mutating func clearHolds(recordCancellation: Bool = false) {
        for (key, hold) in held {
            let members = joined.pairs[key]?.routes ?? hold.routes
            interrupted.append(InterruptedHold(members: members, down: hold.routes))
            if recordCancellation { self.recordCancellation(key, hold) }
        }
        held.removeAll()
    }

    private mutating func discard(_ route: String, down: Bool, among members: Set<String>) -> Bool {
        var discarded = false
        for index in interrupted.indices where !interrupted[index].members.isDisjoint(with: members) {
            // An interruption lasts until the last contact releases, including a contact that rolls back down.
            interrupted[index].members.formUnion(members)
            if down { interrupted[index].down.insert(route) } else { interrupted[index].down.remove(route) }
            discarded = true
        }
        if discarded { interrupted.removeAll { $0.down.isEmpty } }
        return discarded
    }

    private mutating func recordCancellation(_ key: PhysicalKey, _ hold: Hold) {
        cancelled += 1
        record(.cancelled, key: key.number, route: hold.firstRoute)
    }

    private mutating func record(_ kind: Reading.Kind, key: Int? = nil, route: String? = nil, duration: Int? = nil) {
        nextID += 1
        let pair = key.flatMap { number in
            active.flatMap { joined.pairs[PhysicalKey(position: $0, number: number)]?.keys }
        }
        history.insert(Reading(id: nextID, position: active, key: key, pair: pair, route: route,
                               duration: duration, transport: transport, kind: kind), at: 0)
        if history.count > 32 { history.removeLast() }
    }
}
