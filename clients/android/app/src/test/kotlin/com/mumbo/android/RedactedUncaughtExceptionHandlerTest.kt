package com.mumbo.android

import com.mumbo.core.network.CrashBreadcrumbStore
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.nio.file.Files

class RedactedUncaughtExceptionHandlerTest {

    private lateinit var tempDir: File
    private lateinit var crashDir: File
    private lateinit var authDir: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("mumbo-crash-handler-test-").toFile()
        crashDir = File(tempDir, "crash")
        authDir = File(tempDir, "auth").apply { mkdirs() }
    }

    @After
    fun tearDown() {
        tempDir.deleteRecursively()
    }

    @Test
    fun `chains previous handler writes redacted breadcrumb and preserves auth directory`() {
        val authSentinel = File(authDir, "session_key.enc").apply { writeText("protected") }
        val store = CrashBreadcrumbStore(crashDir = crashDir)
        var chainedCount = 0
        var chainedThrowable: Throwable? = null

        val previous = Thread.UncaughtExceptionHandler { _, err ->
            chainedCount += 1
            chainedThrowable = err
        }
        val handler = RedactedUncaughtExceptionHandler(
            previousHandler = previous,
            onRecordCrash = { _, err ->
                store.saveThrowable(
                    throwable = err,
                    appVersion = "0.2.0",
                    buildNumber = "12",
                    osVersion = "Android 15 (API 35, arm64-v8a)",
                )
            },
        )

        val boom = IllegalStateException(
            "Failed with Bearer super_secret_token peer_id=usr_42 dm_body=\"private\" https://u:p@example.invalid/a?token=q1",
        )
        handler.uncaughtException(Thread.currentThread(), boom)

        assertEquals(1, chainedCount)
        assertEquals(boom, chainedThrowable)

        val loaded = store.loadRedacted()
        assertNotNull(loaded)
        assertEquals("java.lang.IllegalStateException", loaded!!.exceptionName)
        assertFalse(loaded.reason.contains("super_secret_token"))
        assertFalse(loaded.reason.contains("usr_42"))
        assertFalse(loaded.reason.contains("private"))
        assertFalse(loaded.reason.contains("token=q1"))
        assertFalse(loaded.reason.contains("u:p@"))
        assertTrue(authSentinel.exists())
        assertEquals("protected", authSentinel.readText())
    }

    @Test
    fun `reentrancy guard prevents recursive recording and swallows handler errors while still chaining`() {
        var recordCalls = 0
        var chainedCalls = 0
        lateinit var handler: RedactedUncaughtExceptionHandler

        val previous = Thread.UncaughtExceptionHandler { _, _ ->
            chainedCalls += 1
        }
        handler = RedactedUncaughtExceptionHandler(
            previousHandler = previous,
            onRecordCrash = { _, err ->
                recordCalls += 1
                // Recursive re-entry must be suppressed without double-recording or double-chaining.
                handler.uncaughtException(Thread.currentThread(), err)
                throw RuntimeException("secondary recording failure")
            },
        )

        handler.uncaughtException(Thread.currentThread(), IllegalArgumentException("primary failure"))

        assertEquals(1, recordCalls)
        assertEquals(1, chainedCalls)
    }
}
