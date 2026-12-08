package com.basecamp.fizzy

import io.ktor.http.Url

/*
 * URL resolution (spec/url-resolution.md), ported from Go's
 * go/pkg/fizzy/resolve.go.
 *
 * [AccountClient.resolveUrl] answers one question about a Fizzy URL from
 * outside the program (a pasted card link, a notification's target, a url in a
 * response): which modeled read does it address? It is offline and never
 * guesses. The paths it knows come from the generated route table
 * (ResourceRoutes.kt, emitted by scripts/generate-resource-routes from the
 * spec's @fizzyResourceRoute traits); this file is only the matching
 * algorithm. It sends nothing, reads nothing and calls no hook.
 *
 * The URL is read as written, never through Ktor's parser (step 1): a parser
 * repairs and decodes, and the resolver must refuse what it cannot read
 * exactly.
 */

/**
 * What a URL turned out to be (spec/url-resolution.md "Result"). Every outcome
 * is a value; only a malformed `origins` entry throws.
 *
 * ```kotlin
 * when (val r = account.resolveUrl(url)) {
 *     is ResolvedUrl.Resource -> when (r.kind) {
 *         ResourceKind.Card -> account.cards.get(r.integer("cardNumber")!!)
 *         else -> openInWebView(url)
 *     }
 *     is ResolvedUrl.OtherAccount -> route(r.accountId, url)
 *     is ResolvedUrl.Unrecognized -> openInWebView(url)
 *     ResolvedUrl.Foreign -> openExternally(url)
 *     ResolvedUrl.Invalid -> Unit
 * }
 * ```
 */
sealed interface ResolvedUrl {

    /**
     * The URL addresses a modeled read. This is the address the URL spells,
     * not a promise that the record exists: the read finds out.
     *
     * @property kind the resource, which names the read ([ResourceKind.operation]).
     * @property accountId the account, in decimal with no leading zeros, as
     *   Fizzy writes its slug.
     * @property params the operation's path labels other than `accountId`, in
     *   the operation's order, named as the generated method names them.
     * @property anchor the comment a card page was opened scrolled to
     *   (`#comment_<id>`): an unverified comment id, which
     *   `account.comments.get(cardNumber, anchor)` reads. Null when the URL has
     *   none.
     */
    data class Resource(
        val kind: ResourceKind,
        val accountId: String,
        val params: List<ResourceParam>,
        val anchor: String?,
    ) : ResolvedUrl {
        /** The id of the generated operation that reads [kind], e.g. `GetCard`. */
        val operation: String get() = kind.operation

        /** The integer label [name] (`cardNumber`), or null when the read takes no such label. */
        fun integer(name: String): Long? =
            params.firstNotNullOfOrNull { (it as? ResourceParam.Integer)?.takeIf { p -> p.name == name }?.value }

        /** The id label [name] (`boardId`), or null when the read takes no such label. */
        fun id(name: String): String? =
            params.firstNotNullOfOrNull { (it as? ResourceParam.Id)?.takeIf { p -> p.name == name }?.value }
    }

    /** An address in another account: hand it to the client for [accountId]. */
    data class OtherAccount(val accountId: String) : ResolvedUrl

    /**
     * This client's Fizzy, but no modeled read (a collection page, an `edit`
     * page, the account root): open it in a web view. [accountId] is set when
     * the path named this client's account.
     */
    data class Unrecognized(val accountId: String?) : ResolvedUrl

    /** Not one of this client's Fizzy origins. */
    data object Foreign : ResolvedUrl

    /** Not a URL the resolver will read. */
    data object Invalid : ResolvedUrl
}

/** One label of a [ResolvedUrl.Resource], typed as the generated service method takes it. */
sealed interface ResourceParam {
    /** The label's name, as the generated method's parameter (`cardNumber`). */
    val name: String

    /** An integer label: a card number (`cards.get(cardNumber: Long)`). */
    data class Integer(override val name: String, val value: Long) : ResourceParam

    /** A Fizzy id: 25 characters of `[0-9a-z]`. */
    data class Id(override val name: String, val value: String) : ResourceParam
}

/** A path label of a route: a Fizzy id, or an integer from 1 to [max]. */
internal class ResourceLabel(val name: String, val id: Boolean = false, val max: Long = 0)

internal class ResourceRoute(val kind: ResourceKind, val labels: List<ResourceLabel>, val paths: List<String>) {
    val patterns: List<List<String>> = paths.map { it.split('/') }
    val byName: Map<String, ResourceLabel> = labels.associateBy { it.name }
}

/**
 * The length of every id Fizzy writes: a UUID in base 36, padded to 25
 * (lib/rails_ext/active_record_uuid_type.rb BASE36_LENGTH).
 */
private const val FIZZY_ID_LENGTH = 25

/** resolveUrl: [AccountClient.resolveUrl]'s body. */
internal fun resolveFizzyUrl(url: String, origins: List<String>, baseUrl: String, accountId: String): ResolvedUrl =
    resolveRaw(url, acceptedOrigins(baseUrl, origins), accountId)

/** acceptedOrigins: the base URL's origin, its origin family, and the caller's origins, each validated. */
internal fun acceptedOrigins(baseUrl: String, extra: List<String>): Set<String> {
    val accepted = HashSet<String>()
    // The base URL as the client sends to it, read by Ktor like every request.
    val base = runCatching { Url(baseUrl) }.getOrNull()?.takeIf { it.host.isNotEmpty() }
    if (base != null) {
        val origin = originKey(base.protocol.name, base.host, base.port.toString())
        accepted += origin
        for (family in resourceOriginFamilies) {
            val members = family.mapNotNull { m -> splitAuthority(m)?.let { originKey(it.scheme, it.host, it.port) } }
            if (origin in members) accepted += members
        }
    }
    for (raw in extra) {
        val parts = splitAuthority(raw)
        if (parts == null || (parts.rest != "" && parts.rest != "/") || hasForbiddenChar(raw)) {
            throw FizzyException.Usage("resolver origin refused: it is not a scheme and authority with no path")
        }
        if (parts.scheme != "https" && !isLocalhost("${parts.scheme}://${parts.host.lowercase()}")) {
            throw FizzyException.Usage("resolver origin refused: plain http is allowed only for localhost")
        }
        accepted += originKey(parts.scheme, parts.host, parts.port)
    }
    return accepted
}

/** An origin with its scheme and host lowercased and its port always written. */
private fun originKey(scheme: String, host: String, port: String): String {
    val s = scheme.lowercase()
    val p = if (port.isEmpty()) (if (s == "https") "443" else "80") else port.trimStart('0').ifEmpty { "0" }
    return "$s://${host.lowercase()}:$p"
}

/** A character at or below U+0020, U+007F or above (non-ASCII), or a backslash (step 1a). */
private fun hasForbiddenChar(s: String): Boolean = s.any { it <= ' ' || it >= '\u007f' || it == '\\' }

private class Authority(val scheme: String, val host: String, val port: String, val rest: String)

/**
 * Step 1b: the scheme (lowercased), host and optional port of a string as
 * written, and what follows the authority.
 */
private fun splitAuthority(s: String): Authority? {
    val scheme: String
    var rest: String
    when {
        s.startsWith("https://", ignoreCase = true) -> { scheme = "https"; rest = s.substring(8) }
        s.startsWith("http://", ignoreCase = true) -> { scheme = "http"; rest = s.substring(7) }
        else -> return null
    }
    val cut = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }
    val authority: String
    if (cut >= 0) {
        authority = rest.substring(0, cut)
        rest = rest.substring(cut)
    } else {
        authority = rest
        rest = ""
    }
    var host = authority
    var port = ""
    val colon = authority.indexOf(':')
    if (colon >= 0) {
        host = authority.substring(0, colon)
        port = authority.substring(colon + 1)
        if (!validPort(port)) return null
    }
    if (!validHost(host)) return null
    return Authority(scheme, host, port, rest)
}

private fun allDigits(s: String): Boolean = s.isNotEmpty() && s.all { it in '0'..'9' }

private fun isHex(c: Char): Boolean = c in '0'..'9' || c in 'a'..'f' || c in 'A'..'F'

private fun validPort(p: String): Boolean = p.length in 1..5 && allDigits(p) && p.toInt() in 1..65535

private fun validHost(h: String): Boolean =
    h.isNotEmpty() && h.split('.').all { label ->
        label.isNotEmpty() && label.first() != '-' && label.last() != '-' &&
            label.all { it in 'a'..'z' || it in 'A'..'Z' || it in '0'..'9' || it == '-' }
    }

/** resolveUrl, steps 1 to 8. */
internal fun resolveRaw(raw: String, accepted: Set<String>, accountId: String): ResolvedUrl {
    // Step 1.
    if (hasForbiddenChar(raw)) return ResolvedUrl.Invalid
    val parts = splitAuthority(raw) ?: return ResolvedUrl.Invalid
    var path = parts.rest
    var fragment = ""
    path.indexOf('#').takeIf { it >= 0 }?.let { fragment = path.substring(it + 1); path = path.substring(0, it) }
    path.indexOf('?').takeIf { it >= 0 }?.let { path = path.substring(0, it) }
    for (i in path.indices) {
        if (path[i] == '%' && (i + 2 >= path.length || !isHex(path[i + 1]) || !isHex(path[i + 2]))) {
            return ResolvedUrl.Invalid
        }
    }

    // Step 2.
    if (originKey(parts.scheme, parts.host, parts.port) !in accepted) return ResolvedUrl.Foreign

    // Step 3.
    if (path == "" || path == "/") return ResolvedUrl.Unrecognized(null)
    path = path.removeSuffix("/")
    val segments = path.substring(1).split('/')
    for (seg in segments) {
        val lower = seg.lowercase()
        val dots = lower.replace("%2e", ".")
        if (seg.isEmpty() || dots == "." || dots == ".." || "%2f" in lower || "%5c" in lower) {
            return ResolvedUrl.Invalid
        }
    }

    // Step 4: Fizzy's AccountSlug reads any digit run and writes it with to_s.
    // The slug is compared as decimal digits, never parsed: it may be longer
    // than any integer type holds.
    val slug = segments[0]
    if (!allDigits(slug)) return ResolvedUrl.Unrecognized(null)
    val account = slug.trimStart('0')
    if (account.isEmpty()) return ResolvedUrl.Unrecognized(null)
    if (!allDigits(accountId) || account != accountId.trimStart('0')) return ResolvedUrl.OtherAccount(account)

    // Step 5.
    var rest = segments.subList(1, segments.size)
    if (rest.isNotEmpty() && rest.last().endsWith(".json")) rest = rest.dropLast(1) + rest.last().removeSuffix(".json")

    // Step 6.
    for (route in resourceRoutes) {
        for (pattern in route.patterns) {
            val values = matchResourcePath(pattern, rest, route) ?: continue
            val params = route.labels.map { values.getValue(it.name) }
            // Step 7.
            val anchor = fragment.takeIf { it.startsWith("comment_") }?.removePrefix("comment_")?.takeIf(::isFizzyId)
            return ResolvedUrl.Resource(route.kind, account, params, anchor)
        }
    }
    return ResolvedUrl.Unrecognized(account)
}

/** Matches [segments] against one table path (step 6), returning each label's value by name. */
private fun matchResourcePath(pattern: List<String>, segments: List<String>, route: ResourceRoute): Map<String, ResourceParam>? {
    if (pattern.size != segments.size) return null
    val values = HashMap<String, ResourceParam>()
    for ((i, part) in pattern.withIndex()) {
        val seg = segments[i]
        if (!part.startsWith("{")) {
            if (part != seg) return null
            continue
        }
        val label = route.byName.getValue(part.substring(1, part.length - 1))
        values[label.name] = if (label.id) {
            if (!isFizzyId(seg)) return null
            ResourceParam.Id(label.name, seg)
        } else {
            ResourceParam.Integer(label.name, parseResolvedInt(seg, label.max) ?: return null)
        }
    }
    return values
}

/** An integer label: ASCII digits, no leading zero, 1 to [max]. */
private fun parseResolvedInt(s: String, max: Long): Long? {
    if (s.isEmpty() || s.length > 19 || s[0] == '0' || !allDigits(s)) return null
    return s.toLongOrNull()?.takeIf { it <= max }
}

/** An id label: exactly 25 characters of [0-9a-z]. */
private fun isFizzyId(s: String): Boolean = s.length == FIZZY_ID_LENGTH && s.all { it in '0'..'9' || it in 'a'..'z' }
