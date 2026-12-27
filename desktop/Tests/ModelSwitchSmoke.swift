import Foundation

@main
struct ModelSwitchSmoke {
    @MainActor static func main() async throws {
        guard CommandLine.arguments.count == 3 else { fatalError("expected fixture ports") }
        let json = #"{"alias":"test","engine_id":"test-model","family":"test","format":"gguf","eligible_on_host":true}"#
        let model = try JSONDecoder().decode(CatalogModel.self, from: Data(json.utf8))
        for port in CommandLine.arguments.dropFirst() {
            let client = FlashClient(bindAddress: "127.0.0.1:\(port)", apiKey: "test-key")
            let store = FlashAppStore(client: client, router: RouterProcess())
            await store.switchModel(model)
            precondition(!store.modelActionInProgress)
        }
        print("PASS: native model switch fixture completed")
    }
}
