package com.lagradost.macos

import com.lagradost.macos.models.HealthDto
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals

class EngineVersionTest {
    @Test fun `the engine reports the app's release version`() {
        val projectYml = File("../client/project.yml").readText()
        val release = Regex("""(?m)^\s*MARKETING_VERSION:\s*"([^"]+)"""").find(projectYml)!!.groupValues[1]
        assertEquals(release, HealthDto.DAEMON_VERSION)
        assertEquals(release, HealthDto(uptimeMs = 1, providersLoaded = 0).version)
    }
}
