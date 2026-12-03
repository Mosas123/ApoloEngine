import Testing
@testable import ApoloEngine

struct G0DeviceResourceSnapshotTests {
    @Test func liveProcessCountersAreReadableAndNondecreasing() {
        let a = G0DeviceResourceSnapshot.capture()
        let b = G0DeviceResourceSnapshot.capture()
        #expect(b.uptimeMs >= a.uptimeMs)
        let userA = a.userCPUUs
        let userB = b.userCPUUs
        let sysA = a.systemCPUUs
        let sysB = b.systemCPUUs
        #expect(userA != nil && userB != nil)
        #expect(sysA != nil && sysB != nil)
        if let userA, let userB { #expect(userA >= 0 && userB >= userA) }
        if let sysA, let sysB { #expect(sysA >= 0 && sysB >= sysA) }
        #expect((a.residentBytes ?? 0) > 0)
        #expect((b.residentBytes ?? 0) > 0)
        #expect((a.peakResidentBytes ?? 0) > 0)
        #expect((b.peakResidentBytes ?? 0) >= (a.peakResidentBytes ?? 0))
        #expect(["nominal", "fair", "serious", "critical", "unknown"].contains(b.thermal))
    }

    @Test func unavailableCountersAreNotReportedAsZero() {
        let missing = G0DeviceResourceSnapshot(
            uptimeMs: 42, userCPUUs: nil, systemCPUUs: nil,
            residentBytes: nil, peakResidentBytes: nil, thermal: "unknown"
        )
        #expect(missing.fields == "uptimeMs=42 userCPUUs=unavailable systemCPUUs=unavailable residentBytes=unavailable peakResidentBytes=unavailable thermal=unknown")
    }
}
