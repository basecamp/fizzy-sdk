import Foundation

// MARK: - CLI

func printError(_ message: String) {
    FileHandle.standardError.write(Data(message.utf8))
}

func usage() -> Never {
    printError("""
        Usage: FizzyGenerator [options]
          --openapi <path>    OpenAPI spec (default: ../openapi.json)
          --behavior <path>   Behavior model (default: ../behavior-model.json)
          --output <path>     Output directory (default: Sources/Fizzy/Generated)
          --sources <path>    Library source root the targets are planned over (default:
                              Sources/Fizzy)
          --manifest <path>   Package manifest whose target table to rewrite (repeatable;
                              none by default, so a run into a scratch --output never
                              touches the committed manifest)

        """)
    exit(1)
}

@MainActor
func run() throws {
    let args = CommandLine.arguments
    var openapiPath = "../openapi.json"
    var behaviorPath = "../behavior-model.json"
    var outputDir = "Sources/Fizzy/Generated"
    var manifestPaths: [String] = []
    var sourcesDir: String?

    var i = 1
    while i < args.count {
        switch args[i] {
        case "--openapi":
            i += 1
            guard i < args.count else { usage() }
            openapiPath = args[i]
        case "--behavior":
            i += 1
            guard i < args.count else { usage() }
            behaviorPath = args[i]
        case "--sources":
            i += 1
            guard i < args.count else { usage() }
            sourcesDir = args[i]
        case "--manifest":
            i += 1
            guard i < args.count else { usage() }
            manifestPaths.append(args[i])
        case "--output":
            i += 1
            guard i < args.count else { usage() }
            outputDir = args[i]
        default:
            printError("Unknown argument: \(args[i])\n")
            usage()
        }
        i += 1
    }

    let fm = FileManager.default

    func resolvePath(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        return fm.currentDirectoryPath + "/" + path
    }

    let resolvedOpenAPI = resolvePath(openapiPath)
    let resolvedBehavior = resolvePath(behaviorPath)
    let resolvedOutput = resolvePath(outputDir)

    // MARK: - Load inputs

    guard let openapiData = fm.contents(atPath: resolvedOpenAPI) else {
        printError("Error: OpenAPI file not found: \(resolvedOpenAPI)\n")
        exit(1)
    }

    guard let behaviorData = fm.contents(atPath: resolvedBehavior) else {
        printError("Error: Behavior model not found: \(resolvedBehavior)\n")
        exit(1)
    }

    guard let parsed = try? JSONSerialization.jsonObject(with: openapiData) as? [String: Any] else {
        printError("Error: Failed to parse OpenAPI JSON\n")
        exit(1)
    }

    // openapi.json writes each open enum as anyOf [the known values, any
    // string]; read it back as one enum (OpenEnumCollapse.swift), refusing a
    // malformed wrapper before anything is generated.
    let spec: [String: Any]
    do {
        spec = try collapseOpenEnums(parsed)
    } catch {
        printError("Error: \(error)\n")
        exit(1)
    }

    // A wire date format with no Swift type is refused before any generated
    // file is removed (TypeMapping.swift, wireFormatProblems).
    let formatProblems = wireFormatProblems(document: spec)
    if !formatProblems.isEmpty {
        for problem in formatProblems {
            printError("Error: \(problem)\n")
        }
        exit(1)
    }
    let strictOpenEnums = strictlyOpenEnumComponents(openapiData: openapiData)

    // MARK: - Parse

    let (operations, schemas) = parseAllOperations(spec: spec)
    let retryConfigs = try parseBehaviorModel(data: behaviorData)
    let services = groupOperations(operations, schemas: schemas)
    let (entitySchemaNames, requestSchemaNames) = collectModelSchemas(operations: operations, schemas: schemas)

    print("Parsed \(operations.count) operations into \(services.count) services")
    print("Found \(entitySchemaNames.count) entity schemas, \(requestSchemaNames.count) request schemas")
    print("Loaded \(retryConfigs.count) retry configurations")

    // Page siblings ("Single-page reads" in the README) are named after their
    // walking methods; one that would collide is refused here, before any
    // generated file is removed or rendered.
    let pageProblems = pageSiblingProblems(Array(services.values), schemas: schemas)
    if !pageProblems.isEmpty {
        for problem in pageProblems {
            printError("Error: \(problem)\n")
        }
        exit(1)
    }

    // x-fizzy-no-content-success on an operation whose result cannot be made
    // optional, also refused before any file is removed.
    let noContentProblems = noContentSuccessProblems(operations)
    if !noContentProblems.isEmpty {
        for problem in noContentProblems {
            printError("Error: \(problem)\n")
        }
        exit(1)
    }

    // Open-enum and nested-instant refusals, also before any file is removed.
    var modelProblems: [String] = []
    for schemaName in entitySchemaNames {
        guard let schema = schemas[schemaName] as? [String: Any] else { continue }
        if (schema["type"] as? String) == "string", schema["enum"] != nil {
            if let problem = openEnumRefusal(schemaName: schemaName, schema: schema, strictOpenEnums: strictOpenEnums) {
                modelProblems.append(problem)
            }
        } else {
            modelProblems += nestedInstantRefusals(schemaName: schemaName, schemas: schemas)
        }
    }
    if !modelProblems.isEmpty {
        for problem in modelProblems {
            printError("Error: \(problem)\n")
        }
        exit(1)
    }

    // MARK: - Render everything, then clean, then write

    // NOTHING IS DELETED UNTIL EVERY FILE'S CONTENT EXISTS. Placing files in
    // targets needs every generated source in memory anyway, and any failure
    // after a delete would destroy the committed tree.

    let modelsDir = resolvedOutput + "/Models"
    let servicesDir = resolvedOutput + "/Services"
    let accessorsDir = resolvedOutput + "/Accessors"
    // The library root every target's sources are relative to (Sources/Fizzy).
    // Generated paths are named relative to it as if --output sat at its
    // Generated/, so a drift check emitting elsewhere plans the same table.
    let sourceRoot = FizzyGenerator.sourceRoot(sources: sourcesDir, resolve: resolvePath)
    func relative(_ path: String) -> String { "Generated/" + String(path.dropFirst(resolvedOutput.count + 1)) }

    // type name -> (absolute path, code), before imports are settled.
    var registry = ModelRegistry()
    func addModel(_ typeName: String, schema: String, _ path: String, _ code: String) {
        do {
            try registry.add(typeName, schema: schema, path: path, code: code)
        } catch {
            // Nothing is deleted or written yet.
            printError("Error: \(error)\n")
            exit(1)
        }
    }

    var entityCount = 0
    for schemaName in entitySchemaNames {
        let code = emitEntityModel(schemaName: schemaName, schemas: schemas, strictOpenEnums: strictOpenEnums)
        if code.isEmpty { continue }
        let typeName = swiftTypeName(schemaName)
        addModel(typeName, schema: schemaName, modelsDir + "/\(typeName).swift", code)
        entityCount += 1
    }
    print("Generated \(entityCount) entity models")

    var requestCount = 0
    for schemaName in requestSchemaNames {
        let code = emitRequestModel(schemaName: schemaName, schemas: schemas)
        if code.isEmpty { continue }
        var typeName = schemaName
        if typeName.hasSuffix("Content") {
            typeName = String(typeName.dropLast("Content".count))
        }
        if !typeName.hasSuffix("Request") && !typeName.hasSuffix("Payload") {
            typeName += "Request"
        }
        addModel(typeName, schema: schemaName, modelsDir + "/\(typeName).swift", code)
        requestCount += 1
    }
    print("Generated \(requestCount) request models")

    var serviceSources: [String: (service: (path: String, code: String), accessor: (path: String, code: String))] = [:]
    for (name, service) in services.sorted(by: { $0.key < $1.key }) {
        serviceSources[name] = (
            (servicesDir + "/\(service.className).swift", emitService(service, schemas: schemas)),
            (accessorsDir + "/\(name)Accessors.swift",
             emitServiceAccessors(serviceName: name, className: service.className)))
        print("Generated \(service.className) (\(service.operations.count) operations)")
    }

    let metadataPath = resolvedOutput + "/Metadata.swift"
    let queryStringPath = resolvedOutput + "/QueryString.swift"
    let exportsPath = resolvedOutput + "/Exports.swift"
    let queryStringHelper = """
    // @generated from OpenAPI spec \u{2014} do not edit directly
    import Foundation

    /// Builds a URL query string from an array of URLQueryItem.
    package func queryString(_ items: [URLQueryItem]) -> String {
        guard !items.isEmpty else { return "" }
        var components = URLComponents()
        components.queryItems = items
        return "?" + (components.query ?? "")
    }
    """

    // MARK: - Place every source in a target

    let handWritten = try handWrittenSources(root: sourceRoot, output: resolvedOutput)

    let targets: [PlannedTarget]
    do {
        targets = try planTargets(
            models: registry.models.mapValues { (relative($0.path), $0.code) },
            services: serviceSources.mapValues { ((relative($0.service.path), $0.service.code),
                                                  (relative($0.accessor.path), $0.accessor.code)) },
            handWritten: handWritten,
            generatedCore: [relative(metadataPath), relative(queryStringPath)],
            exports: relative(exportsPath))
    } catch {
        printError("Error: \(error)\n")
        exit(1)
    }
    let homes = modelHomes(targets)
    let dependencies = Dictionary(uniqueKeysWithValues: targets.map { ($0.name, $0.dependencies) })

    // path -> content. A file outside core imports every target its own
    // target depends on.
    var rendered: [(path: String, code: String)] = []
    for (typeName, model) in registry.models.sorted(by: { $0.key < $1.key }) {
        let home = homes[typeName]!
        rendered.append((model.path, home == coreTargetName ? model.code : importingCore(model.code, modules: dependencies[home]!)))
    }
    for (name, source) in serviceSources.sorted(by: { $0.key < $1.key }) {
        let imports = dependencies[serviceTargetName(name)]!
        rendered.append((source.service.path, importingCore(source.service.code, modules: imports)))
        rendered.append((source.accessor.path, emitServiceAccessors(
            serviceName: name, className: services[name]!.className, reexports: imports)))
    }
    // README "Idempotency keys": the probe sends GetMyIdentity as generated,
    // a GET with no path parameter on the client's base URL, or nothing at all.
    guard let probeService = services.values.first(where: { $0.operations.contains { $0.operationId == idempotencyProbeOperationId } }),
          let probeOp = probeService.operations.first(where: { $0.operationId == idempotencyProbeOperationId }),
          probeOp.httpMethod.uppercased() == "GET", probeOp.pathParams.isEmpty
    else {
        printError("Error: \(idempotencyProbeOperationId) must be a generated GET with no path parameter: the idempotency-support probe sends it\n")
        exit(1)
    }
    rendered.append((metadataPath, emitMetadata(
        configs: retryConfigs, probe: ProbeRequest(serviceName: probeService.name, op: probeOp))))
    rendered.append((queryStringPath, queryStringHelper))
    rendered.append((exportsPath, emitUmbrellaExports(targets)))
    let sharedCount = targets.filter { $0.name.hasPrefix(sharedModelsTargetPrefix) }.count
    print("Placed \(registry.models.count) models: \(homes.values.filter { $0 == coreTargetName }.count) in \(coreTargetName), \(homes.values.filter { $0.hasPrefix(sharedModelsTargetPrefix) }.count) in \(sharedCount) shared-models targets, the rest in \(targets.count - 2 - sharedCount) service and composite targets")

    let block = renderManifestBlock(targets)
    var manifests: [(path: String, code: String)] = []
    for manifest in manifestPaths.map(resolvePath) {
        do {
            let current = try String(contentsOfFile: manifest, encoding: .utf8)
            manifests.append((manifest, try replacingManifestBlock(in: current, with: block)))
        } catch {
            printError("Error: \(manifest): \(error)\n")
            exit(1)
        }
    }

    // Everything is rendered. ONLY NOW is anything destroyed.
    for dir in [modelsDir, servicesDir, accessorsDir] where fm.fileExists(atPath: dir) {
        try fm.removeItem(atPath: dir)
    }
    // Retired by the per-target accessors.
    for retired in ["AccountClient+Services.swift", "FizzyClient+Services.swift"] {
        let path = resolvedOutput + "/" + retired
        if fm.fileExists(atPath: path) { try fm.removeItem(atPath: path) }
    }
    for dir in [modelsDir, servicesDir, accessorsDir] {
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    for (path, code) in rendered + manifests {
        try code.write(toFile: path, atomically: true, encoding: .utf8)
    }

    // MARK: - Summary

    let totalOps = services.values.reduce(0) { $0 + $1.operations.count }
    print("\nGenerated \(services.count) services with \(totalOps) operations total")
    print("Output directory: \(resolvedOutput)")
}

try run()
