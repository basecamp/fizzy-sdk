import Foundation
import XCTest

@testable import FizzyGenerator

/// Pins how the generator splits the library into targets (TargetPlan.swift):
/// where a model lands, what pulls one into core, what a composite depends on,
/// and the refusals. The committed table itself is held by
/// scripts/check-swift-service-drift.sh, which regenerates it.
final class TargetPlanTests: XCTestCase {
    private func model(_ name: String, refs: [String] = []) -> (String, (path: String, code: String)) {
        let body = refs.map { "    public let x\($0): \($0)" }.joined(separator: "\n")
        return (name, ("Generated/Models/\(name).swift", "import Foundation\npublic struct \(name): Codable {\n\(body)\n}\n"))
    }

    private func service(_ name: String, uses: [String]) -> (String, (service: (path: String, code: String), accessor: (path: String, code: String))) {
        let body = uses.map { "    public func get\($0)() async throws -> \($0) { fatalError() }" }.joined(separator: "\n")
        return (name, (
            ("Generated/Services/\(name)Service.swift", "public final class \(name)Service: BaseService {\n\(body)\n}\n"),
            ("Generated/Accessors/\(name)Accessors.swift", emitServiceAccessors(serviceName: name, className: "\(name)Service"))))
    }

    private func plan(
        models: [(String, (path: String, code: String))],
        services: [(String, (service: (path: String, code: String), accessor: (path: String, code: String)))],
        handWritten: [String: String] = ["FizzyClient.swift": "public final class FizzyClient {}"],
        serviceHandWritten: [String: [String]] = [:],
        composites: [(name: String, sources: [String], dependencies: [String])] = [],
        serviceDeps: [String: [String]] = [:]
    ) throws -> [PlannedTarget] {
        try planTargets(
            models: Dictionary(uniqueKeysWithValues: models),
            services: Dictionary(uniqueKeysWithValues: services),
            handWritten: handWritten,
            generatedCore: ["Generated/Metadata.swift"],
            exports: "Generated/Exports.swift",
            serviceHandWrittenSources: serviceHandWritten,
            compositeTargets: composites,
            umbrellaHandWrittenSources: [],
            serviceDependencies: serviceDeps)
    }

    func testAModelOneServiceReachesLivesWithThatService() throws {
        let targets = try plan(
            models: [model("Bookmark", refs: ["BookmarkStatus"]), model("BookmarkStatus"), model("Person"), model("Orphan")],
            services: [service("Bookmarks", uses: ["Bookmark", "Person"]), service("People", uses: ["Person"])])
        let homes = modelHomes(targets)
        XCTAssertEqual(homes["Bookmark"], "FizzyBookmarks")
        XCTAssertEqual(homes["BookmarkStatus"], "FizzyBookmarks", "reached through Bookmark")
        XCTAssertEqual(homes["Person"], "FizzySharedPerson", "two services reach it")
        XCTAssertEqual(homes["Orphan"], "FizzySDKCore", "no service reaches it")
        let bookmarks = try XCTUnwrap(targets.first { $0.name == "FizzyBookmarks" })
        XCTAssertEqual(bookmarks.dependencies, ["FizzySDKCore", "FizzySharedPerson"])
        XCTAssertTrue(bookmarks.sources.contains("Generated/Accessors/BookmarksAccessors.swift"))
    }

    func testAModelSharedWithAServiceItBuildsOnLivesWithTheOwner() throws {
        // Projects builds on Folders, so Folder, which both reach, stays with
        // Folders rather than going to a shared target; Person, which People
        // reaches too, is shared.
        let targets = try plan(
            models: [model("Folder"), model("Home", refs: ["Folder"]), model("Person")],
            services: [service("Folders", uses: ["Folder"]), service("Projects", uses: ["Home", "Person"]),
                       service("People", uses: ["Person"])],
            serviceDeps: ["Projects": ["Folders"]])
        let homes = modelHomes(targets)
        XCTAssertEqual(homes["Folder"], "FizzyFolders")
        XCTAssertEqual(homes["Home"], "FizzyProjects")
        XCTAssertEqual(homes["Person"], "FizzySharedPerson")
        let projects = try XCTUnwrap(targets.first { $0.name == "FizzyProjects" })
        XCTAssertEqual(projects.dependencies, ["FizzySDKCore", "FizzyFolders", "FizzySharedPerson"])
        let folders = try XCTUnwrap(targets.first { $0.name == "FizzyFolders" })
        XCTAssertEqual(folders.dependencies, ["FizzySDKCore"])
    }

    func testAnOwnerSortingAfterItsDependentIsDeclaredFirst() throws {
        // Internal sorts before MyAssignments but depends on it.
        let targets = try plan(
            models: [model("MyAssignment")],
            services: [service("Internal", uses: ["MyAssignment"]), service("MyAssignments", uses: ["MyAssignment"])],
            serviceDeps: ["Internal": ["MyAssignments"]])
        let names = targets.map(\.name)
        XCTAssertLessThan(try XCTUnwrap(names.firstIndex(of: "FizzyMyAssignments")),
                          try XCTUnwrap(names.firstIndex(of: "FizzyInternal")))
        XCTAssertEqual(modelHomes(targets)["MyAssignment"], "FizzyMyAssignments")
    }

    func testAServiceDependencyCycleOrUnknownServiceIsRefused() {
        let services = [service("A", uses: []), service("B", uses: [])]
        XCTAssertThrowsError(try plan(models: [], services: services, serviceDeps: ["A": ["B"], "B": ["A"]]))
        XCTAssertThrowsError(try plan(models: [], services: services, serviceDeps: ["A": ["Missing"]]))
    }

    func testModelsTheSameServicesReachShareATargetOfTheirOwn() throws {
        // Card and its Step are reached by Cards and Everything; Bucket by those
        // and Todos too. Each set of reaching services is one target, named for
        // the model the rest hang off, so linking Todos links Bucket and not Card.
        let targets = try plan(
            models: [model("Card", refs: ["Step", "Bucket"]), model("Step"), model("Bucket"), model("Todo", refs: ["Bucket"])],
            services: [service("Cards", uses: ["Card"]), service("Everything", uses: ["Card"]), service("Todos", uses: ["Todo"])])
        let homes = modelHomes(targets)
        XCTAssertEqual(homes["Card"], "FizzySharedCard")
        XCTAssertEqual(homes["Step"], "FizzySharedCard", "reached by exactly the services that reach Card")
        XCTAssertEqual(homes["Bucket"], "FizzySharedBucket")
        XCTAssertEqual(homes["Todo"], "FizzyTodos")
        func target(_ name: String) throws -> PlannedTarget { try XCTUnwrap(targets.first { $0.name == name }) }
        XCTAssertEqual(try target("FizzySharedCard").dependencies, ["FizzySDKCore", "FizzySharedBucket"])
        XCTAssertEqual(try target("FizzySharedBucket").dependencies, ["FizzySDKCore"])
        XCTAssertEqual(try target("FizzyCards").dependencies, ["FizzySDKCore", "FizzySharedBucket", "FizzySharedCard"])
        XCTAssertEqual(try target("FizzyTodos").dependencies, ["FizzySDKCore", "FizzySharedBucket"])
        // Declared after core and before anything that depends on them; planTargets
        // refuses an order that breaks this, so planning at all is the check.
        XCTAssertEqual(Array(targets.map(\.name).prefix(3)), ["FizzySDKCore", "FizzySharedBucket", "FizzySharedCard"])
        XCTAssertFalse(targets.contains { $0.name.hasPrefix("FizzyShared") && $0.sources.contains { !$0.hasPrefix("Generated/Models/") } })
    }

    func testAModelNoServiceReachesGoesWithWhatItNames() throws {
        // A deprecated alias and a wrapper the service unwraps are reached by no
        // service. Placed in core, each would drag what it names into core with
        // it; they go with what they name instead.
        let targets = try plan(
            models: [
                model("Subtask"), model("CardStep", refs: ["Subtask"]),
                model("Person"), model("Event"), model("ProgressWrapper", refs: ["Person", "Event"]),
                model("Lonely", refs: ["Person"]),
            ],
            services: [
                service("Subtasks", uses: ["Subtask"]), service("CardSteps", uses: ["Subtask"]),
                service("Reports", uses: ["Event"]), service("Timeline", uses: ["Event"]),
            ],
            handWritten: ["FizzyClient.swift": "public final class FizzyClient { var p: Person? }"])
        let homes = modelHomes(targets)
        XCTAssertEqual(homes["CardStep"], "FizzySharedSubtask", "named for Subtask, not for the alias")
        XCTAssertEqual(homes["Subtask"], "FizzySharedSubtask")
        XCTAssertEqual(homes["Person"], "FizzySDKCore", "a core source names it")
        XCTAssertEqual(homes["ProgressWrapper"], "FizzySharedEvent", "with the one non-core model it names")
        XCTAssertEqual(homes["Event"], "FizzySharedEvent")
        XCTAssertEqual(homes["Lonely"], "FizzySDKCore", "it names only core")
    }

    func testAWrapperOfAWrapperIsPlacedWhateverTheirNames() throws {
        // The outer wrapper names only the inner one, which no service reaches
        // either; both go with Board in either name order.
        for (outer, inner) in [("AWrapper", "ZWrapper"), ("ZZWrapper", "ZWrapper")] {
            let targets = try plan(
                models: [model("Board"), model(inner, refs: ["Board"]), model(outer, refs: [inner])],
                services: [service("Boards", uses: ["Board"])])
            let homes = modelHomes(targets)
            XCTAssertEqual(homes["Board"], "FizzyBoards", "\(outer) -> \(inner)")
            XCTAssertEqual(homes[inner], "FizzyBoards", "\(outer) -> \(inner)")
            XCTAssertEqual(homes[outer], "FizzyBoards", "\(outer) -> \(inner)")
        }
    }

    func testAServiceAccessorReexportsWhatItsTypesLiveIn() {
        let accessor = emitServiceAccessors(
            serviceName: "Cards", className: "CardsService", reexports: ["FizzySDKCore", "FizzySharedCard"])
        XCTAssertTrue(accessor.contains("@_exported import FizzySDKCore\n@_exported import FizzySharedCard\n"), accessor)
        // Both spellings, so `import FizzyCards` alone gives `client.cards` and `account.cards`.
        XCTAssertTrue(accessor.contains("extension AccountClient {\n    public var cards: CardsService { service(\"cards\") { CardsService(accountClient: self) } }"), accessor)
        XCTAssertTrue(accessor.contains("extension FizzyClient {\n    public var cards: CardsService { serviceHost.cards }"), accessor)
        XCTAssertEqual(
            importingCore("// x\nimport Foundation\n\nstruct A {}\n", modules: ["FizzySDKCore", "FizzySharedCard"]),
            "// x\nimport Foundation\nimport FizzySDKCore\nimport FizzySharedCard\n\nstruct A {}\n")
    }

    func testACoreModelPullsWhatItNamesIntoCore() throws {
        // Only Todos reaches Shared and Detail, so both would live with Todos.
        // A core source names Shared, which pins it to core; Detail must follow
        // it there, or core would import a service target. Only the closure
        // pass moves Detail: no service reaches it a second time.
        let targets = try plan(
            models: [model("Shared", refs: ["Detail"]), model("Detail")],
            services: [service("Todos", uses: ["Shared"]), service("Cards", uses: [])],
            handWritten: ["FizzyClient.swift": "public final class FizzyClient { var s: Shared? }"])
        XCTAssertEqual(modelHomes(targets)["Shared"], "FizzySDKCore")
        XCTAssertEqual(modelHomes(targets)["Detail"], "FizzySDKCore")
    }

    func testTheScanSeesCodeThatAStringOrCommentWouldHide() throws {
        // A model named only inside an interpolation, or after a string holding
        // "//" or "/*", is still a reference from core.
        let cases = [
            #"let s = "\(Bookmark.self)""#,
            #"func f(url: String = "https://x") -> Bookmark { fatalError() }"#,
            #"let a = "/*"; let b: Bookmark? = nil; let c = "*/""#,
            // A raw one-line string whose text starts with a quote is not a
            // multi-line string: nothing follows its """ but more code.
            ##"let q = #"""#; let b: Bookmark? = nil"##,
            ##"let q = #""""#; let b: Bookmark? = nil"##,
        ]
        for code in cases {
            let targets = try plan(
                models: [model("Bookmark")],
                services: [service("Bookmarks", uses: ["Bookmark"])],
                handWritten: ["FizzyClient.swift": "public final class FizzyClient {}", "Helper.swift": code])
            XCTAssertEqual(modelHomes(targets)["Bookmark"], "FizzySDKCore", code)
        }
    }

    func testACompositeDoesNotDependOnAccessorsNamedInStringsOrComments() throws {
        let targets = try plan(
            models: [],
            services: [service("Todos", uses: []), service("Cards", uses: []), service("People", uses: [])],
            handWritten: [
                "FizzyClient.swift": "public final class FizzyClient {}",
                "Summary.swift": #"let s = "foo.todos"; /* .cards */ let u = "https://x"; func f(a: AccountClient) { _ = a.people }"#,
            ],
            composites: [("FizzySummaries", ["Summary.swift"], [coreTargetName])])
        let composite = try XCTUnwrap(targets.first { $0.name == "FizzySummaries" })
        XCTAssertEqual(composite.dependencies, ["FizzySDKCore", "FizzyPeople"])
    }

    func testTheSourceRootDefaultsToTheLibraryNotTheParentOfOutput() {
        let resolve = { (p: String) in p.hasPrefix("/") ? p : "/repo/swift/" + p }
        XCTAssertEqual(sourceRoot(sources: nil, resolve: resolve), "/repo/swift/Sources/Fizzy",
                       "a scratch --output must not make its parent (say /tmp) the source root")
        XCTAssertEqual(sourceRoot(sources: "/x/Sources/Fizzy", resolve: resolve), "/x/Sources/Fizzy")
    }

    func testTheWalkSkipsGeneratedAndAnOutputInsideTheRoot() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("targetplan-walk-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        for (path, code) in [
            ("FizzyClient.swift", "public final class FizzyClient {}"),
            ("Services/BaseService.swift", "open class BaseService {}"),
            ("Generated/Models/Todo.swift", "struct Todo {}"),
            ("Scratch/Models/Todo.swift", "struct Todo {}"),
            ("README.md", "not swift"),
        ] {
            let url = URL(fileURLWithPath: root + "/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try code.write(to: url, atomically: true, encoding: .utf8)
        }
        let found = try handWrittenSources(root: root, output: root + "/Scratch")
        XCTAssertEqual(found.keys.sorted(), ["FizzyClient.swift", "Services/BaseService.swift"])
    }

    func testTwoSchemasEmittingOneSwiftNameAreRefusedNotOverwritten() {
        var registry = ModelRegistry()
        XCTAssertNoThrow(try registry.add(
            "FizzyNotification", schema: "Notification", path: "/out/Models/FizzyNotification.swift", code: "first"))
        XCTAssertThrowsError(try registry.add(
            "FizzyNotification", schema: "FizzyNotification", path: "/out/Models/FizzyNotification.swift", code: "second")) { error in
            XCTAssertTrue("\(error)".contains("schema Notification") && "\(error)".contains("schema FizzyNotification"), "\(error)")
        }
        // On macOS FizzyNotification.swift and fizzynotification.swift are one file.
        XCTAssertThrowsError(try registry.add(
            "fizzynotification", schema: "fizzynotification", path: "/out/Models/fizzynotification.swift", code: "third"))
        XCTAssertEqual(registry.models.count, 1)
        XCTAssertEqual(registry.models["FizzyNotification"]?.code, "first", "nothing was overwritten")
    }

    func testTheWalkComparesRootAndOutputThroughSymlinks() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("targetplan-link-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: base) }
        let real = base + "/real"
        for (path, code) in [("FizzyClient.swift", "public final class FizzyClient {}"),
                             ("Scratch/Models/Todo.swift", "struct Todo {}")] {
            let url = URL(fileURLWithPath: real + "/" + path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try code.write(to: url, atomically: true, encoding: .utf8)
        }
        try fm.createSymbolicLink(atPath: base + "/link", withDestinationPath: real)
        // The root through the link, the output by its real path (as /tmp and
        // /private/tmp name one directory on macOS), and the other way round.
        XCTAssertEqual(try handWrittenSources(root: base + "/link", output: real + "/Scratch").keys.sorted(),
                       ["FizzyClient.swift"])
        XCTAssertEqual(try handWrittenSources(root: real, output: base + "/link/Scratch").keys.sorted(),
                       ["FizzyClient.swift"])
    }

    func testTwoServicesClaimingOneSourceIsRefused() {
        XCTAssertThrowsError(try plan(
            models: [], services: [service("Todos", uses: []), service("Cards", uses: [])],
            handWritten: ["FizzyClient.swift": "public final class FizzyClient {}", "Shared.swift": ""],
            serviceHandWritten: ["Todos": ["Shared.swift"], "Cards": ["Shared.swift"]])) { error in
            XCTAssertTrue("\(error)".contains("Shared.swift"), "\(error)")
        }
    }

    func testAModelACoreSourceNamesIsCore() throws {
        let targets = try plan(
            models: [model("ConfirmationPerson")],
            services: [service("Templates", uses: ["ConfirmationPerson"])],
            handWritten: ["FizzyError.swift": "public enum FizzyError { case x([ConfirmationPerson]) }"])
        XCTAssertEqual(modelHomes(targets)["ConfirmationPerson"], "FizzySDKCore")
    }

    func testACoreSourceNamingAServiceIsRefused() {
        XCTAssertThrowsError(try plan(
            models: [],
            services: [service("Todos", uses: [])],
            handWritten: ["Helper.swift": "func f(_ s: TodosService) {}"])) { error in
            XCTAssertTrue("\(error)".contains("names TodosService"), "\(error)")
        }
    }

    func testAPlacementNamingAMissingSourceIsRefused() {
        XCTAssertThrowsError(try plan(
            models: [], services: [service("Todos", uses: [])],
            serviceHandWritten: ["Todos": ["TodosServiceExtensions.swift"]]))
    }

    func testACompositeDependsOnTheServicesItCalls() throws {
        let targets = try plan(
            models: [model("Todo"), model("Card")],
            services: [service("Todos", uses: ["Todo"]), service("Cards", uses: ["Card"]), service("People", uses: [])],
            handWritten: [
                "FizzyClient.swift": "public final class FizzyClient {}",
                "Summary.swift": "extension TodosService { func s(_ c: Card) { _ = accountClient.people } }",
            ],
            composites: [("FizzySummaries", ["Summary.swift"], [])])
        let composite = try XCTUnwrap(targets.first { $0.name == "FizzySummaries" })
        XCTAssertEqual(composite.dependencies, ["FizzySDKCore", "FizzyCards", "FizzyPeople", "FizzyTodos"])
        let umbrella = try XCTUnwrap(targets.last)
        XCTAssertEqual(umbrella.name, "Fizzy")
        XCTAssertEqual(Set(umbrella.dependencies), Set(targets.dropLast().map(\.name)))
    }

    func testEverySourceIsPlacedExactlyOnce() throws {
        let targets = try plan(
            models: [model("A"), model("B", refs: ["A"])],
            services: [service("Xs", uses: ["B"]), service("Ys", uses: ["A"])])
        let placed = targets.flatMap(\.sources)
        XCTAssertEqual(placed.count, Set(placed).count)
        XCTAssertTrue(placed.contains("FizzyClient.swift"))
        XCTAssertTrue(placed.contains("Generated/Metadata.swift"))
    }

    func testFoundationCollidingSchemasGetSwiftOnlyNames() {
        XCTAssertEqual(swiftTypeName("Notification"), "FizzyNotification", "the rename beats typeAliases' own entry")
        XCTAssertEqual(swiftTypeName("Board"), "Board")
        XCTAssertEqual(swiftTypeName("NotificationCard"), "NotificationCard")
        XCTAssertEqual(schemaToSwiftType(["$ref": "#/components/schemas/Notification"]), "FizzyNotification")
        XCTAssertEqual(getEntityTypeName("Notification", schemas: [:]), "FizzyNotification")
    }

    func testASharedModelsTargetIsNotAProduct() throws {
        // Person is reached by two services, so it lives in a shared target;
        // that target's name follows the API, so it must never be a product.
        let targets = try plan(
            models: [model("Person"), model("Card"), model("Todo")],
            services: [service("Todos", uses: ["Person", "Todo"]), service("Cards", uses: ["Person", "Card"])],
            handWritten: [
                "FizzyClient.swift": "public final class FizzyClient {}",
                "Summary.swift": "extension TodosService { func s(_ c: CardsService) {} }",
            ],
            composites: [("FizzySummaries", ["Summary.swift"], [])])
        let shared = try XCTUnwrap(targets.first { $0.name.hasPrefix(sharedModelsTargetPrefix) })
        XCTAssertEqual(modelHomes(targets)["Person"], shared.name)
        XCTAssertFalse(shared.isProduct)
        let products = targets.filter(\.isProduct).map(\.name)
        XCTAssertEqual(Set(products), ["FizzySDKCore", "FizzyTodos", "FizzyCards", "FizzySummaries", "Fizzy"])

        let block = renderManifestBlock(targets)
        let productsLine = try XCTUnwrap(block.range(of: "let fizzyProducts: [String] = "))
        let productList = String(block[productsLine.upperBound...])
        XCTAssertFalse(productList.contains(sharedModelsTargetPrefix), productList)
        for name in products { XCTAssertTrue(productList.contains("\"\(name)\""), "\(name) missing from \(productList)") }
    }

    func testTheManifestBlockIsReplacedOnlyWhenThereIsExactlyOne() throws {
        let targets = try plan(models: [], services: [service("Todos", uses: [])])
        let block = renderManifestBlock(targets)
        let manifest = "import PackageDescription\n\n\(manifestBlockBegin)\nold\n\(manifestBlockEnd)\nlet package = 1\n"
        let replaced = try replacingManifestBlock(in: manifest, with: block)
        XCTAssertTrue(replaced.hasPrefix("import PackageDescription\n\n\(manifestBlockBegin)"))
        XCTAssertTrue(replaced.hasSuffix("\(manifestBlockEnd)\nlet package = 1\n"))
        XCTAssertFalse(replaced.contains("\nold\n"))
        XCTAssertEqual(try replacingManifestBlock(in: replaced, with: block), replaced, "idempotent")
        XCTAssertThrowsError(try replacingManifestBlock(in: "let package = 1\n", with: block))
        XCTAssertThrowsError(try replacingManifestBlock(in: manifest + manifest, with: block))
    }
}