package com.basecamp.fizzy

/**
 * Percent-encodes a value as one path segment: everything but RFC 3986's
 * unreserved characters, as UTF-8.
 */
internal fun encodePathSegment(value: String): String {
    val out = StringBuilder()
    for (byte in value.encodeToByteArray()) {
        val b = byte.toInt() and 0xFF
        val c = b.toChar()
        if (c in 'A'..'Z' || c in 'a'..'z' || c in '0'..'9' || c == '-' || c == '.' || c == '_' || c == '~') {
            out.append(c)
        } else {
            out.append('%')
            out.append(HEX[b shr 4])
            out.append(HEX[b and 0x0F])
        }
    }
    return out.toString()
}

private const val HEX = "0123456789ABCDEF"

/**
 * Whether a value can be one path segment at all. An empty value collapses
 * its segment, and "." and ".." are dot segments a server or proxy resolves
 * against the rest of the path; escaping can keep neither inside one segment.
 * Every Fizzy SDK refuses the same three. A string with a lone surrogate is
 * refused too, as TypeScript refuses it.
 */
internal fun isPathSegmentValue(value: String): Boolean =
    value.isNotEmpty() && value != "." && value != ".." && isWellFormed(value)

/**
 * Whether a string is well-formed UTF-16: every surrogate paired. A lone one
 * has no UTF-8 spelling, and encoding would silently replace it with "?",
 * sending a different ID.
 */
private fun isWellFormed(value: String): Boolean {
    var i = 0
    while (i < value.length) {
        val c = value[i]
        if (c.isHighSurrogate()) {
            if (i + 1 >= value.length || !value[i + 1].isLowSurrogate()) return false
            i += 2
        } else if (c.isLowSurrogate()) {
            return false
        } else {
            i += 1
        }
    }
    return true
}

/**
 * One path parameter of a generated operation, escaped as exactly one path
 * segment, so a value carrying "/", "?", "#", "%" or a space stays inside its
 * own segment instead of changing the request target.
 *
 * @throws FizzyException.Usage for an empty, "." or ".." value, or one with a lone
 *   surrogate, before anything is sent
 */
internal fun escapePathParam(value: Any): String {
    val text = value.toString()
    if (!isPathSegmentValue(text)) {
        throw FizzyException.Usage(
            "\"$text\" is not a path parameter value",
            hint = "A path parameter must be one non-empty path segment other than \".\" or \"..\", in well-formed Unicode.",
        )
    }
    return encodePathSegment(text)
}
