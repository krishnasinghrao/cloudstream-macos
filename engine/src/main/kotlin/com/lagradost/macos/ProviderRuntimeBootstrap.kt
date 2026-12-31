package com.lagradost.macos

import android.content.Context
import com.lagradost.api.setContext
import com.lagradost.cloudstream3.CloudStreamApp
import com.lagradost.cloudstream3.LoadResponse
import org.schabi.newpipe.extractor.NewPipe

/** Process-local provider dependencies. A parent JVM cannot initialize a worker's singletons. */
internal object ProviderRuntimeBootstrap {
    private var initialized = false

    @Synchronized
    fun initialize(context: Context = Context()) {
        CloudStreamApp.context = context
        setContext(context)
        if (!initialized) {
            // The downloader reads the current immutable provider client on every request,
            // so subsequent network-settings changes also apply to NewPipe.
            NewPipe.init(NewPipeBridge())
            // The app sets these on Android. Left empty, a title's numbers at
            // the different services would all be stored under one key.
            LoadResponse.malIdPrefix = "mal"
            LoadResponse.kitsuIdPrefix = "kitsu"
            LoadResponse.aniListIdPrefix = "anilist"
            LoadResponse.simklIdPrefix = "simkl"
            initialized = true
        }
    }
}
