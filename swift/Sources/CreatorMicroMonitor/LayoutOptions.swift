package enum RehearsalEligibility: Equatable, Sendable {
    case eligible, invalidKey
    case vendorIntegration(key: Int)
    case deviceMacro(key: Int)
    case noAPISignal(key: Int)
    case sharedRoute(key: Int, route: String, otherKey: Int?)
}

extension PadLayer {
    func observedRoute(for number: Int) -> String? {
        guard number > 0, number <= keys.count, let route = keys[number - 1].route, key(for: route) == number else {
            return nil
        }
        return route
    }

    package func canObserve(_ number: Int) -> Bool { observedRoute(for: number) != nil }

    /// A merged cap needs two genuine API contact signals to measure its full hold.
    package func canObserve(_ pair: KeyPair) -> Bool { rehearsalEligibility(for: pair) == .eligible }

    /// Only known API routes can be tested as independent physical contacts.
    package func rehearsalEligibility(for number: Int, cap: KeyPair? = nil) -> RehearsalEligibility {
        if let cap {
            guard cap.contains(number) else { return .invalidKey }
            return rehearsalEligibility(for: cap)
        }
        guard number > 0, number <= keys.count else { return .invalidKey }
        let binding = keys[number - 1]
        switch binding.kind {
        case .vendorIntegration: return .vendorIntegration(key: number)
        case .deviceMacro: return .deviceMacro(key: number)
        case .smartAction, .deviceMapping: break
        }
        guard let route = binding.route, route.hasPrefix("SA_"),
              let id = Int(route.dropFirst(3)), id >= 0, route == "SA_\(id)" else {
            return .noAPISignal(key: number)
        }
        guard key(for: route) == number else {
            let other = keys.indices.first { $0 != number - 1 && keys[$0].route == route }
            return .sharedRoute(key: number, route: route, otherKey: other.map { $0 + 1 })
        }
        return .eligible
    }

    package func rehearsalEligibility(for pair: KeyPair) -> RehearsalEligibility {
        let first = rehearsalEligibility(for: pair.first)
        return first == .eligible ? rehearsalEligibility(for: pair.second) : first
    }
}

extension PadPreferences {
    /// Starting geometry for this preview. An explicitly saved split layout takes precedence.
    package static var initial: Self {
        var value = PadPreferences()
        value.wideCaps = KeyPair(11, 12).map { [$0] } ?? []
        return value
    }

    package var caps: [KeyPair] { wideCaps }

    package func cap(at number: Int) -> KeyPair? { wideCaps.first { $0.contains(number) } }

    package func members(of number: Int) -> [Int] { cap(at: number)?.numbers ?? [number] }

    package var hasAppLinks: Bool { followApplications || focusLinkedApplications }
    package var hasKeyLighting: Bool { bluetoothKeyLighting != .off || usbKeyLighting != .off }
    package var hasActiveLayerSettings: Bool {
        hasAppLinks || hasKeyLighting || bluetoothGlow != .device || usbGlow != .device
    }
    package var hasLayerSettings: Bool { hasActiveLayerSettings || hasCustomLinks }

    package func needsReview(for layout: InputLayout?) -> Bool {
        guard hasLayerSettings, let layout else { return false }
        return layoutRevision != layout.revision || linkOverrides.contains { layout[$0.position] == nil }
    }

    /// The layout is physical. Data from each layer decides whether we can count the merged key.
    func resolvedJoins(for layout: InputLayout?) -> [LayerPosition: [KeyPair]] {
        guard let layout else { return [:] }
        var groups: [LayerPosition: [KeyPair]] = [:]
        let merged = caps
        for (p, profile) in layout.profiles.enumerated() {
            for (i, layer) in profile.enumerated() {
                let available = merged.filter { layer.canObserve($0) }
                if !available.isEmpty { groups[.init(profile: p, layer: i + 1)] = available }
            }
        }
        return groups
    }

    /// Disabling an option offline must preserve unrelated, previously
    /// reviewed settings. No new effect may be enabled without the layout.
    package func canSaveOffline(over saved: Self) -> Bool {
        guard linkOverrides == saved.linkOverrides || linkOverrides.isEmpty else { return false }
        guard hasLayerSettings else { return true }
        return layoutRevision == saved.layoutRevision &&
            (!followApplications || saved.followApplications) &&
            (!focusLinkedApplications || saved.focusLinkedApplications) &&
            (bluetoothGlow == .device || saved.bluetoothGlow == bluetoothGlow) &&
            (usbGlow == .device || saved.usbGlow == usbGlow) &&
            (bluetoothKeyLighting == .off || saved.bluetoothKeyLighting == bluetoothKeyLighting) &&
            (usbKeyLighting == .off || saved.usbKeyLighting == usbKeyLighting) &&
            wideCaps == saved.wideCaps && bindings == saved.bindings
    }

    package mutating func clearLayerSettings() {
        linkOverrides.removeAll()
        followApplications = false
        focusLinkedApplications = false
        setKeyLighting(.off, for: .usb, layout: nil)
        setKeyLighting(.off, for: .bluetooth, layout: nil)
        setGlow(.device, for: .usb, layout: nil)
        setGlow(.device, for: .bluetooth, layout: nil)
        layoutRevision = nil
    }

    @discardableResult
    package mutating func setWide(_ pair: KeyPair, enabled: Bool) -> Bool {
        var current = caps.filter { $0 != pair }
        if enabled {
            guard !current.contains(where: pair.intersects) else { return false }
            current.append(pair)
        }
        wideCaps = current
        return true
    }

    package mutating func setFollowing(_ enabled: Bool, layout: InputLayout?) {
        setLink(\.followApplications, enabled, layout: layout)
    }

    package mutating func setFocusing(_ enabled: Bool, layout: InputLayout?) {
        setLink(\.focusLinkedApplications, enabled, layout: layout)
    }

    private mutating func setLink(_ key: WritableKeyPath<Self, Bool>, _ enabled: Bool, layout: InputLayout?) {
        if enabled {
            guard let layout, !needsReview(for: layout) else { return }
            layoutRevision = layout.revision
        }
        self[keyPath: key] = enabled
        if !hasLayerSettings { layoutRevision = nil }
    }
}
