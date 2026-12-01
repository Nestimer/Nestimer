import XCTest
@testable import NesTimerCore

/// What the engine tells the server about its wakes, so a disputed count can be traced
/// from the usage journal (Release builds have no readable debug log).
final class DiagnosticsTests: XCTestCase {

    private func sent(_ r: Rig) -> String { r.api.diags.compactMap { $0 }.joined(separator: "\n") }

    func testAUsageEventIsReportedWithWhatTheEngineMadeOfIt() async {
        let r = Rig()
        r.api.policy = Fx.policy(limit: 15, used: 0, deviceUsed: 0)
        _ = await r.engine.onForeground()
        let warn = r.scheduler.events.first { $0.name.hasPrefix("warn10-") }!
        r.clock.advance(5 * 60)
        _ = await r.engine.onThreshold(eventName: warn.armName, observedMinutes: warn.deviceMinutes)
        let d = sent(r)
        XCTAssertTrue(d.contains("arm e"), d)                 // the first arming
        XCTAssertTrue(d.contains("ev \(warn.armName)"), d)    // the event as iOS named it
        XCTAssertTrue(d.contains("obs 0>5"), d)               // what it did to the count
    }

    func testAnEventTheCapsRejectIsStillReported() async {
        // Nothing new to count → normally no report. The rejected event is exactly what
        // a disputed count needs to show.
        let r = Rig()
        r.api.policy = Fx.policy(limit: 60, used: 0, deviceUsed: 0)
        _ = await r.engine.onForeground()
        await r.use(5)
        let reports = r.api.reports.count
        r.clock.advance(60)
        _ = await r.engine.onThreshold(eventName: "e1.chunk-5", observedMinutes: 5)   // a late repeat
        XCTAssertEqual(r.api.reports.count, reports + 1)
        XCTAssertTrue(r.api.diags.last??.contains("ev e1.chunk-5") ?? false, sent(r))
        XCTAssertEqual(r.store.state.observedMinutes, 5)
    }

    func testLinesAreSentOnceAndKeptWhenTheReportFails() async {
        let r = Rig()
        r.api.policy = Fx.policy(limit: 60, used: 0, deviceUsed: 0)
        r.api.reportFailures = [5]
        _ = await r.engine.onForeground()
        await r.use(5)
        XCTAssertTrue(r.api.diags.last??.contains("obs 0>5") ?? false)
        r.clock.advance(60)
        r.api.reportFailures = []
        _ = await r.engine.onForeground()            // retried with the next report
        XCTAssertTrue(r.api.diags.last??.contains("obs 0>5") ?? false)
        r.clock.advance(60)
        _ = await r.engine.onForeground()            // nothing new: no report at all
        XCTAssertEqual(r.api.reports.count, 2)
        XCTAssertTrue(r.store.state.diagLines?.isEmpty ?? true)
    }

    func testPendingLinesAreBounded() async {
        let r = Rig()
        r.api.policy = Fx.policy(limit: 600, used: 0, deviceUsed: 0)
        r.api.configFails = true
        r.api.reportsAlwaysFail = true
        _ = await r.engine.onForeground()
        for i in 0..<200 {
            r.clock.advance(1)
            _ = await r.engine.onThreshold(eventName: "e1.chunk-\(i)", observedMinutes: i)
        }
        XCTAssertLessThanOrEqual(r.store.state.diagLines?.count ?? 0, SyncEngine.diagLimit)
    }
}

extension DiagnosticsTests {
    func testWhatIsSentFitsTheServerLimitNewestFirst() async {
        let r = Rig()
        r.api.policy = Fx.policy(limit: 600, used: 0, deviceUsed: 0)
        r.store.update { s in s.diagLines = (0..<60).map { "line \($0) " + String(repeating: "x", count: 300) } }
        _ = await r.engine.onForeground()
        let d = r.api.diags.last!!
        XCTAssertLessThanOrEqual(d.count, SyncEngine.diagMaxChars)
        XCTAssertTrue(d.contains("line 59 "))
        XCTAssertFalse(d.contains("line 0 "))
    }

    func testUnsentLinesSurviveMidnight() async {
        let r = Rig(now: Fx.at(23))
        r.api.policy = Fx.policy(limit: 600, used: 0, deviceUsed: 0)
        r.store.update { s in s.diagLines = ["late evening"] }
        r.api.reportsAlwaysFail = true
        _ = await r.engine.onForeground()
        r.clock.advance(2 * 3600)
        r.api.reportsAlwaysFail = false
        await r.use(5)
        XCTAssertTrue(r.api.diags.compactMap { $0 }.contains { $0.contains("late evening") })
    }
}

/// The parent changes what counts (e.g. from all apps to Entertainment + Games).
final class CountedSelectionTests: XCTestCase {
    func testChangingWhatCountsReArmsUnderNewNamesAndKeepsTodaysCount() async {
        let r = Rig()
        r.api.policy = Fx.policy(limit: 60, used: 0, deviceUsed: 0)
        _ = await r.engine.onForeground()
        await r.use(10)
        let before = Set(r.scheduler.events.map(\.armName))
        let arms = r.scheduler.armCount

        r.clock.advance(60)
        let d = await r.engine.countedSelectionChanged(summary: "3 categories, 0 apps, 0 sites")

        XCTAssertEqual(r.scheduler.armCount, arms + 1, "iOS must get the new selection now")
        XCTAssertTrue(Set(r.scheduler.events.map(\.armName)).isDisjoint(with: before),
                      "new names, or the scheduler skips it as already armed")
        XCTAssertEqual(r.store.state.observedMinutes, 10)
        XCTAssertEqual(d.isShielded, false)
        XCTAssertTrue(r.store.state.diagLines?.contains { $0.contains("counted changed: 3 categories") } ?? false
                      || r.api.diags.compactMap { $0 }.contains { $0.contains("counted changed: 3 categories") })
    }

    func testChangingWhatCountsReArmsEvenPastTheRestartLimit() async {
        let r = Rig()
        r.api.policy = Fx.policy(limit: 60, used: 0, deviceUsed: 0)
        _ = await r.engine.onForeground()
        r.store.update { s in s.recentArms = Array(repeating: r.clock.now, count: SyncEngine.armStormLimit) }
        let arms = r.scheduler.armCount
        r.clock.advance(1)
        _ = await r.engine.countedSelectionChanged(summary: "x")
        XCTAssertEqual(r.scheduler.armCount, arms + 1)
    }
}
