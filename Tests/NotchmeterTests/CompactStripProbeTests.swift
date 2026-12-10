import AppKit
import Foundation
import Testing
@testable import Notchmeter

/// `CompactStripProbe` keeps a hosting view per run so that an app switch does not rebuild the readouts to measure
/// them. What that must never buy is a width that is out of date: Auto's fit is only as good as the widths it is
/// given, and a strip measured narrower than it now draws overlaps the menu bar.
@MainActor @Suite struct CompactStripProbeTests {
    let t0 = DateParsing.iso8601("2026-09-24T12:00:00Z")!

    func store(_ name: String) async throws -> (UsageStore, UserDefaults, String) {
        let suite = "NotchmeterTests.CompactStripProbe.\(name)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let window = LimitWindow(id: "five_hour", label: "Session", usedFraction: 0.04, resetsAt: t0.addingTimeInterval(3600), periodDuration: Period.fiveHours)
        let reading = UsageReading(tool: .claude, windows: [window], plan: "Max", fetchedAt: t0, observedAt: nil)
        let prefs = Preferences(defaults: defaults)
        prefs.compactStyle = .numbers
        prefs.usageDisplay = .used
        let store = UsageStore(prefs: prefs, providers: [FixtureProvider(reading: reading)], cache: ReadingCache(defaults: defaults),
                               defaults: defaults, drainLog: nil, reportFile: nil)
        await store.refresh(.claude, force: true)
        return (store, defaults, suite)
    }

    /// A kept view answers with what the store holds now, not with what it held when the run was first asked for.
    /// 4 % used is 96 % left, a digit wider, and nothing tells the probe: it has to notice through the view.
    @Test func aKeptRunIsMeasuredAgainWhenWhatItDrawsChanges() async throws {
        let (store, defaults, suite) = try await store("stale")
        defer { defaults.removePersistentDomain(forName: suite) }
        let index = try #require(store.visibleTools.firstIndex(of: .claude))
        let run = CompactFit.Run(style: .numbers, readouts: index ..< index + 1, overflow: 0)
        let probe = CompactStripProbe(store: store)
        let used = probe.width(run)
        #expect(used > 0, "a readout that measured as nothing would make the comparison below meaningless")
        #expect(probe.width(run) == used, "the same run asked for twice with nothing changed is the same width")
        #expect(probe.heldCount == 1, "and it is one view, not two")

        store.prefs.usageDisplay = .left
        let left = probe.width(run)
        let fresh = CompactStripProbe(store: store).width(run)
        #expect(fresh != used, "96% has to be wider than 4% for this to test anything")
        #expect(left == fresh, "the kept view has to answer as a view built now does")
    }

    /// The runs kept are bounded, and the one let go is the one asked for longest ago.
    @Test func itHoldsOnlySoManyRuns() async throws {
        let (store, defaults, suite) = try await store("bound")
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = CompactStripProbe(store: store)
        let runs = (0 ..< CompactStripProbe.held + 3).map { CompactFit.Run(style: .rings, readouts: 0 ..< 1, overflow: $0) }
        var widths: [CGFloat] = []
        for run in runs { widths.append(probe.width(run)) }
        #expect(probe.heldCount == CompactStripProbe.held)
        #expect(probe.width(runs[0]) == widths[0], "a run that was let go is measured again and answers the same")
        #expect(probe.heldCount == CompactStripProbe.held)
    }
}
