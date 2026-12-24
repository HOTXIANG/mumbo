package com.mumbo.core.voice

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

class E2EEAndAudioGuardTest {

    @Test
    fun `passphrase uses PBKDF2 and redacts secrets in toString`() {
        val cfg = E2EEConfig(
            passphrase = "correct-horse-battery-staple",
            keySize = E2EEKeySize.BITS_256,
        )
        cfg.validate()
        assertEquals(E2EEKeyInputKind.PASSPHRASE_PBKDF2, cfg.keyInputKind)
        assertEquals(256, cfg.keySize.bits)
        assertEquals(E2EEConfig.DEFAULT_RATCHET_SALT, cfg.ratchetSalt)
        assertEquals(E2EEConfig.DEFAULT_RATCHET_WINDOW_SIZE, cfg.ratchetWindowSize)
        assertEquals(E2EEConfig.DEFAULT_KEY_RING_SIZE, cfg.keyRingSize)
        assertFalse(cfg.toString().contains("correct-horse"))
        assertTrue(cfg.toString().contains("<redacted>"))
    }

    @Test
    fun `rawKeyBytes uses HKDF validates length and zeroizes in place`() {
        val keyBytes = ByteArray(32) { (it + 1).toByte() }
        val cfg = E2EEConfig(
            rawKeyBytes = keyBytes,
            keySize = E2EEKeySize.BITS_256,
        )
        cfg.validate()
        assertEquals(E2EEKeyInputKind.RAW_BYTES_HKDF, cfg.keyInputKind)

        cfg.zeroize()
        assertTrue(keyBytes.all { it == 0.toByte() })

        assertThrows(IllegalArgumentException::class.java) {
            E2EEConfig(rawKeyBytes = ByteArray(8), keySize = E2EEKeySize.BITS_128).validate()
        }
    }

    @Test
    fun `rejects specifying both passphrase and rawKeyBytes`() {
        assertThrows(IllegalArgumentException::class.java) {
            E2EEConfig(
                passphrase = "secret",
                rawKeyBytes = ByteArray(16) { 1 },
            ).validate()
        }
    }

    @Test
    fun `AudioPcmGuard enforces LITTLE_ENDIAN and even byte alignment`() {
        val buffer = ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN)
        val guarded = AudioPcmGuard.requireLittleEndianPcm16(buffer)
        assertEquals(ByteOrder.LITTLE_ENDIAN, guarded.order())

        val oddBuffer = ByteBuffer.allocate(3).order(ByteOrder.LITTLE_ENDIAN)
        assertThrows(IllegalArgumentException::class.java) {
            AudioPcmGuard.requireLittleEndianPcm16(oddBuffer)
        }
    }

    @Test
    fun `nextKeyRingIndex wraps cleanly inside keyRingSize`() {
        assertEquals(1, AudioPcmGuard.nextKeyRingIndex(0, 16))
        assertEquals(0, AudioPcmGuard.nextKeyRingIndex(15, 16))
        assertEquals(0, AudioPcmGuard.nextKeyRingIndex(0, 1))
    }
}
