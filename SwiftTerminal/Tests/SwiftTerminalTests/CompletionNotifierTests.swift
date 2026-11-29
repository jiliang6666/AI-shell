import Testing
@testable import SwiftTerminal

@MainActor
private final class FakeNotificationAuthorization: CompletionNotificationAuthorizationProviding {
    var current: Bool?
    var requested = false
    var requestResult = false

    func currentAuthorization() async -> Bool? { current }

    func requestAuthorization() async -> Bool {
        requested = true
        return requestResult
    }
}

struct CompletionNotifierTests {
    @Test("Notification authorization refreshes after denial and revocation")
    @MainActor
    func authorizationTracksCurrentSystemState() async {
        let provider = FakeNotificationAuthorization()
        let authorization = CompletionNotificationAuthorization(provider: provider)

        #expect(!(await authorization.isAuthorized()))
        #expect(provider.requested)

        provider.current = true
        #expect(await authorization.isAuthorized())

        provider.current = false
        #expect(!(await authorization.isAuthorized()))
    }
}
