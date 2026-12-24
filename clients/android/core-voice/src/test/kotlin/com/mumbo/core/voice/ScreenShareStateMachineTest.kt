package com.mumbo.core.voice

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class ScreenShareStateMachineTest {

    @Test
    fun `strict 3-step order transitions IDLE to AUTHORIZED to FGS to SHARING and resets cleanly`() {
        val guard = ScreenShareStateMachine()
        assertEquals(ScreenShareStep.IDLE, guard.step)

        guard.onProjectionAuthorized()
        assertEquals(ScreenShareStep.AUTHORIZED, guard.step)

        guard.onForegroundServiceStarted(hasMediaProjectionType = true)
        assertEquals(ScreenShareStep.FOREGROUND_SERVICE_STARTED, guard.step)

        guard.requireCanStartCapture()
        guard.onCaptureStarted()
        assertEquals(ScreenShareStep.SHARING, guard.step)

        guard.reset()
        assertEquals(ScreenShareStep.IDLE, guard.step)
    }

    @Test
    fun `starting foreground service before authorization throws SecurityException`() {
        val guard = ScreenShareStateMachine()
        assertThrows(SecurityException::class.java) {
            guard.onForegroundServiceStarted(hasMediaProjectionType = true)
        }
        assertEquals(ScreenShareStep.IDLE, guard.step)
    }

    @Test
    fun `starting foreground service without mediaProjection type resets and throws SecurityException`() {
        val guard = ScreenShareStateMachine()
        guard.onProjectionAuthorized()
        assertThrows(SecurityException::class.java) {
            guard.onForegroundServiceStarted(hasMediaProjectionType = false)
        }
        assertEquals(ScreenShareStep.IDLE, guard.step)
    }

    @Test
    fun `starting capture before foreground service throws SecurityException`() {
        val guard = ScreenShareStateMachine()
        assertThrows(SecurityException::class.java) {
            guard.requireCanStartCapture()
        }

        guard.onProjectionAuthorized()
        assertThrows(SecurityException::class.java) {
            guard.requireCanStartCapture()
        }
        assertEquals(ScreenShareStep.AUTHORIZED, guard.step)
    }

    @Test
    fun `recovery succeeds after rejected transition with fresh authorization`() {
        val guard = ScreenShareStateMachine()
        assertThrows(SecurityException::class.java) {
            guard.onCaptureStarted()
        }
        assertEquals(ScreenShareStep.IDLE, guard.step)

        guard.onProjectionAuthorized()
        guard.onForegroundServiceStarted(hasMediaProjectionType = true)
        guard.onCaptureStarted()
        assertEquals(ScreenShareStep.SHARING, guard.step)
    }
}
