import XCTest
@testable import CreatorMicroMonitor

@MainActor
final class ManualContactClock {
    private struct Job {
        let deadline: Int
        let action: ContactTimer.Action
        var cancelled = false
        var delivered = false
    }

    private var jobs: [Job] = []
    var deadlines: [Int] { jobs.map(\.deadline) }
    var cancelled: [Int] { jobs.filter(\.cancelled).map(\.deadline) }

    var timer: ContactTimer {
        ContactTimer { deadline, action in
            let index = self.jobs.count
            self.jobs.append(Job(deadline: deadline, action: action))
            return { self.jobs[index].cancelled = true }
        }
    }

    func advance(to time: Int) {
        for i in jobs.indices where !jobs[i].delivered && !jobs[i].cancelled && jobs[i].deadline <= time {
            jobs[i].delivered = true
            jobs[i].action()
        }
    }

    func deliverCancelled(at deadline: Int) throws {
        let job = try XCTUnwrap(jobs.first { $0.deadline == deadline && $0.cancelled })
        job.action()
    }
}
