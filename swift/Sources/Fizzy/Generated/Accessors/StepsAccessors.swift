// @generated from OpenAPI spec — do not edit directly
import Foundation
@_exported import FizzySDKCore
@_exported import FizzySharedStep

extension AccountClient {
    public var steps: StepsService { service("steps") { StepsService(accountClient: self) } }
}

extension FizzyClient {
    public var steps: StepsService { serviceHost.steps }
}
