// A customer of one service product. Imports FizzyPins alone, plainly (never
// @testable), so this compiles only while FizzyPins re-exports everything its
// API is spelled in: the client from FizzySDKCore and the models a pin's card
// is made of, wherever the generator placed them.
import FizzyPins

func pinnedCardTitles(_ client: FizzyClient, accountId: String) async throws -> [String] {
    let cards: [Card] = try await client.pins.list(accountId: accountId)
    let service: any PinsServiceProtocol = client.pins
    _ = service
    let creator: User? = cards.first?.creator
    _ = creator
    let error: FizzyError? = nil
    _ = error
    return cards.map(\.title)
}
