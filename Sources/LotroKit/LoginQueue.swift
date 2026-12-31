import Foundation

/// Takes a number for a world and waits until it is called.
///
/// Asking again with the same ticket reports the same place in the queue, so waiting is just asking again now and then.
/// OneLauncher and ddolauncher both wait this way.
public struct LoginQueue: Sendable {
    private struct Place { let number, serving: Int, context: String }
    private static let faultsAllowed = 3

    private let http: any HTTP
    private let config: LauncherConfig
    private let pause: @Sendable (Duration) async throws -> Void

    public init(http: any HTTP, config: LauncherConfig, pause: @escaping @Sendable (Duration) async throws -> Void) {
        self.http = http
        self.config = config
        self.pause = pause
    }

    public func wait(status: WorldStatus, session: Session, subscription: Subscription, onPosition: @Sendable (Int) -> Void) async throws {
        // A busy world has several, and the official launcher picks one at random too. The number is only good for that one.
        guard let queue = status.queueURLs.randomElement() else { return }
        // The official launcher asks every 20 seconds unless told otherwise. Asking too often gets refused.
        let interval = min(max(config["WorldQueue.LoginQueue.RefreshSeconds"].flatMap(Int.init) ?? 20, 5), 120)
        var place = try await takeNumber(queue, session, subscription), faults = 0
        do {
            while place.number > place.serving {
                onPosition(place.number - place.serving)
                try await pause(.seconds(interval))
                do {
                    place = try await takeNumber(queue, session, subscription)
                    faults = 0
                } catch {
                    faults += 1
                    if faults > Self.faultsAllowed { throw error }
                }
                try Task.checkCancellation()
            }
        } catch {
            await leave(subscription: subscription, context: place.context, queue: queue)
            throw error
        }
    }

    private func takeNumber(_ queue: String, _ session: Session, _ subscription: Subscription) async throws -> Place {
        let reply = try XML.parse(try await send("WorldQueue.TakeANumber.Parameters", [subscription.id, session.ticket, queue]))
        // As with any Windows result, only the top bit means failure.
        guard let result = reply.text("HResult").flatMap(hexadecimal), result & 0x8000_0000 == 0,
              let number = reply.text("QueueNumber").flatMap(hexadecimal), let serving = reply.text("NowServingNumber").flatMap(hexadecimal)
        else {
            throw ServerError(reason: "LOTRO's login queue turned the request away. The world may be closed, or there were too many sign-ins in a short time. Try again in a few minutes.")
        }
        return Place(number: number, serving: serving, context: reply.text("ContextNumber") ?? "")
    }

    /// Runs outside the current task, because a cancelled task can't send requests.
    private func leave(subscription: Subscription, context: String, queue: String) async {
        await Task.detached { _ = try? await send("WorldQueue.LeaveQueue.Parameters", [subscription.id, context, queue], timeout: 5) }.value
    }

    private func send(_ template: String, _ values: [String], timeout: TimeInterval = 20) async throws -> Data {
        guard let address = config["WorldQueue.LoginQueue.URL"].flatMap(URL.init(string:)), var form = config[template] else {
            throw ServerError(reason: "The login queue's settings are missing.")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        for (index, value) in values.enumerated() {
            form = form.replacing("{\(index)}", with: value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }
        var request = URLRequest(url: try loginServer(address), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form.utf8)
        let (data, response) = try await http.send(request)
        guard response.statusCode == 200 else { throw ServerError(reason: "The login queue answered with error \(response.statusCode).") }
        return data
    }
}
