import FluentSQLiteDriver
import HummingbirdFluent
import Logging
import ServiceLifecycle
import ServiceLifecycleTestKit
import Testing
@testable import Prospero

/// Graceful shutdown doesn't cancel a service's task, so a cleanup service
/// that sleeps through it would hold every rollout until SIGKILL.
@Test(.timeLimit(.minutes(1)))
func cleanupServiceStopsPromptlyOnGracefulShutdown() async throws {
    let logger = Logger(label: "test")
    let fluent = Fluent(logger: logger)
    fluent.databases.use(.sqlite(.memory), as: .sqlite)
    await addMigrations(to: fluent)
    try await fluent.migrate()

    let service = PeriodicCleanupService(
        fluent: fluent, interval: .seconds(3600), logger: logger
    )
    let start = ContinuousClock.now
    try await testGracefulShutdown { trigger in
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await service.run() }
            // Let the startup cleanup finish and the long sleep begin.
            try await Task.sleep(for: .milliseconds(200))
            trigger.triggerGracefulShutdown()
            try await group.waitForAll()
        }
    }
    #expect(ContinuousClock.now - start < .seconds(5))
    try await fluent.shutdown()
}
