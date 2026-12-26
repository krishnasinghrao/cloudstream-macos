package android.net

import android.os.Handler
import android.os.Looper

/** Android's network objects, as far as extensions use them. */
open class Network internal constructor()

open class LinkProperties internal constructor() {
    open fun isPrivateDnsActive(): Boolean = false
    open fun getPrivateDnsServerName(): String? = null
}

/** What the Mac's connection offers: the internet, over what Android calls Wi-Fi. */
open class NetworkCapabilities internal constructor() {
    open fun hasTransport(transportType: Int): Boolean = transportType == TRANSPORT_WIFI
    open fun hasCapability(capability: Int): Boolean = capability in CAPABILITIES

    companion object {
        const val TRANSPORT_WIFI: Int = 1
        /** NOT_METERED, INTERNET, NOT_RESTRICTED, TRUSTED, NOT_VPN, VALIDATED, NOT_ROAMING, FOREGROUND, NOT_CONGESTED, NOT_SUSPENDED. */
        private val CAPABILITIES = setOf(11, 12, 13, 14, 15, 16, 18, 19, 20, 21)
    }
}

open class NetworkInfo internal constructor() {
    open fun isConnected(): Boolean = true
    open fun isAvailable(): Boolean = true
    open fun isConnectedOrConnecting(): Boolean = true
    open fun getType(): Int = 1
    open fun getTypeName(): String = "WIFI"
}

open class NetworkRequest internal constructor(private val capabilities: Set<Int>) {
    open class Builder {
        private val capabilities = LinkedHashSet<Int>()
        open fun addCapability(capability: Int): Builder = apply { capabilities += capability }
        open fun removeCapability(capability: Int): Builder = apply { capabilities -= capability }
        open fun addTransportType(transportType: Int): Builder = this
        open fun build(): NetworkRequest = NetworkRequest(capabilities.toSet())
    }
}

/**
 * Android's ConnectivityManager. The engine runs while the Mac is online
 * enough to serve the app, so a registered callback hears [NetworkCallback.onAvailable]
 * once, asynchronously on the main looper, as Android reports a currently
 * satisfying network. Later Mac network changes are not reported.
 */
open class ConnectivityManager internal constructor() {
    open class NetworkCallback {
        open fun onAvailable(network: Network) {}
        open fun onLost(network: Network) {}
        open fun onUnavailable() {}
    }

    private val network = Network()
    /** The Mac's connection counts as an ordinary, unmetered network. */
    open fun getActiveNetwork(): Network? = network
    open fun getAllNetworks(): Array<Network> = arrayOf(network)
    open fun getNetworkCapabilities(network: Network?): NetworkCapabilities? = network?.let { NetworkCapabilities() }
    /** Addresses and name servers of the Mac's network stay with the Mac; Android too returns null when it knows none. */
    open fun getLinkProperties(@Suppress("UNUSED_PARAMETER") network: Network?): LinkProperties? = null
    open fun getActiveNetworkInfo(): NetworkInfo? = NetworkInfo()
    open fun isActiveNetworkMetered(): Boolean = false

    private val callbacks = java.util.Collections.newSetFromMap(java.util.concurrent.ConcurrentHashMap<NetworkCallback, Boolean>())

    open fun registerNetworkCallback(request: NetworkRequest, networkCallback: NetworkCallback) {
        require(callbacks.size < 64) { "Too many network callbacks" }
        callbacks += networkCallback
        Handler(Looper.getMainLooper()).post { if (networkCallback in callbacks) networkCallback.onAvailable(Network()) }
    }

    open fun registerDefaultNetworkCallback(networkCallback: NetworkCallback) = registerNetworkCallback(NetworkRequest.Builder().build(), networkCallback)

    open fun unregisterNetworkCallback(networkCallback: NetworkCallback) {
        callbacks -= networkCallback
    }
}
