package com.basecamp.fizzy

import kotlin.test.Test
import kotlin.test.assertEquals

/**
 * FizzyException.Auth had a primary constructor whose parameters all had
 * defaults, which gave Java callers a public no-argument constructor. Kotlin
 * source compiles `Auth()` through the defaults either way, so only a
 * reflective lookup pins the JVM signature.
 */
class AuthConstructorJvmTest {
    @Test
    fun authKeepsItsPublicNoArgumentConstructorOnTheJvm() {
        val e = FizzyException.Auth::class.java.getConstructor().newInstance()
        assertEquals("Authentication required", e.message)
        assertEquals(401, e.httpStatus)
    }
}
