package com.basecamp.fizzy.generator

/**
 * Names and collision checks for the page sibling every link-paginated
 * operation gets (README, "Single-page reads"): the walking method's name with
 * `Page` appended, and `<OperationId>PageOptions` for its optional query
 * parameters.
 */
object PageSiblings {

    /** True for an operation whose walk is generated, so it gets a page sibling too. */
    fun hasSibling(op: ParsedOperation): Boolean = op.hasPagination && op.returnsArray

    /** The page sibling's method name: the walking method's, with `Page` appended. */
    fun methodName(op: ParsedOperation): String = "${op.methodName}Page"

    /** The page sibling's options class, or null when the operation has no optional query parameter. */
    fun optionsClassName(op: ParsedOperation): String? =
        if (op.queryParams.any { !it.required }) "${op.operationId}PageOptions" else null

    /** The class name a generated method's ordinary options take, or null when it takes none of its own. */
    fun ordinaryOptionsClassName(op: ParsedOperation): String? =
        if (op.queryParams.any { !it.required }) "${op.operationId}Options" else null

    /**
     * Refuses a service in which a page sibling's method name is already taken
     * by any other method of the service: an ordinary method, or another
     * operation's sibling. The whole service is checked before anything is
     * emitted, so the order operations appear in cannot hide a clash. Kotlin
     * would accept most such pairs as overloads, and a caller asking for one
     * page could then resolve to an unrelated operation, so the generator
     * stops instead.
     */
    fun checkMethodNames(service: ServiceDefinition) {
        val ordinary = service.operations.associateBy { it.methodName }
        val siblings = mutableMapOf<String, ParsedOperation>()
        for (op in service.operations.filter { hasSibling(it) }) {
            val name = methodName(op)
            val clash = ordinary[name]
            require(clash == null) {
                "${service.name}: page sibling $name() of ${op.operationId} collides with the method of ${clash!!.operationId}"
            }
            val siblingClash = siblings.put(name, op)
            require(siblingClash == null) {
                "${service.name}: page sibling $name() of ${op.operationId} collides with the page sibling of ${siblingClash!!.operationId}"
            }
        }
    }

    /**
     * Refuses a set of services in which a page options class name is already
     * taken by any other generated class in Types.kt: an ordinary options or
     * body class of ANY service, or another page options class. Both sets are
     * built in full before comparing, so it does not matter which service or
     * operation would have been emitted first. A model named `Page` is refused
     * too: generated services import both `com.basecamp.fizzy.*` and the
     * models package, and the two would be ambiguous.
     */
    fun checkClassNames(services: Collection<ServiceDefinition>, modelNames: Collection<String> = emptyList()) {
        val ops = services.flatMap { it.operations }
        val taken = mutableMapOf<String, String>()
        for (op in ops) {
            ordinaryOptionsClassName(op)?.let { taken.putIfAbsent(it, op.operationId) }
            taken.putIfAbsent("${op.operationId}Body", op.operationId)
        }
        val pageClasses = mutableMapOf<String, String>()
        for (op in ops.filter { hasSibling(it) }) {
            val cls = optionsClassName(op) ?: continue
            val clash = taken[cls]
            require(clash == null) {
                "${op.operationId}: page options class $cls collides with a generated class of $clash"
            }
            val pageClash = pageClasses.put(cls, op.operationId)
            require(pageClash == null || pageClash == op.operationId) {
                "${op.operationId}: page options class $cls collides with the page options class of $pageClash"
            }
        }
        require("Page" !in modelNames) {
            "a generated model named Page collides with com.basecamp.fizzy.Page, which every page sibling returns"
        }
    }
}
