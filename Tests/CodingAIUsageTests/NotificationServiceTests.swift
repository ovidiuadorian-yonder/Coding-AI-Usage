import XCTest
@testable import CodingAIUsage

final class NotificationServiceTests: XCTestCase {
    @MainActor
    func testNotificationTrackingDoesNotAdvanceBeforePermissionIsAvailable() {
        let service = NotificationService()
        let usage = ServiceUsage(
            id: "windsurf",
            displayName: "Windsurf",
            shortLabel: "W",
            windows: [
                UsageWindow(id: "daily", name: "Daily", compactLabel: "d", utilization: 0.95, resetTime: nil)
            ],
            lastUpdated: .distantPast,
            error: nil
        )

        service.checkAndNotify(service: usage, threshold: 0.10)

        let mirror = Mirror(reflecting: service)
        let lastAlerts = mirror.descendant("lastAlerts") as? [String: Date]
        let belowThreshold = mirror.descendant("previouslyBelowThreshold") as? [String: Bool]

        XCTAssertEqual(lastAlerts, [:])
        XCTAssertEqual(belowThreshold, [:])
    }

    @MainActor
    func testAlertFiresBelowTheThresholdNotAtIt() async throws {
        // What the settings slider stores for 15%: 0.15000000000000002.
        let threshold = 0.05 + 2 * 0.05
        var sent = 0
        let service = NotificationService(
            requestPermissionHandler: { completion in completion(true) },
            configureAuthorizationHandler: { _ in },
            addRequestHandler: { _ in sent += 1 },
            bundleIdentifierProvider: { "test" }
        )
        service.requestPermission()
        try await Task.sleep(nanoseconds: 100_000_000)

        func check(used: Double) {
            service.checkAndNotify(
                service: ServiceUsage(
                    id: "codex", displayName: "Codex", shortLabel: "CX",
                    windows: [UsageWindow(id: "five_hour", name: "5-Hour", utilization: used, resetTime: nil)],
                    lastUpdated: Date(), error: nil
                ),
                threshold: threshold
            )
        }

        check(used: 0.85)
        XCTAssertEqual(sent, 0, "exactly 15% left is not below 15%")
        check(used: 0.86)
        XCTAssertEqual(sent, 1)
    }
}
