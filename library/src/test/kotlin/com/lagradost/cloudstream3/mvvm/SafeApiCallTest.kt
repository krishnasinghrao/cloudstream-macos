package com.lagradost.cloudstream3.mvvm

import com.lagradost.cloudstream3.amap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.test.fail

/**
 * `safeApiCall` keeps upstream's contract: a timeout inside the call is a
 * `Resource.Failure`, not a cancellation of the caller (LIB-03). Cancelling the
 * caller still cancels it.
 */
class SafeApiCallTest {

    @Test
    fun aTimeoutInsideOneBranchDoesNotCancelTheOthers(): Unit = runBlocking {
        val results = listOf(1, 2, 3).amap { i ->
            safeApiCall {
                if (i == 2) withTimeout(50) { delay(10_000) }
                i
            }
        }

        assertEquals(Resource.Success(1), results[0])
        assertIs<Resource.Failure>(results[1])
        assertEquals(Resource.Success(3), results[2])
    }

    @Test
    fun cancellingTheCallerStillCancelsTheCall(): Unit = runBlocking {
        val started = CompletableDeferred<Unit>()
        var returned: Resource<Unit>? = null
        var afterCall = false

        val job = launch(Dispatchers.Default) {
            returned = safeApiCall {
                started.complete(Unit)
                awaitCancellation()
            }
            afterCall = true
        }
        started.await()
        job.cancelAndJoin()

        assertTrue(job.isCancelled)
        assertNull(returned)
        assertEquals(false, afterCall)
    }

    @Test
    fun aTimeoutIsAFailureResource(): Unit = runBlocking {
        val timeout = try {
            withTimeout(1) { delay(1_000) }
            fail("withTimeout should have thrown")
        } catch (e: TimeoutCancellationException) {
            e
        }

        assertIs<Resource.Failure>(throwAbleToResource<Unit>(timeout))
        assertIs<Resource.Failure>(throwAbleToResource<Unit>(CancellationException("stopped")))
        assertIs<Resource.Failure>(Resource.fromResult(Result.failure<Unit>(timeout)))
    }
}
