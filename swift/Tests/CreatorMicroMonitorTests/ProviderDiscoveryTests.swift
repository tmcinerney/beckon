import BeckonActions
import XCTest

@MainActor
private final class DiscoveryProbe {
    var active = 0
    var maximum = 0
    var completions: [Int] = []

    func providers(count: Int) -> [any ActionProvider] {
        (0..<count).map { Source(index: $0, probe: self) }
    }

    private struct Source: ActionProvider {
        let index: Int
        let probe: DiscoveryProbe
        var descriptor: ActionDescriptor {
            .init(id: ActionID(rawValue: "demo.host\(index)")!, name: "Host \(index)",
                  disclosure: "", emptyMessage: "No agents", role: .agent)
        }
        func title(for target: ActionReference) -> String? { "Agent" }
        func discover(for targets: Set<ActionReference>) async throws -> [AvailableAction] {
            probe.active += 1
            probe.maximum = max(probe.maximum, probe.active)
            defer { probe.active -= 1 }
            try await Task.sleep(for: .milliseconds(index == 0 ? 65 : 5))
            probe.completions.append(index)
            if index == 2 { throw Offline() }
            let target = ActionReference(action: descriptor.id, parameters: ["session": "a"])
            return [AvailableAction(id: target, detail: "", state: "", help: "") { .completed }]
        }
        struct Offline: Error {}
    }
}

@MainActor
final class ProviderDiscoveryTests: XCTestCase {
    func testSlowComputerDoesNotSerializeUnrelatedLookupsOrReorderThePicker() async throws {
        let probe = DiscoveryProbe()
        let sources = probe.providers(count: 9)
        let result = try await ActionLibrary(sources).discover()
        XCTAssertGreaterThan(probe.maximum, 1)
        XCTAssertLessThanOrEqual(probe.maximum, 4)
        XCTAssertEqual(probe.active, 0)
        XCTAssertEqual(result.groups.map(\.id), sources.map(\.id))
        XCTAssertTrue(result.groups[2].options.isEmpty)
        XCTAssertEqual(result.operations.count, 8)
    }

    func testCancellingDiscoveryDiscardsResultsAndStopsOutstandingLookups() async {
        let probe = DiscoveryProbe()
        let library = ActionLibrary(probe.providers(count: 12))
        let task = Task { try await library.discover() }
        for _ in 0..<1_000 where probe.active == 0 && probe.completions.isEmpty { await Task.yield() }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled lookup returned a usable catalog")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(probe.completions.count, 12)
        XCTAssertEqual(probe.active, 0)
    }
}
