struct JoinedSwitches: Sendable {
    struct Pair: Equatable, Sendable {
        let keys: KeyPair
        let routes: Set<String>
    }

    private(set) var pairs: [PhysicalKey: Pair] = [:]

    init(_ groups: [LayerPosition: [KeyPair]] = [:], layout: InputLayout? = nil) {
        for (position, group) in groups {
            guard let layer = layout?[position] else { continue }
            var uses: [Int: Int] = [:]
            for pair in group {
                uses[pair.first, default: 0] += 1
                uses[pair.second, default: 0] += 1
            }
            for pair in group {
                // A joined hold needs two independently observable contacts.
                guard uses[pair.first] == 1, uses[pair.second] == 1,
                      let firstRoute = layer.observedRoute(for: pair.first),
                      let secondRoute = layer.observedRoute(for: pair.second) else { continue }
                let resolved = Pair(keys: pair, routes: [firstRoute, secondRoute])
                pairs[PhysicalKey(position: position, number: pair.first)] = resolved
                pairs[PhysicalKey(position: position, number: pair.second)] = resolved
            }
        }
    }

    func canonical(_ key: PhysicalKey) -> PhysicalKey {
        guard let pair = pairs[key] else { return key }
        return PhysicalKey(position: key.position, number: pair.keys.first)
    }
}
