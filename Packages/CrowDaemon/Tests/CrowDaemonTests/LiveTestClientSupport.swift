import Hummingbird
import HummingbirdTesting

extension TestClientProtocol {
    /// Finish connecting this `.live` client. Call it first in any test that talks
    /// to the server some other way (`client.ws`, or a client of its own).
    ///
    /// `.live` starts connecting its client before the test body runs. If the body
    /// ends before that connect does, the framework's shutdown gives up on it and
    /// the connection leaks. A server that takes WebSocket upgrades then waits on it
    /// forever in its graceful shutdown, and the test never ends. It takes a loaded
    /// machine, so it shows up as a rare hang under parallel `swift test`. One
    /// request, whatever the answer, makes the connect finish first.
    func finishConnecting() async throws {
        try await execute(uri: "/health", method: .get) { _ in }
    }
}
