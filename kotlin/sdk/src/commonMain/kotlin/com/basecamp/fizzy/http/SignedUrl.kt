package com.basecamp.fizzy.http

import io.ktor.client.request.HttpRequestBuilder
import io.ktor.http.URLBuilder
import io.ktor.http.takeFrom

/**
 * Points this request at [signed], its query as the signer wrote it.
 *
 * Ktor keeps a query as a multimap, so it writes a repeated key's values side
 * by side (`x=1&y=2&x=3` goes out as `x=1&x=3&y=2`) and drops an empty
 * parameter, which breaks a signature over the query's own text. Where it
 * would, the query rides at the end of the last path segment instead, which
 * Ktor writes as given.
 */
internal fun HttpRequestBuilder.signedUrl(signed: String) {
    val target = signed.substringBefore('#')
    url.takeFrom(target)
    val query = target.substringAfter('?', "")
    if (query.isEmpty() || url.buildString().substringAfter('?', "") == query) return

    url.takeFrom(URLBuilder(target.substringBefore('?')))
    val segments = url.encodedPathSegments.ifEmpty { listOf("", "") }
    url.encodedPathSegments = segments.dropLast(1) + "${segments.last()}?$query"
}
