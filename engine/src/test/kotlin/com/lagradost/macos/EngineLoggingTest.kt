package com.lagradost.macos

import java.util.concurrent.TimeUnit
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** Run in a child JVM: SLF4J reports once per process, at its first logger. */
object Slf4jProbe {
    @JvmStatic fun main(args: Array<String>) {
        if (args.firstOrNull() == "quiet") quietSlf4j()
        org.slf4j.LoggerFactory.getLogger("probe").info("hello")
    }
}

/** ENG-10: the engine and its workers start without SLF4J's "no providers" warning on stderr. */
class EngineLoggingTest {
    private fun stderrOf(vararg args: String): String {
        val java = ProcessHandle.current().info().command().orElse("java")
        val process = ProcessBuilder(java, "-cp", System.getProperty("java.class.path"), Slf4jProbe::class.java.name, *args)
            .redirectOutput(ProcessBuilder.Redirect.DISCARD).start()
        val stderr = process.errorStream.bufferedReader().readText()
        assertTrue(process.waitFor(60, TimeUnit.SECONDS))
        return stderr
    }

    @Test fun `without a provider SLF4J warns, and the engine's setting keeps it quiet`() {
        assertTrue("SLF4J" in stderrOf(), "the warning this removes")
        assertEquals("", stderrOf("quiet"))
    }
}
