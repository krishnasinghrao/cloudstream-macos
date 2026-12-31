package com.lagradost.macos

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * One load shared by all who ask for the same thing while it runs. It runs in
 * [scope], outside any one caller, and the last caller to leave stops it.
 */
internal class Flights<T>(private val scope: CoroutineScope) {
    private class Flight<T> {
        val result = CompletableDeferred<T>()
        var job: Job? = null
        var waiting = 0
    }

    private val flights = HashMap<String, Flight<T>>()

    suspend fun join(key: String, load: suspend () -> T): T {
        val flight = synchronized(flights) {
            val flight = flights[key]?.takeIf { !it.result.isCompleted } ?: Flight<T>().also { flight ->
                flights[key] = flight
                flight.job = scope.launch {
                    val outcome = runCatching { load() }
                    // Leave the table before answering: a caller that has its
                    // answer and asks again must start a new load, never join
                    // this finished one (a failure would be served again).
                    synchronized(flights) { flights.remove(key, flight) }
                    outcome.fold({ flight.result.complete(it) }, { flight.result.completeExceptionally(it) })
                }
            }
            flight.waiting += 1
            flight
        }
        try {
            return flight.result.await()
        } finally {
            val abandoned = synchronized(flights) {
                flight.waiting -= 1
                if (flight.waiting == 0 && !flight.result.isCompleted) {
                    flights.remove(key, flight)
                    flight.job
                } else null
            }
            // The last caller leaves once the load has stopped, as when it ran the load itself.
            abandoned?.let { withContext(NonCancellable) { it.cancelAndJoin() } }
        }
    }

    /** Callers already waiting keep their answer; a new request starts its own load. */
    fun forget(matches: (String) -> Boolean) {
        synchronized(flights) { flights.keys.removeAll(matches) }
    }
}
