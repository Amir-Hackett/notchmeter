import AppKit
import Foundation
import Testing
@testable import Notchmeter

/// `CompactStripProbe` keeps the widths it has measured so that an app switch does not rebuild the readouts to
/// measure them again. What that must never buy is a width that is out of date: Auto's fit is only as good as the
/// widths it is given, and a strip measured narrower than it now draws overlaps the menu bar.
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

    /// A kept width is dropped when what it was measured from changes. 4 % used is 96 % left, a digit wider.
    /// This failed on macOS 15 while the probe kept a hosting view per run and left the noticing to SwiftUI:
    /// 30 pt against 37.
    @Test func aKeptWidthIsMeasuredAgainWhenWhatItDrawsChanges() async throws {
        let (store, defaults, suite) = try await store("stale")
        defer { defaults.removePersistentDomain(forName: suite) }
        let index = try #require(store.visibleTools.firstIndex(of: .claude))
        let run = CompactFit.Run(style: .numbers, readouts: index ..< index + 1, overflow: 0)
        let probe = CompactStripProbe(store: store)
        let used = probe.width(run, now: t0)
        #expect(used > 0, "a readout that measured as nothing would make the comparison below meaningless")
        #expect(probe.width(run, now: t0.addingTimeInterval(1)) == used)
        #expect(probe.measurements == 1, "the same run asked for again with nothing changed is not rendered again")

        store.prefs.usageDisplay = .left
        let left = probe.width(run, now: t0.addingTimeInterval(2))
        let fresh = CompactStripProbe(store: store).width(run, now: t0)
        #expect(fresh != used, "96% has to be wider than 4% for this to test anything")
        #expect(left == fresh, "the width kept has to be the one a probe built now measures")
        #expect(probe.measurements == 2)

        // And again: the registration that noticed the first change has fired, and a second change needs its own.
        store.prefs.usageDisplay = .used
        #expect(probe.width(run, now: t0.addingTimeInterval(3)) == used)
        #expect(probe.measurements == 3)
    }

    /// A change drops every run's width, not only the run that was measured last.
    @Test func aChangeDropsEveryRun() async throws {
        let (store, defaults, suite) = try await store("every")
        defer { defaults.removePersistentDomain(forName: suite) }
        let index = try #require(store.visibleTools.firstIndex(of: .claude))
        let numbers = CompactFit.Run(style: .numbers, readouts: index ..< index + 1, overflow: 0)
        let both = CompactFit.Run(style: .ringsAndNumbers, readouts: index ..< index + 1, overflow: 0)
        let probe = CompactStripProbe(store: store)
        _ = probe.width(numbers, now: t0)
        _ = probe.width(both, now: t0)
        store.prefs.usageDisplay = .left
        let fresh = CompactStripProbe(store: store)
        #expect(probe.width(numbers, now: t0) == fresh.width(numbers, now: t0))
        #expect(probe.width(both, now: t0) == fresh.width(both, now: t0))
        #expect(probe.measurements == 4)
    }

    /// With nothing observed changing, a width is trusted for `lifetime` and no longer: a countdown's text moves
    /// with the clock, which no observation reports.
    @Test func aWidthIsTrustedForItsLifetimeOnly() async throws {
        let (store, defaults, suite) = try await store("lifetime")
        defer { defaults.removePersistentDomain(forName: suite) }
        let run = CompactFit.Run(style: .rings, readouts: 0 ..< 1, overflow: 0)
        let probe = CompactStripProbe(store: store)
        let first = probe.width(run, now: t0)
        _ = probe.width(run, now: t0.addingTimeInterval(CompactStripProbe.lifetime - 1))
        #expect(probe.measurements == 1)
        #expect(probe.width(run, now: t0.addingTimeInterval(CompactStripProbe.lifetime)) == first)
        #expect(probe.measurements == 2, "at its lifetime a width is measured again")
        _ = probe.width(run, now: t0.addingTimeInterval(-5))
        #expect(probe.measurements == 3, "a clock that went backwards is not a reason to trust it for longer")
    }
}
