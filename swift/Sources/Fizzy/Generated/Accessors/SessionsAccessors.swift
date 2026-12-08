// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore

extension AccountClient {
    public var sessions: SessionsService { service("sessions") { SessionsService(accountClient: self) } }
}

extension FizzyClient {
    public var sessions: SessionsService { serviceHost.sessions }
}
