import FizzyPins

let client = FizzyClient(accessToken: "t", userAgent: "size-budget")
print(try await client.pins.list(accountId: "1").count)
