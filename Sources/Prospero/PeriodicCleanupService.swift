import HummingbirdAuth
import HummingbirdFluent
import Logging
import ServiceLifecycle

/// Periodically deletes expired auth records: sessions, abandoned passkey
/// challenges, and invitations that expired unused.
///
/// Runs once at startup and then every `interval` (default one hour). The
/// sleep is cancelled on graceful shutdown. Copied from Life Balance, minus
/// its OAuth cleanup, which Prospero doesn't use.
struct PeriodicCleanupService: Service {
    let fluent: Fluent
    let interval: Duration
    let logger: Logger

    init(fluent: Fluent, interval: Duration = .seconds(3600), logger: Logger) {
        self.fluent = fluent
        self.interval = interval
        self.logger = logger
    }

    func run() async throws {
        while !Task.isCancelled {
            await performCleanup()
            do {
                try await Task.sleep(for: interval)
            } catch {
                break
            }
        }
    }

    private func performCleanup() async {
        let db = fluent.db()
        do {
            try await AuthSession.cleanupExpired(on: db, logger: logger)
            try await PasskeyChallenge.cleanupExpired(on: db)
            try await Invitation.cleanupExpired(on: db)
        } catch {
            logger.warning("Periodic cleanup failed: \(error)")
        }
    }
}
