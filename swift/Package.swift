// swift-tools-version: 6.0
import PackageDescription

// @generated fizzy-targets begin — written by `make swift-generate`; do not edit
// Each library target: its sources under swift/Sources/Fizzy, and the targets it
// depends on; then the targets published as products. See
// swift/Sources/FizzyGenerator/TargetPlan.swift.
let fizzyTargets: [(name: String, sources: [String], dependencies: [String])] = [
    (
        "FizzySDKCore",
        [
            "AccountClient.swift", "Auth/CookieAuth.swift", "AuthStrategy.swift", "CachePolicy.swift",
            "FizzyClient.swift", "FizzyConfig.swift", "FizzyError.swift", "FizzyFake.swift",
            "FizzyHooks.swift", "Generated/Metadata.swift", "Generated/QueryString.swift",
            "HTTP/ETagCache.swift", "HTTP/HTTPClient.swift", "HTTP/RequestExecutor.swift",
            "HTTP/StorageTransport.swift", "HTTP/Transport.swift", "HTTP/WriteConsistency.swift",
            "JSONValue.swift", "Pagination.swift", "PathParams.swift", "RequestOptions.swift",
            "Resilience/Bulkhead.swift", "Resilience/CircuitBreaker.swift", "Resilience/RateLimiter.swift",
            "Resilience/ResilienceConfig.swift", "ResolveURL.swift", "ResourceRoutes.generated.swift",
            "SensitiveRendering.swift", "Services/BaseService.swift", "TokenProvider.swift",
            "Webhooks/Verify.swift", "WireInstant.swift", "WireKey.swift",
        ],
        []
    ),
    (
        "FizzySharedUser",
        [
            "Generated/Models/User.swift", "Generated/Models/UserRole.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzySharedBoard",
        [
            "Generated/Models/Board.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedUser",
        ]
    ),
    (
        "FizzySharedColumn",
        [
            "Generated/Models/Color.swift", "Generated/Models/Column.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzySharedCardStatus",
        [
            "Generated/Models/CardStatus.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzySharedStep",
        [
            "Generated/Models/Step.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzySharedCard",
        [
            "Generated/Models/Card.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedBoard", "FizzySharedCardStatus", "FizzySharedColumn",
            "FizzySharedStep", "FizzySharedUser",
        ]
    ),
    (
        "FizzySharedCardRef",
        [
            "Generated/Models/CardRef.swift", "Generated/Models/RichTextBody.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzySharedExportStatus",
        [
            "Generated/Models/ExportStatus.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzySharedStringMap",
        [
            "Generated/Models/StringMap.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzyBoards",
        [
            "Generated/Accessors/BoardsAccessors.swift", "Generated/Models/BoardAccessUser.swift",
            "Generated/Models/BoardAccesses.swift", "Generated/Models/BoardInvolvement.swift",
            "Generated/Models/CreateBoardRequest.swift", "Generated/Models/UpdateBoardRequest.swift",
            "Generated/Services/BoardsService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedBoard", "FizzySharedUser",
        ]
    ),
    (
        "FizzyCards",
        [
            "Generated/Accessors/CardsAccessors.swift", "Generated/Models/Activity.swift",
            "Generated/Models/ActivityEventable.swift", "Generated/Models/ActivityParticulars.swift",
            "Generated/Models/AssignCardRequest.swift", "Generated/Models/CreateCardRequest.swift",
            "Generated/Models/MoveCardRequest.swift", "Generated/Models/TagCardRequest.swift",
            "Generated/Models/TriageCardRequest.swift", "Generated/Models/UpdateCardRequest.swift",
            "Generated/Services/CardsService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedBoard", "FizzySharedCard", "FizzySharedCardRef",
            "FizzySharedCardStatus", "FizzySharedColumn", "FizzySharedStep", "FizzySharedUser",
        ]
    ),
    (
        "FizzyColumns",
        [
            "Generated/Accessors/ColumnsAccessors.swift", "Generated/Models/CreateColumnRequest.swift",
            "Generated/Models/UpdateColumnRequest.swift", "Generated/Services/ColumnsService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedColumn",
        ]
    ),
    (
        "FizzyComments",
        [
            "Generated/Accessors/CommentsAccessors.swift", "Generated/Models/Comment.swift",
            "Generated/Models/CreateCommentRequest.swift", "Generated/Models/UpdateCommentRequest.swift",
            "Generated/Services/CommentsService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedCardRef", "FizzySharedUser",
        ]
    ),
    (
        "FizzyDevices",
        [
            "Generated/Accessors/DevicesAccessors.swift", "Generated/Models/RegisterDeviceRequest.swift",
            "Generated/Services/DevicesService.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzyIdentity",
        [
            "Generated/Accessors/IdentityAccessors.swift", "Generated/Models/Account.swift",
            "Generated/Models/Identity.swift", "Generated/Models/UpdateMyTimezoneRequest.swift",
            "Generated/Services/IdentityService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedUser",
        ]
    ),
    (
        "FizzyMiscellaneous",
        [
            "Generated/Accessors/MiscellaneousAccessors.swift", "Generated/Models/AccessToken.swift",
            "Generated/Models/AccessTokenPermission.swift", "Generated/Models/AccountExport.swift",
            "Generated/Models/AccountSettings.swift", "Generated/Models/BundleEmailFrequency.swift",
            "Generated/Models/CreateAccessTokenRequest.swift",
            "Generated/Models/CreatePushSubscriptionRequest.swift", "Generated/Models/JoinCode.swift",
            "Generated/Models/NotificationSettings.swift",
            "Generated/Models/UpdateAccountEntropyRequest.swift",
            "Generated/Models/UpdateAccountSettingsRequest.swift",
            "Generated/Models/UpdateBoardEntropyRequest.swift",
            "Generated/Models/UpdateBoardInvolvementRequest.swift",
            "Generated/Models/UpdateJoinCodeRequest.swift",
            "Generated/Models/UpdateNotificationSettingsRequest.swift",
            "Generated/Models/UpdateUserRoleRequest.swift", "Generated/Services/MiscellaneousService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedBoard", "FizzySharedExportStatus", "FizzySharedUser",
        ]
    ),
    (
        "FizzyNotifications",
        [
            "Generated/Accessors/NotificationsAccessors.swift",
            "Generated/Models/BulkReadNotificationsRequest.swift",
            "Generated/Models/FizzyNotification.swift", "Generated/Models/NotificationCard.swift",
            "Generated/Services/NotificationsService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedCardStatus", "FizzySharedColumn", "FizzySharedUser",
        ]
    ),
    (
        "FizzyPins",
        [
            "Generated/Accessors/PinsAccessors.swift", "Generated/Services/PinsService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedBoard", "FizzySharedCard", "FizzySharedCardStatus",
            "FizzySharedColumn", "FizzySharedStep", "FizzySharedUser",
        ]
    ),
    (
        "FizzyReactions",
        [
            "Generated/Accessors/ReactionsAccessors.swift",
            "Generated/Models/CreateCardReactionRequest.swift",
            "Generated/Models/CreateCommentReactionRequest.swift", "Generated/Models/Reaction.swift",
            "Generated/Services/ReactionsService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedUser",
        ]
    ),
    (
        "FizzySessions",
        [
            "Auth/MagicLinkFlow.swift", "Generated/Accessors/SessionsAccessors.swift",
            "Generated/Models/CompleteJoinRequest.swift", "Generated/Models/CompleteSignupRequest.swift",
            "Generated/Models/CreateSessionRequest.swift", "Generated/Models/PendingAuthentication.swift",
            "Generated/Models/RedeemMagicLinkRequest.swift", "Generated/Models/SessionAuthorization.swift",
            "Generated/Services/SessionsService.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzySteps",
        [
            "Generated/Accessors/StepsAccessors.swift", "Generated/Models/CreateStepRequest.swift",
            "Generated/Models/UpdateStepRequest.swift", "Generated/Services/StepsService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedStep",
        ]
    ),
    (
        "FizzyTags",
        [
            "Generated/Accessors/TagsAccessors.swift", "Generated/Models/Tag.swift",
            "Generated/Services/TagsService.swift",
        ],
        [
            "FizzySDKCore",
        ]
    ),
    (
        "FizzyUploads",
        [
            "Generated/Accessors/UploadsAccessors.swift", "Generated/Models/CreateDirectUploadRequest.swift",
            "Generated/Models/DirectUpload.swift", "Generated/Models/DirectUploadBlob.swift",
            "Generated/Models/DirectUploadMetadata.swift", "Generated/Services/UploadsService.swift",
            "StorageWatchdog.swift", "UploadsServiceExtensions.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedStringMap",
        ]
    ),
    (
        "FizzyUsers",
        [
            "Generated/Accessors/UsersAccessors.swift", "Generated/Models/DataExport.swift",
            "Generated/Models/RequestEmailAddressChangeRequest.swift",
            "Generated/Models/UpdateUserRequest.swift", "Generated/Services/UsersService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedExportStatus", "FizzySharedUser",
        ]
    ),
    (
        "FizzyWebhooks",
        [
            "Generated/Accessors/WebhooksAccessors.swift", "Generated/Models/CreateWebhookRequest.swift",
            "Generated/Models/UpdateWebhookRequest.swift", "Generated/Models/Webhook.swift",
            "Generated/Models/WebhookDelivery.swift", "Generated/Models/WebhookDeliveryEvent.swift",
            "Generated/Models/WebhookDeliveryEventCreator.swift",
            "Generated/Models/WebhookDeliveryEventEventable.swift",
            "Generated/Models/WebhookDeliveryRequest.swift",
            "Generated/Models/WebhookDeliveryResponse.swift", "Generated/Models/WebhookDeliveryState.swift",
            "Generated/Services/WebhooksService.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedBoard", "FizzySharedStringMap", "FizzySharedUser",
        ]
    ),
    (
        "Fizzy",
        [
            "Generated/Exports.swift", "Umbrella.swift",
        ],
        [
            "FizzySDKCore", "FizzySharedUser", "FizzySharedBoard", "FizzySharedColumn",
            "FizzySharedCardStatus", "FizzySharedStep", "FizzySharedCard", "FizzySharedCardRef",
            "FizzySharedExportStatus", "FizzySharedStringMap", "FizzyBoards", "FizzyCards", "FizzyColumns",
            "FizzyComments", "FizzyDevices", "FizzyIdentity", "FizzyMiscellaneous", "FizzyNotifications",
            "FizzyPins", "FizzyReactions", "FizzySessions", "FizzySteps", "FizzyTags", "FizzyUploads",
            "FizzyUsers", "FizzyWebhooks",
        ]
    ),
]
// Every target but the shared-model ones, which each service product re-exports.
let fizzyProducts: [String] = [
    "FizzySDKCore", "FizzyBoards", "FizzyCards", "FizzyColumns", "FizzyComments", "FizzyDevices",
    "FizzyIdentity", "FizzyMiscellaneous", "FizzyNotifications", "FizzyPins", "FizzyReactions",
    "FizzySessions", "FizzySteps", "FizzyTags", "FizzyUploads", "FizzyUsers", "FizzyWebhooks",
    "Fizzy",
]
// @generated fizzy-targets end

// Everything below builds from the table above.
//
// The SDK is one target per service over a shared core, because an app links
// whole Swift modules: Swift keeps every public declaration of a module it
// links, so a single Fizzy module cost every app all of its services' code and
// models. Import the per-service products to link only what you use; the
// `Fizzy` product re-exports all of them.
let fizzySourceRoot = "Sources/Fizzy"
let fizzyAllSources = Set(fizzyTargets.flatMap(\.sources))

let fizzyLibraryTargets: [Target] = fizzyTargets.map { target in
    // Core's HTTP client signs (and the webhook verifier checks) with
    // swift-crypto, and the one-call upload hashes its bytes (Content-MD5) with
    // it; no other target imports it.
    let external: [Target.Dependency] = ["FizzySDKCore", "FizzyUploads"].contains(target.name)
        ? [.product(name: "Crypto", package: "swift-crypto")] : []
    return .target(
        name: target.name,
        dependencies: target.dependencies.map { .target(name: $0) } + external,
        path: fizzySourceRoot,
        // The targets share one directory; each claims its own files and
        // excludes everyone else's.
        exclude: fizzyAllSources.subtracting(target.sources).sorted(),
        sources: target.sources,
        swiftSettings: [.swiftLanguageMode(.v6)]
    )
}

let package = Package(
    name: "Fizzy",
    platforms: [
        .iOS(.v16),
        .macOS(.v12),
    ],
    products: fizzyProducts.map { .library(name: $0, targets: [$0]) } + [
        // The request executor conformance suite, for an app's RequestExecutor:
        // ExecutorConformance.run(_:), framework-free.
        .library(name: "FizzyExecutorConformance", targets: ["FizzyExecutorConformance"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0"),
    ],
    targets: fizzyLibraryTargets + [
        .target(
            name: "FizzyExecutorConformance",
            // Drives the client through BoardsService only, so an app's
            // conformance run links core and Boards, not the whole SDK.
            dependencies: ["FizzyBoards"],
            path: "Sources/FizzyExecutorConformance",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        // Models a customer of one service product: depends on FizzyPins
        // alone and imports it plainly, so that module must re-export what
        // its API is spelled in (FizzySDKCore, the shared models a pin's card
        // lives in). A non-test target: `swift build` compiles it, and no
        // product names it, so a package depending on this one never builds it.
        .target(
            name: "FizzyServiceConsumer",
            dependencies: ["FizzyPins"],
            path: "Sources/FizzyServiceConsumer",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "FizzyGenerator",
            path: "Sources/FizzyGenerator",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "FizzyTests",
            dependencies: fizzyTargets.map { .target(name: $0.name) } + ["FizzyExecutorConformance", "FizzyGenerator"],
            path: "Tests/FizzyTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        // The public surface as an app's test target sees it: no @testable
        // import, so a missing `public` fails to compile here.
        .testTarget(
            name: "FizzyPublicAPITests",
            dependencies: ["Fizzy"],
            path: "Tests/FizzyPublicAPITests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
