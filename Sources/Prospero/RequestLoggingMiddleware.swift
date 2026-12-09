import Hummingbird
import Logging

/// Logs one line per request: method, matched route, status and duration,
/// plus the error when a handler throws.
///
/// The route is the pattern the router matched (`/prospero/invite/{token}`),
/// never the path the client sent: invitation links carry their token in the
/// path, and a log reader must not be able to redeem one. Requests that match
/// no route are logged as `-` for the same reason.
///
/// Successful requests log at `.info`, client errors at `.notice` and server
/// errors at `.error`, so a production level of `notice` still shows failures.
struct RequestLoggingMiddleware<Context: RequestContext>: RouterMiddleware {
    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        let start = ContinuousClock.now
        do {
            let response = try await next(request, context)
            log(request, context, status: response.status, start: start)
            return response
        } catch {
            let status = (error as? any HTTPResponseError)?.status ?? .internalServerError
            log(request, context, status: status, start: start, error: error)
            throw error
        }
    }

    private func log(
        _ request: Request,
        _ context: Context,
        status: HTTPResponse.Status,
        start: ContinuousClock.Instant,
        error: (any Error)? = nil
    ) {
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.seconds) * 1000
            + Double(elapsed.components.attoseconds) / 1e15
        var metadata: Logger.Metadata = [
            "method": "\(request.method.rawValue)",
            "route": "\(context.endpointPath ?? "-")",
            "status": "\(status.code)",
            "duration_ms": "\(Int(ms.rounded()))",
        ]
        if let error {
            metadata["error"] = "\(String(describing: error))"
        }
        let level: Logger.Level = switch status.code {
        case 500...: .error
        case 400..<500: .notice
        default: .info
        }
        context.logger.log(level: level, "Request", metadata: metadata)
    }
}
