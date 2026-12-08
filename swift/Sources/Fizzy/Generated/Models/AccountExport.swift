// @generated from OpenAPI spec — do not edit directly
import Foundation
import FizzySDKCore
import FizzySharedBoard
import FizzySharedExportStatus
import FizzySharedUser

public struct AccountExport: Codable, Sendable {
    public let createdAt: Date
    public let id: String
    public let status: ExportStatus
    public var downloadUrl: String?

    public init(
        createdAt: Date,
        id: String,
        status: ExportStatus,
        downloadUrl: String? = nil
    ) {
        self.createdAt = createdAt
        self.id = id
        self.status = status
        self.downloadUrl = downloadUrl
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: WireKey.self)
        self.createdAt = try container.decodeWireInstant(forKey: "createdAt")
        self.id = try container.decode(String.self, forKey: "id")
        self.status = try container.decode(ExportStatus.self, forKey: "status")
        self.downloadUrl = try container.decodeIfPresent(String.self, forKey: "downloadUrl")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: WireKey.self)
        try container.encodeWireInstant(self.createdAt, forKey: "createdAt")
        try container.encode(self.id, forKey: "id")
        try container.encode(self.status, forKey: "status")
        try container.encodeIfPresent(self.downloadUrl, forKey: "downloadUrl")
    }
}
