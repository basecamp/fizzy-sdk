package com.basecamp.fizzy

import kotlin.io.encoding.Base64

/**
 * An MD5 fed a chunk at a time, for the `Content-MD5` (RFC 1864) of a direct
 * upload: Active Storage takes it as `blob.checksum` at create, and the storage
 * PUT sends it. A file can be too large to hold, so it is hashed as it is read.
 * MD5 here names the bytes the storage service keeps; it protects nothing.
 *
 * One instance hashes one input: [digest] ends it.
 */
internal interface Md5Digest {
    fun update(bytes: ByteArray, offset: Int = 0, count: Int = bytes.size - offset)

    /** The 16-byte digest of everything fed. */
    fun digest(): ByteArray
}

/**
 * The platform's MD5: `MessageDigest` on the JVM and Android, the only targets
 * this SDK builds. basecamp-sdk carries an RFC 1321 fallback in commonMain for
 * a target without one; there is no such target here, so there is no fallback
 * to keep tested. A native target added later supplies its platform digest, or
 * ports that fallback with its vectors test.
 */
internal expect fun platformMd5(): Md5Digest

/** RFC 1864's form of an MD5: the standard base64, padded, of its 16 bytes. */
internal fun base64Md5(digest: ByteArray): String = Base64.encode(digest)

/** The `Content-MD5` of [bytes]. */
internal fun contentMD5(bytes: ByteArray): String =
    base64Md5(platformMd5().apply { update(bytes, 0, bytes.size) }.digest())
