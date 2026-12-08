import Foundation
import Fizzy  // deliberately not @testable
import Testing

// Compiles only while no Fizzy type is ambiguous with Foundation's in a file
// importing both, as every app file is. Fizzy's Notification model is
// FizzyNotification in Swift (FizzyGenerator's swiftRenames), and the umbrella's
// unavailable `Notification` alias must drop out of lookup here, leaving the
// bare name to Foundation.
@Suite("Names beside Foundation")
struct NameCollisionTests {
    @Test func aBareNotificationIsFoundations() {
        let posted = Notification(name: Notification.Name("fizzy.probe"))
        #expect(posted.name.rawValue == "fizzy.probe")
    }

    @Test func fizzysNotificationKeepsItsSwiftOnlyName() {
        let type: FizzyNotification.Type = FizzyNotification.self
        #expect(String(describing: type) == "FizzyNotification")
    }
}
