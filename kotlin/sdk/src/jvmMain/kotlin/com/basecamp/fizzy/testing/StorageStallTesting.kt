package com.basecamp.fizzy.testing

import com.basecamp.fizzy.FizzyClient
import com.basecamp.fizzy.StorageBounds
import kotlin.time.Duration

/**
 * Marks the test-only seam that shortens the upload storage hop's stall bound.
 * Opting in is an error to skip: the bound is a constant (two minutes,
 * README "Uploads"), not configuration, and this exists only so the
 * conformance runner can hold a PUT open past it without waiting minutes.
 */
@RequiresOptIn(
    message = "Test-only: shortens the upload storage hop's stall bound, which is a constant, not configuration.",
    level = RequiresOptIn.Level.ERROR,
)
@Retention(AnnotationRetention.BINARY)
@Target(AnnotationTarget.FUNCTION)
annotation class StorageStallTestingApi

/**
 * Shortens [client]'s storage stall bound to [timeout], for the conformance
 * runner's storageStallTimeoutMs. Only the stall bound: the dial and the
 * connect budget keep their constants.
 */
@StorageStallTestingApi
fun setStorageStallTimeoutForConformance(client: FizzyClient, timeout: Duration) {
    require(timeout.isPositive()) { "The stall bound must be positive (got $timeout)" }
    client.storageBounds = StorageBounds(stall = timeout, connectBudget = client.storageBounds.connectBudget)
}
