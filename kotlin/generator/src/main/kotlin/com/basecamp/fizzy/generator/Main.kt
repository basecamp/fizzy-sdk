package com.basecamp.fizzy.generator

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.File

/**
 * Kotlin SDK code generator for Fizzy.
 *
 * Reads openapi.json + behavior-model.json and generates:
 * - Model data classes (generated/models/)
 * - Service classes (generated/services/)
 * - Service types (body/options classes)
 * - Metadata.kt (per-operation retry config)
 * - ServiceAccessors.kt (AccountClient extension properties)
 *
 * Usage:
 *   ./gradlew :generator:run --args="--openapi ../openapi.json --behavior ../behavior-model.json --output sdk/src/commonMain/kotlin/com/basecamp/fizzy/generated"
 */
fun main(args: Array<String>) {
    var openapiPath = "../openapi.json"
    var behaviorPath = "../behavior-model.json"
    var outputDir = "sdk/src/commonMain/kotlin/com/basecamp/fizzy/generated"

    var i = 0
    while (i < args.size) {
        when (args[i]) {
            "--openapi" -> openapiPath = args[++i]
            "--behavior" -> behaviorPath = args[++i]
            "--output" -> outputDir = args[++i]
        }
        i++
    }

    val openapiFile = File(openapiPath)
    require(openapiFile.exists()) { "OpenAPI file not found: ${openapiFile.absolutePath}" }

    val behaviorFile = File(behaviorPath)
    require(behaviorFile.exists()) { "Behavior model file not found: ${behaviorFile.absolutePath}" }

    val json = Json { ignoreUnknownKeys = true }
    // openapi.json writes each open enum as anyOf [{type, enum}, {type}]; this
    // generator reads it back as one enum (conformance/open-enum-collapse.json).
    val document = json.parseToJsonElement(openapiFile.readText()) as JsonObject
    // A date or date-or-instant anywhere in the document has no Kotlin mapping
    // yet; refuse it before anything is parsed or any output is cleaned.
    val formatProblems = wireFormatProblems(document)
    require(formatProblems.isEmpty()) { formatProblems.joinToString("\n") }
    val spec = collapseOpenEnums(document)
    val behaviorModel = json.parseToJsonElement(behaviorFile.readText()) as JsonObject

    // Parse, and refuse colliding page siblings before anything on disk is
    // touched, so a refused run leaves the previous output in place.
    val api = OpenApiParser(spec)
    val parser = OperationParser(api)
    val services = parser.groupOperations()
    for (service in services.values) PageSiblings.checkMethodNames(service)
    // Every operation with a body returns a model, never JsonElement.
    val allOperations = services.values.flatMap { it.operations }
    val serviceEmitter = ServiceEmitter(api)
    allOperations.forEach(serviceEmitter::checkTypedResponse)
    // Every model and open enum is rendered here too, so a malformed or
    // colliding one is refused before the output directories are cleaned.
    val modelEmitter = ModelEmitter(api)
    val renderedModels = modelSchemas(api, allOperations)
        .mapNotNull { (schemaName, typeName) -> modelEmitter.generateModel(schemaName, typeName)?.let { typeName to it } }
    val enumEmitter = EnumEmitter(api)
    val openEnums = api.openEnumSchemas()
    val renderedEnums = openEnums.map { (name, values) -> name to enumEmitter.generateEnum(name, values) }
    val modelNames = renderedModels.map { it.first } + openEnums.map { it.first }
    PageSiblings.checkClassNames(services.values, modelNames)
    checkModelClassNames(services.values, modelNames.toSet())

    val outputBase = File(outputDir)
    val modelsDir = File(outputBase, "models")
    val servicesDir = File(outputBase, "services")

    modelsDir.mkdirs()
    servicesDir.mkdirs()

    // Clean generated directories before writing to remove stale files
    modelsDir.listFiles { f -> f.extension == "kt" }?.forEach { it.delete() }
    servicesDir.listFiles { f -> f.extension == "kt" }?.forEach { it.delete() }
    File(outputBase, "Metadata.kt").delete()
    File(outputBase, "ServiceAccessors.kt").delete()

    // 1. Models: every response model and every model those reach
    for ((typeName, code) in renderedModels) {
        File(modelsDir, "$typeName.kt").writeText(code)
        println("  model: $typeName.kt")
    }
    println("Generated ${renderedModels.size} models")

    // Open enums: one final class per x-fizzy-open-enum component.
    for ((enumName, code) in renderedEnums) {
        File(modelsDir, "$enumName.kt").writeText(code)
        println("  enum: $enumName.kt")
    }
    println("Generated ${renderedEnums.size} open enums")

    // 2. Generate service classes
    var serviceCount = 0
    var opCount = 0
    for ((_, service) in services) {
        val code = serviceEmitter.generateService(service)
        val fileName = "${service.name.toKebabCase()}.kt"
        File(servicesDir, fileName).writeText(code)
        serviceCount++
        opCount += service.operations.size
        println("  service: $fileName (${service.operations.size} operations)")
    }
    println("Generated $serviceCount services with $opCount operations")

    // 3. Generate body/options types
    val typeEmitter = TypeEmitter()
    val typesCode = typeEmitter.generateTypes(services)
    File(servicesDir, "Types.kt").writeText(typesCode)
    println("  types: Types.kt")

    // 4. Generate Metadata.kt
    val metadataEmitter = MetadataEmitter()
    val configs = metadataEmitter.parse(behaviorModel)
    val metadataCode = metadataEmitter.generate(configs, metadataEmitter.routeLiterals(document))
    File(outputBase, "Metadata.kt").writeText(metadataCode)
    println("  metadata: Metadata.kt (${configs.size} operations)")

    // 5. Generate ServiceAccessors.kt
    val accessorEmitter = ClientAccessorEmitter()
    val accessorCode = accessorEmitter.generate(services)
    File(outputBase, "ServiceAccessors.kt").writeText(accessorCode)
    println("  accessors: ServiceAccessors.kt (${services.size} services)")

    println("\nDone! Generated to: ${outputBase.absolutePath}")
}

/**
 * The models to emit, as schema name -> Kotlin type name: the [TYPE_ALIASES]
 * seeds, every operation's response model (an entity, an array's items, or an
 * inline object envelope typed as itself), then every model those reach. The
 * set Swift's collectModelSchemas collects for responses, so a response Swift
 * types is typed here too.
 */
internal fun modelSchemas(api: OpenApiParser, operations: Collection<ParsedOperation>): Map<String, String> {
    val responseModels = operations
        .mapNotNull { op -> op.responseSchemaRef?.let(api::responseModelSchema) }
        .filter { it !in TYPE_ALIASES }
        .toSortedSet()
    val roots = TYPE_ALIASES.keys + responseModels
    val result = LinkedHashMap<String, String>(TYPE_ALIASES)
    for (name in responseModels) result[name] = api.modelTypeName(name)!!
    for ((schemaName, typeName) in findSupportingModels(api, roots)) result.putIfAbsent(schemaName, typeName)
    return result
}

/**
 * Find the models the roots reach that are not roots themselves: every `$ref`
 * of a property, an array property's items, or an `anyOf` union, followed
 * recursively. The same walk as Swift's collectEntitySchemas.
 */
internal fun findSupportingModels(api: OpenApiParser, roots: Collection<String>): Map<String, String> {
    val result = mutableMapOf<String, String>()
    val known = roots.toMutableSet()

    fun refOf(node: JsonElement?): String? =
        ((node as? JsonObject)?.get("\$ref") as? JsonPrimitive)?.content?.let(api::resolveRef)

    fun scanSchema(schemaName: String) {
        val properties = api.getSchema(schemaName)?.get("properties") as? JsonObject ?: return
        for ((_, propValue) in properties) {
            val propObj = propValue as? JsonObject ?: continue
            val refs = listOfNotNull(refOf(propObj), refOf(propObj["items"])) +
                ((propObj["anyOf"] as? JsonArray)?.mapNotNull(::refOf) ?: emptyList())
            for (refName in refs) {
                if (known.add(refName)) {
                    result[refName] = refName
                    scanSchema(refName)
                }
            }
        }
    }

    for (schemaName in roots) {
        scanSchema(schemaName)
    }

    return result
}

/**
 * Refuses a model whose name is also a class the services package declares
 * (an operation's options, body or page options class, whether or not the
 * operation emits it today). Every service file imports both packages whole,
 * so a shared simple name is ambiguous there and fails to compile far from its
 * cause; refuse it by name instead.
 */
internal fun checkModelClassNames(services: Collection<ServiceDefinition>, modelNames: Set<String>) {
    for (op in services.flatMap { it.operations }.distinctBy { it.operationId }) {
        val names = listOf("${op.operationId}Options", "${op.operationId}Body", "${op.operationId}PageOptions") +
            nestedBodyClasses(op.bodyProperties).map { it.type }
        for (name in names) {
            require(name !in modelNames) { "model $name collides with a services-package class of ${op.operationId}" }
        }
    }
}
