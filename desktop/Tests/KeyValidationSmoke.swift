import Foundation

@main
struct KeyValidationSmoke {
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else { fatalError("expected mock and closed ports") }
        let client = FlashClient(bindAddress: "127.0.0.1:\(CommandLine.arguments[1])", apiKey: nil)
        let accepted = try await client.validateKey("accepted")
        let revoked = try await client.validateKey("revoked")
        precondition(accepted && !revoked)
        do {
            _ = try await client.validateKey("server-error")
            fatalError("server error accepted")
        } catch { print("PASS: server error surfaced") }
        let unavailable = FlashClient(bindAddress: "127.0.0.1:\(CommandLine.arguments[2])", apiKey: nil)
        do {
            _ = try await unavailable.validateKey("accepted")
            fatalError("connection failure accepted")
        } catch { print("PASS: connection failure surfaced") }
        print("PASS: 200 accepted; 401 rejected")
    }
}
