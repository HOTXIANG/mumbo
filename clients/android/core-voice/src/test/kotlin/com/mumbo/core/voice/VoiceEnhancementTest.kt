package com.mumbo.core.voice

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.file.Files
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin

class VoiceEnhancementTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    // --- 1. Tiers, Hi-Res bypass, RTF & thermal fallback ---

    @Test
    fun `all five tiers match ADR 0006 and report isCloudOnly false`() {
        val tiers = VoiceEnhancementTier.entries
        assertEquals(5, tiers.size)
        assertEquals(
            listOf("off", "standard", "studio_ai", "voice_lock_bvc", "voice_isolation_pro_tse"),
            tiers.map { it.wireValue },
        )
        tiers.forEach { tier ->
            assertFalse("Tier $tier must be OSS self-hosted", tier.isCloudOnly)
        }
        assertEquals("none", VoiceEnhancementTier.OFF.noiseCancellationModeWireValue)
        assertEquals("webrtc_ns", VoiceEnhancementTier.STANDARD.noiseCancellationModeWireValue)
        assertEquals("plugin_optional", VoiceEnhancementTier.STUDIO_AI.noiseCancellationModeWireValue)
        assertEquals("plugin_optional", VoiceEnhancementTier.VOICE_LOCK_BVC.noiseCancellationModeWireValue)
        assertEquals("plugin_optional", VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE.noiseCancellationModeWireValue)

        assertTrue(VoiceEnhancementTier.VOICE_LOCK_BVC.requiresVoiceprint)
        assertTrue(VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE.requiresVoiceprint)
        assertFalse(VoiceEnhancementTier.STUDIO_AI.requiresVoiceprint)
        assertTrue(VoiceEnhancementTier.STUDIO_AI.disablesWebRtcNs)
        assertFalse(VoiceEnhancementTier.STANDARD.disablesWebRtcNs)
    }

    @Test
    fun `Hi-Res and music_hifi auto-bypass neural 3A and Post-VAD AGC without losing requestedTier`() {
        val music = resolveEffectiveEnhancementTier(
            requestedTier = VoiceEnhancementTier.VOICE_LOCK_BVC,
            channelProfile = VoiceChannelAudioProfile.MUSIC_HIFI,
            hiResAudioEnabled = false,
            postVadAgcEnabled = true,
            voiceprintEnrolled = true,
        )
        assertEquals(VoiceEnhancementTier.VOICE_LOCK_BVC, music.requestedTier)
        assertEquals(VoiceEnhancementTier.OFF, music.effectiveTier)
        assertEquals(VoiceFallbackReason.HIRES_OR_MUSIC_BYPASS, music.reason)
        assertTrue(music.isBypassed)
        assertFalse(music.enableLinearAec)
        assertFalse(music.enableNeuralNs)
        assertFalse(music.enableWebRtcNs)
        assertFalse(music.enablePostVadAgc)
        assertFalse(music.enablePreVadAgc)

        val hiRes = resolveEffectiveEnhancementTier(
            requestedTier = VoiceEnhancementTier.STUDIO_AI,
            channelProfile = VoiceChannelAudioProfile.VOICE,
            hiResAudioEnabled = true,
        )
        assertEquals(VoiceEnhancementTier.OFF, hiRes.effectiveTier)
        assertEquals(VoiceFallbackReason.HIRES_OR_MUSIC_BYPASS, hiRes.reason)
        assertFalse(hiRes.enablePostVadAgc)

        val missingVp = resolveEffectiveEnhancementTier(
            requestedTier = VoiceEnhancementTier.VOICE_LOCK_BVC,
            channelProfile = VoiceChannelAudioProfile.VOICE,
            hiResAudioEnabled = false,
            voiceprintEnrolled = false,
        )
        assertEquals(VoiceEnhancementTier.STUDIO_AI, missingVp.effectiveTier)
        assertEquals(VoiceFallbackReason.VOICEPRINT_MISSING, missingVp.reason)
        assertFalse(missingVp.enablePreVadAgc)
    }

    @Test
    fun `RTF overload and thermal hysteresis downgrade down to STANDARD and recover after cooldown`() {
        val cfg = VoiceEnhancementConfig(
            requestedTier = VoiceEnhancementTier.VOICE_LOCK_BVC,
            rtfDowngradeThreshold = 0.5,
            rtfRecoveryThreshold = 0.35,
            rtfOverloadConsecutiveHops = 5,
            rtfRecoveryConsecutiveHops = 4,
            thermalDowngradeThreshold = ThermalLevel.SEVERE,
            thermalRecoveryThreshold = ThermalLevel.MODERATE,
            thermalOverloadConsecutiveSamples = 2,
            thermalRecoveryConsecutiveSamples = 2,
        )
        assertFalse(cfg.effectivePreVadAgc)

        val sm = VoiceFallbackStateMachine(cfg)
        repeat(4) { assertNull(sm.recordHopRtf(0.75)) }
        val step1 = sm.recordHopRtf(0.75)
        assertNotNull(step1)
        assertEquals(VoiceEnhancementTier.STUDIO_AI, step1?.nextTier)
        assertEquals(VoiceFallbackReason.RTF_OVERLOAD, step1?.reason)

        repeat(4) { assertNull(sm.recordHopRtf(0.9)) }
        val step2 = sm.recordHopRtf(0.9)
        assertNotNull(step2)
        assertEquals(VoiceEnhancementTier.STANDARD, step2?.nextTier)

        // Overload stops degrading at STANDARD.
        repeat(10) { assertNull(sm.recordHopRtf(0.95)) }
        assertEquals(VoiceEnhancementTier.STANDARD, sm.activeTier)

        // Recovery requires consecutive hops below 0.35.
        repeat(3) { assertNull(sm.recordHopRtf(0.2)) }
        val rec1 = sm.recordHopRtf(0.2)
        assertNotNull(rec1)
        assertEquals(VoiceEnhancementTier.STUDIO_AI, rec1?.nextTier)

        // Thermal SEVERE hysteresis (2 consecutive samples).
        assertNull(sm.recordAndroidThermalStatus(ThermalLevel.SEVERE.severity))
        val thermalStep = sm.recordAndroidThermalStatus(ThermalLevel.SEVERE.severity)
        assertNotNull(thermalStep)
        assertEquals(VoiceEnhancementTier.STANDARD, thermalStep?.nextTier)
        assertEquals(VoiceFallbackReason.THERMAL_THROTTLE, thermalStep?.reason)

        // Non-finite RTF treated safely as overload.
        sm.setRequestedTier(VoiceEnhancementTier.STUDIO_AI)
        repeat(4) { assertNull(sm.recordHopRtf(Double.NaN)) }
        assertEquals(VoiceEnhancementTier.STANDARD, sm.recordHopRtf(Double.POSITIVE_INFINITY)?.nextTier)
    }

    @Test
    fun `CRITICAL thermal status drops immediately to STANDARD`() {
        val sm = VoiceFallbackStateMachine(
            VoiceEnhancementConfig(requestedTier = VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE),
        )
        val transition = sm.recordAndroidThermalStatus(ThermalLevel.CRITICAL.severity)
        assertNotNull(transition)
        assertEquals(VoiceEnhancementTier.STANDARD, transition?.nextTier)
        assertEquals(VoiceFallbackReason.THERMAL_THROTTLE, transition?.reason)
    }

    // --- 2. VoiceModelManager ---

    @Test
    fun `VoiceModelManager verifies exact length and SHA-256 and installs atomically`() {
        val payload = "synthetic-model-weights-v1".encodeToByteArray()
        val digest = sha256Hex(payload)
        val entry = sampleModelEntry(
            id = "deepfilternet3.standard.48k",
            sizeBytes = payload.size.toLong(),
            sha256 = digest,
        )
        val modelsDir = tempFolder.newFolder("voice_models")
        val manager = VoiceModelManager(
            modelsDir = modelsDir,
            downloader = { _, output, _, onProgress ->
                output.write(payload)
                onProgress(payload.size.toLong())
            },
        )

        val progressEvents = mutableListOf<Long>()
        val result = manager.downloadModel(entry) { progressEvents.add(it.bytesDownloaded) }
        assertTrue(result is VoiceModelDownloadResult.Installed)
        assertTrue(manager.isModelInstalled(entry))
        assertEquals(listOf(payload.size.toLong()), progressEvents)

        // No leftover .part files.
        assertTrue(modelsDir.listFiles().orEmpty().none { it.name.contains(".part.") })

        // Re-request returns AlreadyInstalled without invoking network.
        val second = manager.downloadModel(entry)
        assertTrue(second is VoiceModelDownloadResult.AlreadyInstalled)
    }

    @Test
    fun `VoiceModelManager rejects tampered SHA-256, deletes part file, and falls back to next mirror`() {
        val goodPayload = "verified-model-payload".encodeToByteArray()
        val badPayload = "tampered-model-payload".encodeToByteArray()
        val entry = sampleModelEntry(
            id = "silero.vad.v5",
            sizeBytes = goodPayload.size.toLong(),
            sha256 = sha256Hex(goodPayload),
            mirrors = listOf(
                "https://primary.example.invalid/mumbo/silero.vad.v5.onnx",
                "https://backup.example.invalid/mumbo/silero.vad.v5.onnx",
            ),
        )
        val modelsDir = tempFolder.newFolder("voice_models_fallback")
        val visited = mutableListOf<String>()
        val manager = VoiceModelManager(
            modelsDir = modelsDir,
            downloader = { uri, output, _, _ ->
                visited.add(uri.toString())
                if (uri.host == "primary.example.invalid") {
                    output.write(badPayload)
                } else {
                    output.write(goodPayload)
                }
            },
        )

        val result = manager.downloadModel(entry)
        assertTrue(result is VoiceModelDownloadResult.Installed)
        assertEquals(1, (result as VoiceModelDownloadResult.Installed).mirrorIndex)
        assertEquals(2, visited.size)
        assertTrue(modelsDir.listFiles().orEmpty().none { it.name.contains(".part.") })
    }

    @Test
    fun `VoiceModelManager deletes part file on tamper or size mismatch and redacts query string`() {
        val expected = "expected-bytes-12345".encodeToByteArray()
        val entry = sampleModelEntry(
            id = "silero.vad.v5",
            sizeBytes = expected.size.toLong(),
            sha256 = sha256Hex(expected),
            mirrors = listOf("https://models.example.invalid/mumbo/model.onnx?sig=secret-query"),
        )
        val modelsDir = tempFolder.newFolder("voice_models_tamper")
        val manager = VoiceModelManager(
            modelsDir = modelsDir,
            downloader = { _, output, _, _ ->
                output.write("wrong-len".encodeToByteArray())
            },
        )

        val failed = manager.downloadModel(entry)
        assertTrue(failed is VoiceModelDownloadResult.Failed)
        val f = failed as VoiceModelDownloadResult.Failed
        assertEquals("size_mismatch", f.code)
        assertFalse(f.message.contains("secret-query"))
        assertTrue(modelsDir.listFiles().orEmpty().isEmpty())

        // Oversized stream aborted cleanly.
        val oversizedManager = VoiceModelManager(
            modelsDir = modelsDir,
            downloader = { _, output, _, _ ->
                output.write(ByteArray(expected.size + 10) { 0x55 })
            },
        )
        val oversized = oversizedManager.downloadModel(entry)
        assertTrue(oversized is VoiceModelDownloadResult.Failed)
        assertTrue(modelsDir.listFiles().orEmpty().isEmpty())
    }

    @Test
    fun `VoiceModelValidation rejects path traversal IDs, symlinks, non-HTTPS, userinfo, and invalid ports`() {
        val badIds = listOf("../escape", "..escape.v1", "a/b/c", "a\\b", "Upper.Case", "ab", "foo..bar")
        badIds.forEach { bad ->
            assertThrows("Expected rejection for id=$bad", IllegalArgumentException::class.java) {
                VoiceModelValidation.validateModelId(bad)
            }
        }

        val badUrls = listOf(
            "http://models.example.invalid/model.onnx",
            "https://user:pass@models.example.invalid/model.onnx",
            "https://token@models.example.invalid/model.onnx",
            "https://models.example.invalid:0/model.onnx",
            "https://models.example.invalid:65536/model.onnx",
            "https://models.example.invalid:99999/model.onnx",
            "https://models.example.invalid:abc/model.onnx",
            "HTTPS://models.example.invalid/model.onnx",
        )
        badUrls.forEach { bad ->
            assertThrows("Expected rejection for url=$bad", IllegalArgumentException::class.java) {
                VoiceModelValidation.validateMirrorUrl(bad)
            }
        }

        // Valid mirror URL with valid port passes.
        val okUri = VoiceModelValidation.validateMirrorUrl("https://models.example.invalid:8443/v1/model.onnx")
        assertEquals(8443, okUri.port)

        // Symlink inside modelsDir is rejected.
        val modelsDir = tempFolder.newFolder("voice_models_symlink")
        val outside = tempFolder.newFile("outside.onnx").apply { writeBytes("x".encodeToByteArray()) }
        val link = File(modelsDir, "silero.vad.v5.onnx")
        val created = runCatching { Files.createSymbolicLink(link.toPath(), outside.toPath()) }.isSuccess
        if (created) {
            assertTrue(VoiceModelValidation.isSymbolicLinkSafe(link))
            val entry = sampleModelEntry(
                id = "silero.vad.v5",
                sizeBytes = 1L,
                sha256 = sha256Hex("x".encodeToByteArray()),
            )
            val mgr = VoiceModelManager(modelsDir)
            assertFalse(mgr.isModelInstalled(entry))
            val dl = mgr.downloadModel(entry)
            assertTrue(dl is VoiceModelDownloadResult.Failed)
            assertEquals("unsafe_path", (dl as VoiceModelDownloadResult.Failed).code)
        }
    }

    @Test
    fun `VoiceModelManager parses official sample manifest fixture strictly and rejects unknown fields`() {
        val sampleFile = resolveRepoFixture("protocol/fixtures/voice-models/manifest.sample.json")
        if (sampleFile.exists()) {
            val mgr = VoiceModelManager(tempFolder.newFolder("manifest_parse"))
            val parsed = mgr.parseManifest(sampleFile.readText())
            assertEquals(1, parsed.schemaVersion)
            assertEquals(7, parsed.models.size)

            val mutated = sampleFile.readText().replace(
                "\"schema_version\": 1,",
                "\"schema_version\": 1, \"upload_voiceprint_url\": \"https://evil.example.invalid\",",
            )
            assertThrows(Throwable::class.java) {
                mgr.parseManifest(mutated)
            }

            // Missing required hop_samples or lookahead_samples must be rejected.
            val missingHop = sampleFile.readText().replace(Regex("\"hop_samples\":\\s*\\d+,\\s*"), "")
            assertThrows(Throwable::class.java) {
                mgr.parseManifest(missingHop)
            }
            val missingLookahead = sampleFile.readText().replace(Regex("\"lookahead_samples\":\\s*\\d+,\\s*"), "")
            assertThrows(Throwable::class.java) {
                mgr.parseManifest(missingLookahead)
            }
        }
    }

    @Test
    fun `VoiceModelManager redacts IllegalArgumentException and IOException messages and parses query-slash filename`() {
        val expected = "ok-bytes".encodeToByteArray()
        val entry = sampleModelEntry(
            id = "silero.vad.v5",
            sizeBytes = expected.size.toLong(),
            sha256 = sha256Hex(expected),
            mirrors = listOf("https://models.example.invalid/mumbo/silero.vad.v5.onnx?path=a/b&sig=secret-query"),
        )
        val modelsDir = tempFolder.newFolder("voice_models_redact")

        val visited = mutableListOf<String>()
        val iaeMgr = VoiceModelManager(
            modelsDir = modelsDir,
            configuredMirrors = listOf("https://custom.example.invalid/mirror/"),
            downloader = { uri, _, _, _ ->
                visited.add(uri.toString())
                throw IllegalArgumentException("Bad redirect https://user:pass@evil.example.invalid/model?sig=secret-query")
            },
        )
        val iaeRes = iaeMgr.downloadModel(entry) as VoiceModelDownloadResult.Failed
        // Confirm configured mirror joined the filename before '?path=a/b'.
        assertEquals("https://custom.example.invalid/mirror/silero.vad.v5.onnx", visited.first())
        assertEquals("invalid_mirror", iaeRes.code)
        assertFalse(iaeRes.message.contains("secret-query"))
        assertFalse(iaeRes.message.contains("user:pass"))

        val ioMgr = VoiceModelManager(
            modelsDir = modelsDir,
            downloader = { _, _, _, _ ->
                throw java.io.IOException("https://models.example.invalid/file?sig=secret-query")
            },
        )
        val ioRes = ioMgr.downloadModel(entry) as VoiceModelDownloadResult.Failed
        assertEquals("io_error", ioRes.code)
        assertFalse(ioRes.message.contains("secret-query"))
        assertTrue(modelsDir.listFiles().orEmpty().isEmpty())
    }

    // --- 3. LocalVoiceprintStore ---

    @Test
    fun `LocalVoiceprintStore saves encrypted bytes, loads, redacts toString, and wipes with zeros`() {
        val vpDir = File(tempFolder.newFolder("no_backup"), LocalVoiceprintStore.VOICEPRINT_DIR_NAME)
        val cipher = TestAesGcmCipher()
        val store = LocalVoiceprintStore(vpDir, cipher)

        assertFalse(store.exists())
        assertNull(store.load())

        val floats = FloatArray(16) { idx -> (idx + 1) * 0.125f }
        val emb = VoiceprintEmbedding.fromFloatArray(floats)
        assertFalse(emb.toString().contains("0.125"))
        assertTrue(emb.toString().contains("<redacted>"))

        store.save(emb)
        assertTrue(store.exists())
        assertFalse(store.toString().contains(vpDir.absolutePath))
        assertTrue(store.toString().contains("<redacted>"))

        // Stored file must not contain plaintext embedding bytes.
        val storedFile = File(vpDir, LocalVoiceprintStore.DEFAULT_FILE_NAME)
        val rawOnDisk = storedFile.readBytes()
        assertFalse(rawOnDisk.contentEquals(emb.copyBytes()))

        val loaded = store.load()
        assertNotNull(loaded)
        assertArrayEquals(floats, loaded!!.toFloatArray(), 1e-6f)
        assertEquals(1.0f, VoiceprintEmbedding.cosineSimilarity(floats, loaded.toFloatArray()), 1e-5f)

        // Zeroization clears in-memory embedding.
        loaded.zeroize()
        assertTrue(loaded.isZeroized)
        assertThrows(IllegalStateException::class.java) { loaded.copyBytes() }

        // Clear wipes persisted file and deletes key.
        assertTrue(store.clear())
        assertFalse(store.exists())
        assertNull(store.load())
        assertTrue(cipher.keyDeleted)
    }

    // --- 4. TargetSpeechPostVadAgc ---

    @Test
    fun `TargetSpeechPostVadAgc freezes gain during silence or low prob, soft-limits peaks, and bypasses`() {
        val agc = TargetSpeechPostVadAgc()

        // 1. Speech frame with high p_target increases gain toward -18 dBFS.
        val quietSpeech = sinePcm16(480, amplitude = 0.02f, freqHz = 440f)
        val gainAfterSpeech = agc.processPcm16InPlace(quietSpeech, targetSpeechProb = 0.95f)
        assertTrue("Expected gain boost > 1.0, got $gainAfterSpeech", gainAfterSpeech > 1.0f)
        assertFalse(agc.lastGainFrozen)

        // 2. Low target probability freezes gain completely (no pumping on background talker).
        val gainBeforeFreeze = agc.currentGainLinear
        val noise = sinePcm16(480, amplitude = 0.3f, freqHz = 1200f)
        val gainDuringNoise = agc.processPcm16InPlace(noise, targetSpeechProb = 0.1f)
        assertEquals(gainBeforeFreeze, gainDuringNoise, 0.0f)
        assertEquals(gainBeforeFreeze, agc.currentGainLinear, 0.0f)
        assertTrue(agc.lastGainFrozen)

        // 3. Silence freezes gain completely.
        val silence = ByteBuffer.allocate(480 * 2).order(ByteOrder.LITTLE_ENDIAN)
        agc.processPcm16InPlace(silence, targetSpeechProb = 1.0f)
        assertEquals(gainBeforeFreeze, agc.currentGainLinear, 0.0f)
        assertTrue(agc.lastGainFrozen)

        // 4. Soft limiter enforces ceiling (-1.0 dBTP ≈ 0.89125).
        val hot = FloatArray(480) { 1.0f }
        agc.processNormalizedInPlace(hot, targetSpeechProb = 1.0f)
        val ceiling = TargetSpeechPostVadAgc.dbToLinear(-1.0f)
        assertTrue(hot.all { abs(it) <= ceiling + 1e-4f })

        // 5. Bypass leaves Hi-Res PCM samples untouched.
        val original = sinePcm16(480, amplitude = 0.5f, freqHz = 1000f)
        val originalCopy = original.array().copyOf()
        val bypassGain = agc.processPcm16InPlace(original, targetSpeechProb = 1.0f, bypass = true)
        assertEquals(1.0f, bypassGain, 0.0f)
        assertArrayEquals(originalCopy, original.array())
    }

    @Test
    fun `TargetSpeechPostVadAgc rejects odd-length PCM buffer via AudioPcmGuard`() {
        val agc = TargetSpeechPostVadAgc()
        val odd = ByteBuffer.allocate(5).order(ByteOrder.LITTLE_ENDIAN)
        assertThrows(IllegalArgumentException::class.java) {
            agc.processPcm16InPlace(odd, targetSpeechProb = 0.9f)
        }
    }

    // --- 5. HybridVoiceProcessingPipeline ---

    @Test
    fun `HybridVoiceProcessingPipeline probes AEC safely, invokes L1-L2a slots, and degrades on sustained RTF overload`() {
        var fakeNanos = 0L
        var l1Calls = 0
        var l2aCalls = 0
        val pipeline = HybridVoiceProcessingPipeline(
            initialConfig = VoiceEnhancementConfig(
                requestedTier = VoiceEnhancementTier.VOICE_LOCK_BVC,
                rtfOverloadConsecutiveHops = 5,
            ),
            echoCancelerProbe = { throw RuntimeException("binder unavailable") },
            bvcL1Processor = { _, _, _ ->
                l1Calls += 1
                0.7f
            },
            bvcL2aProcessor = { _, _, _, vp ->
                l2aCalls += 1
                assertNotNull(vp)
                fakeNanos += 8_000_000L // 8 ms per 10 ms hop => RTF = 0.8
                0.9f
            },
            clock = { fakeNanos },
        )

        // Probe failure is handled safely.
        assertFalse(pipeline.hardwareAecAvailable)

        // Without voiceprint, VOICE_LOCK_BVC falls back to STUDIO_AI (L1 slot).
        val hop = sinePcm16(480, amplitude = 0.1f, freqHz = 300f)
        assertEquals(VoiceEnhancementTier.STUDIO_AI, pipeline.activeTier)
        val p1 = pipeline.processCapturePcm16(hop)
        assertEquals(0.7f, p1, 1e-4f)
        assertEquals(1, l1Calls)
        assertEquals(0, l2aCalls)

        // With voiceprint enrolled, L2a runs and sustained RTF=0.8 degrades L2a -> STUDIO_AI.
        pipeline.setVoiceprint(VoiceprintEmbedding.fromFloatArray(floatArrayOf(0.5f, 0.5f, 0.5f, 0.5f)))
        assertEquals(VoiceEnhancementTier.VOICE_LOCK_BVC, pipeline.activeTier)
        repeat(5) {
            hop.position(0)
            pipeline.processCapturePcm16(hop)
        }
        assertEquals(5, l2aCalls)
        assertEquals(VoiceEnhancementTier.STUDIO_AI, pipeline.activeTier)
        assertEquals(VoiceFallbackReason.RTF_OVERLOAD, pipeline.fallbackReason)

        // Redacted telemetry never leaks vector bytes.
        val telemetry = pipeline.redactedTelemetry()
        assertFalse(telemetry.isCloudOnly)
        assertTrue(telemetry.voiceprintEnrolled)
        assertEquals(VoiceEnhancementTier.STUDIO_AI, telemetry.activeTier)
        assertFalse(telemetry.toString().contains("0.5"))

        // Clear voiceprint wipes in-memory enrollment.
        pipeline.clearVoiceprint()
        assertFalse(pipeline.isVoiceprintEnrolled)
    }

    @Test
    fun `HybridVoiceProcessingPipeline sanitizes non-finite denoiser output even when Post-VAD AGC is disabled`() {
        val pipeline = HybridVoiceProcessingPipeline(
            initialConfig = VoiceEnhancementConfig(
                requestedTier = VoiceEnhancementTier.STUDIO_AI,
                postVadAgcEnabled = false,
            ),
            neuralDenoiser = { samples, count, _ ->
                if (count >= 3) {
                    samples[0] = Float.NaN
                    samples[1] = Float.POSITIVE_INFINITY
                    samples[2] = 5.0f
                }
            },
        )
        val buf = floatArrayOf(0.1f, 0.2f, 0.3f, -0.4f)
        pipeline.processCaptureNormalized(buf)
        assertEquals(0.0f, buf[0], 0.0f)
        assertEquals(0.0f, buf[1], 0.0f)
        assertEquals(1.0f, buf[2], 0.0f)
        assertEquals(-0.4f, buf[3], 1e-6f)
    }

    @Test
    fun `HybridVoiceProcessingPipeline bypasses audio untouched in Hi-Res mode`() {
        val pipeline = HybridVoiceProcessingPipeline(
            initialConfig = VoiceEnhancementConfig(
                requestedTier = VoiceEnhancementTier.STUDIO_AI,
                hiResAudioEnabled = true,
            ),
        )
        val buf = sinePcm16(480, amplitude = 0.6f, freqHz = 880f)
        val before = buf.array().copyOf()
        val prob = pipeline.processCapturePcm16(buf)
        assertEquals(0.0f, prob, 0.0f)
        assertArrayEquals(before, buf.array())
        assertEquals(VoiceFallbackReason.HIRES_OR_MUSIC_BYPASS, pipeline.fallbackReason)
    }

    // --- helpers ---

    private fun sampleModelEntry(
        id: String,
        sizeBytes: Long,
        sha256: String,
        mirrors: List<String> = listOf("https://models.example.invalid/mumbo/$id.onnx"),
    ) = VoiceModelEntry(
        id = id,
        displayName = "Synthetic $id",
        family = "synthetic",
        tier = VoiceModelTier.BVC_L1,
        runtime = VoiceModelRuntime.ONNX_RUNTIME,
        format = VoiceModelFormat.ONNX,
        license = "MIT",
        sizeBytes = sizeBytes,
        checksumAlgorithm = "sha256",
        sha256 = sha256,
        mirrorUrls = mirrors,
        sampleRateHz = 48_000,
        hopSamples = 480,
        lookaheadSamples = 0,
        minClientVersion = "0.2.0",
        capabilities = VoiceModelCapabilities(
            requiresFarEndRef = false,
            requiresVoiceprint = false,
            emitsTargetProb = true,
        ),
    )

    private fun sha256Hex(bytes: ByteArray): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.joinToString("") { "%02x".format(it) }
    }

    private fun sinePcm16(samples: Int, amplitude: Float, freqHz: Float): ByteBuffer {
        val buf = ByteBuffer.allocate(samples * 2).order(ByteOrder.LITTLE_ENDIAN)
        for (i in 0 until samples) {
            val v = (sin(2.0 * PI * freqHz * i / 48_000.0) * amplitude).toFloat()
            val pcm = (v * 32767f).toInt().coerceIn(-32768, 32767).toShort()
            buf.putShort(pcm)
        }
        buf.flip()
        return buf
    }

    private fun resolveRepoFixture(relativePath: String): File {
        var dir: File? = File(".").canonicalFile
        repeat(6) {
            val candidate = File(dir, relativePath)
            if (candidate.exists()) return candidate
            dir = dir?.parentFile
        }
        return File(relativePath)
    }

    private class TestAesGcmCipher : VoiceprintCipher {
        private var key: SecretKey? = KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
        var keyDeleted: Boolean = false
            private set

        override fun encrypt(plaintext: ByteArray): ByteArray {
            val activeKey = checkNotNull(key) { "Key deleted" }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, activeKey)
            val iv = cipher.iv
            val enc = cipher.doFinal(plaintext)
            return ByteArrayOutputStream().apply {
                write(iv.size)
                write(iv)
                write(enc)
            }.toByteArray()
        }

        override fun decrypt(ciphertext: ByteArray): ByteArray {
            val activeKey = checkNotNull(key) { "Key deleted" }
            val ivLen = ciphertext[0].toInt() and 0xFF
            val iv = ciphertext.copyOfRange(1, 1 + ivLen)
            val body = ciphertext.copyOfRange(1 + ivLen, ciphertext.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, activeKey, GCMParameterSpec(128, iv))
            return cipher.doFinal(body)
        }

        override fun deleteKey() {
            key = null
            keyDeleted = true
        }
    }
}
