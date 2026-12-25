pluginManagement {
    repositories {
        gradlePluginPortal()
        mavenCentral()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        mavenCentral()
        // androidx.annotation only: a plain JVM jar, no Android SDK involved.
        google {
            content { includeGroup("androidx.annotation") }
        }
        // NiceHttp, NewPipeExtractor and its nanojson, and nothing else:
        // JitPack builds whatever repository a name points to.
        maven("https://jitpack.io") {
            content {
                includeModule("com.github.Blatzar", "NiceHttp")
                includeModule("com.github.teamnewpipe", "NewPipeExtractor")
                includeModule("com.github.TeamNewPipe", "nanojson")
            }
        }
    }
}

rootProject.name = "CloudStream-macOS"

// Kotlin/JVM 17 only.
include(":library") // extension API: MainAPI, extractors, network stack
include(":engine")  // headless scraper daemon packed into daemon.jar
