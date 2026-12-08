import Foundation
import FizzyNotifications

// The former Swift name of a generated model, renamed because it collided with
// Foundation's `Notification`: in a file importing both Foundation and Fizzy, a
// bare `Notification` was ambiguous for type lookup.
//
// The alias is unavailable rather than deprecated on purpose. A deprecated
// alias is still a declaration named `Notification`, so it keeps the ambiguity
// the rename removes, and every app file that means Foundation's notification
// would still fail to compile. Unavailable, it drops out of lookup there. Code
// that meant Fizzy's type fails to compile: `Fizzy.Notification`, or a bare
// name in a file without Foundation, gets a fix-it to the new name; a bare name
// beside Foundation now means Foundation's type and fails as a type mismatch.

@available(*, unavailable, renamed: "FizzyNotification")
public typealias Notification = FizzyNotification
