import Foundation
import Testing
@testable import Notchmeter

/// Who vends menu bar extras is asked of every running app once, not on every app switch.
@Suite(.serialized) struct MenuBarVendors {
    final class Scanner: @unchecked Sendable {
        var scans = 0
        var result: [MenuBarExtent.Vendor] = [.init(pid: 1, name: "one")]
        func scan() -> [MenuBarExtent.Vendor] { scans += 1; return result }
    }

    @Test func aFreshListIsUsedAgainWithoutAskingEveryApp() {
        MenuBarExtent.forgetVendors()
        let scanner = Scanner()
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
        #expect(MenuBarExtent.vendors(now: t0, scan: scanner.scan) == scanner.result)
        #expect(MenuBarExtent.vendors(now: t0.addingTimeInterval(MenuBarExtent.vendorsLifetime - 1), scan: scanner.scan)
            == scanner.result)
        #expect(scanner.scans == 1)
        MenuBarExtent.forgetVendors()
    }

    @Test func anOldListIsScannedAgain() {
        MenuBarExtent.forgetVendors()
        let scanner = Scanner()
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
        _ = MenuBarExtent.vendors(now: t0, scan: scanner.scan)
        scanner.result = [.init(pid: 1, name: "one"), .init(pid: 2, name: "two")]
        #expect(MenuBarExtent.vendors(now: t0.addingTimeInterval(MenuBarExtent.vendorsLifetime), scan: scanner.scan)
            == scanner.result)
        #expect(scanner.scans == 2)
        // A clock that went backwards does not keep a list alive either.
        _ = MenuBarExtent.vendors(now: t0, scan: scanner.scan)
        #expect(scanner.scans == 3)
        MenuBarExtent.forgetVendors()
    }

    @Test func anAppLaunchingOrQuittingForgetsTheList() {
        MenuBarExtent.forgetVendors()
        let scanner = Scanner()
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
        _ = MenuBarExtent.vendors(now: t0, scan: scanner.scan)
        MenuBarExtent.forgetVendors()
        _ = MenuBarExtent.vendors(now: t0.addingTimeInterval(1), scan: scanner.scan)
        #expect(scanner.scans == 2)
        MenuBarExtent.forgetVendors()
    }
}
