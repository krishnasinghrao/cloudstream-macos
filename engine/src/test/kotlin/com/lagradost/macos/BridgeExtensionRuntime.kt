package com.lagradost.macos

import java.io.File

/** Loads extensions in the test's own process, where the app gives each a sandboxed one of its own. */
internal object BridgeExtensionRuntime : ExtensionRuntime {
    private class Prepared(val descriptor: PluginBridge.LoadedPlugin) : PreparedExtension {
        override val providerNames = descriptor.providers.map { it.name }
        override val extractorCount = descriptor.extractorCount
        override val jarHashes = descriptor.jarHashes
        override val unsupportedFeatures = descriptor.unsupportedFeatures
        override val providerDescriptors = descriptor.providers.map { with(com.lagradost.macos.worker.WorkerDescriptors) { it.descriptor() } }
        override val compatibility = descriptor.compatibility
        override val extractorDescriptors = descriptor.extractors.map { com.lagradost.macos.worker.WorkerDescriptors.extractor(it) }
    }
    override fun prepare(record: DaemonState.InstalledExtension, artifact: File, reuseTranslation: Boolean): PreparedExtension =
        Prepared(PluginBridge.prepare(record, artifact, reuseTranslation))
    override fun publish(record: DaemonState.InstalledExtension, prepared: PreparedExtension): AutoCloseable? =
        PluginBridge.publish((prepared as Prepared).descriptor)?.let { AutoCloseable { PluginBridge.retire(it) } }
    override fun discard(prepared: PreparedExtension) { PluginBridge.discard((prepared as Prepared).descriptor) }
    override fun remove(id: String): AutoCloseable? = PluginBridge.detach(id)?.let { AutoCloseable { PluginBridge.retire(it) } }
    override fun isCurrent(record: DaemonState.InstalledExtension): Boolean =
        PluginBridge.loadedInstallation(record.id)?.generation == record.generation
}
