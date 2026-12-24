package com.mumbo.core.voice

import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Helper guards for LiveKit `AudioProcessorOptions` / `AudioProcessorInterface` callbacks.
 *
 * WebRTC delivers 16-bit signed linear PCM buffers in native/little-endian byte order.
 * Always enforce [ByteOrder.LITTLE_ENDIAN] before interpreting samples via `asShortBuffer()`
 * or `getShort()`.
 */
object AudioPcmGuard {
    /**
     * Ensures [buffer] is configured with [ByteOrder.LITTLE_ENDIAN] and validates that its
     * remaining byte length is aligned to 16-bit PCM sample boundaries (even byte count).
     */
    fun requireLittleEndianPcm16(buffer: ByteBuffer): ByteBuffer {
        if (buffer.order() != ByteOrder.LITTLE_ENDIAN) {
            buffer.order(ByteOrder.LITTLE_ENDIAN)
        }
        require(buffer.remaining() % 2 == 0) {
            "16-bit PCM buffer remaining byte count (${buffer.remaining()}) must be even"
        }
        return buffer
    }

    /**
     * Computes the next key index inside a bounded LiveKit SFrame key ring (`0 until keyRingSize`).
     */
    fun nextKeyRingIndex(currentIndex: Int, keyRingSize: Int): Int {
        require(keyRingSize in 1..255) { "keyRingSize must be in 1..255" }
        return ((currentIndex % keyRingSize) + keyRingSize + 1) % keyRingSize
    }
}
