/// Tracks firmware acknowledgements separately from report delivery. A key
/// may have changed as soon as its paint reaches HID, even without a reply.
struct KeyLightingReplies {
    struct Entry {
        let request: LayerRequest
        let position: LayerPosition?
        let ids: [Int]
        let clears: Bool
        var agent: AgentLightReceipt?
    }

    struct Resolution {
        let entry: Entry
        let newest: Bool
        let latestOfKind: Bool
        let cleanupUnconfirmed: Bool
    }

    private struct Paint {
        let id: Int
        var restoreSent = false
    }

    private static let maximumOutstanding = 32
    private var pending: [Int: Entry] = [:]
    private var lastPaint: [Int: Paint] = [:]
    // IDs increase for the lifetime of the process. The live indicator has
    // one slot, while the summary keeps the latest update and reset separately.
    private var latestUpdate = 0
    private var latestReset = 0

    var requests: [LayerRequest] { pending.values.map(\.request) }
    var ownedIDs: [Int] { lastPaint.keys.sorted() }

    func canPaint(_ ids: [Int]) -> Bool {
        // Save space for a clear even when firmware never acknowledges paint.
        pending.count < Self.maximumOutstanding - 1 &&
            Set(lastPaint.keys).union(ids).count <= KeypadGeometry.keyNumbers.count
    }

    func needsClear(_ ids: [Int]) -> [Int] {
        // A timeout does not mean the LED stayed on. Keep ownership for
        // shutdown without sending a duplicate reset at every layer change.
        ids.filter { lastPaint[$0]?.restoreSent == false }
    }

    mutating func record(_ entry: Entry) {
        let id = entry.request.id
        if pending.count == Self.maximumOutstanding, let oldest = pending.keys.min() {
            // A release takes precedence over tracking an old response. Keep
            // any corresponding cleanup debt even when ending its tracking.
            pending[oldest] = nil
        }
        pending[id] = entry
        if entry.clears { latestReset = id } else { latestUpdate = id }
        for key in entry.ids {
            if entry.clears { lastPaint[key]?.restoreSent = true }
            else { lastPaint[key] = Paint(id: id) }
        }
    }

    mutating func resolve(_ id: Int, accepted: Bool) -> Resolution? {
        guard let entry = pending.removeValue(forKey: id) else { return nil }
        let uncleared = entry.clears ? entry.ids.filter { key in
            lastPaint[key].map { $0.id < id } == true
        } : []
        if accepted {
            for key in uncleared { lastPaint[key] = nil }
        }
        return .init(entry: entry, newest: id == max(latestUpdate, latestReset),
                     latestOfKind: id == (entry.clears ? latestReset : latestUpdate),
                     cleanupUnconfirmed: !accepted && !uncleared.isEmpty)
    }
}
