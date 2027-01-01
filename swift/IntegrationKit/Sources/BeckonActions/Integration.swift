/// Registration is inert. Only an enabled integration may build providers.
/// Increment the revision when a previously approved action changes meaning.
public struct Integration: Identifiable, Sendable {
    public let id: ActionID
    public let revision: UInt
    public let name: String
    public let summary: String
    public let actions: Set<ActionID>
    fileprivate let make: @MainActor @Sendable () -> [any ActionProvider]

    public init(id: ActionID, revision: UInt = 1, name: String, summary: String,
                actions: Set<ActionID>, make: @escaping @MainActor @Sendable () -> [any ActionProvider]) {
        self.id = id
        self.revision = revision
        self.name = name
        self.summary = summary
        self.actions = actions
        self.make = make
    }
}

/// Native actions always keep their identifiers. If two integrations claim
/// a name, neither gets to run under the other one's saved authorization.
@MainActor
public struct IntegrationRegistry {
    public let integrations: [Integration]
    public let conflicts: Set<ActionID>
    private let native: [any ActionProvider]

    public init(native: [any ActionProvider], optional: [Integration]) {
        self.native = native
        let reserved = Set(native.map(\.id))
        let names = Dictionary(grouping: optional, by: \.id)
        let owners = Dictionary(grouping: optional.flatMap(\.actions), by: { $0 })
        let rejected = Set(optional.filter { entry in
            names[entry.id]?.count != 1 || entry.actions.isEmpty ||
            entry.actions.contains { reserved.contains($0) || owners[$0]?.count != 1 }
        }.map(\.id))
        conflicts = rejected
        integrations = optional.filter { !rejected.contains($0.id) }
    }

    public func library(enabling enabled: Set<ActionID>) -> ActionLibrary {
        var providers = [any ActionProvider]()
        var unavailable = [ActionID: String]()
        for entry in integrations {
            guard enabled.contains(entry.id) else {
                for id in entry.actions { unavailable[id] = entry.name + " · Off" }
                continue
            }
            let members = entry.make()
            guard members.count == entry.actions.count, Set(members.map(\.id)) == entry.actions else {
                for id in entry.actions { unavailable[id] = entry.name + " · Unavailable" }
                continue
            }
            providers += members
        }
        return ActionLibrary(providers + native, unavailableNames: unavailable)
    }
}
