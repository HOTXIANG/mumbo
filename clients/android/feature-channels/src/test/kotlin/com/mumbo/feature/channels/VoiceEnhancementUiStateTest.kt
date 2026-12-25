package com.mumbo.feature.channels

import com.mumbo.core.voice.LocalVoiceprintStore
import com.mumbo.core.voice.RedactedVoiceTelemetry
import com.mumbo.core.voice.ThermalLevel
import com.mumbo.core.voice.VoiceChannelAudioProfile
import com.mumbo.core.voice.VoiceEnhancementTier
import com.mumbo.core.voice.VoiceFallbackReason
import com.mumbo.core.voice.VoiceModelCapabilities
import com.mumbo.core.voice.VoiceModelDownloadProgress
import com.mumbo.core.voice.VoiceModelDownloadResult
import com.mumbo.core.voice.VoiceModelEntry
import com.mumbo.core.voice.VoiceModelFormat
import com.mumbo.core.voice.VoiceModelRuntime
import com.mumbo.core.voice.VoiceModelTier
import com.mumbo.core.voice.VoiceprintCipher
import com.mumbo.feature.channels.ui.LocalVoiceprintMetadata
import com.mumbo.feature.channels.ui.MicPermissionState
import com.mumbo.feature.channels.ui.MirrorValidationResult
import com.mumbo.feature.channels.ui.VoiceEnhancementSettingsUiState
import com.mumbo.feature.channels.ui.VoiceEnhancementTierBadge
import com.mumbo.feature.channels.ui.VoiceEnhancementUiFormatting
import com.mumbo.feature.channels.ui.VoiceModelUiItem
import com.mumbo.feature.channels.ui.VoiceModelUiStatus
import com.mumbo.feature.channels.ui.VoiceprintEnrollmentController
import com.mumbo.feature.channels.ui.VoiceprintEnrollmentPhase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class VoiceEnhancementUiStateTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun `tierBadge maps all 5 tiers across ready missing voiceprint and bypass states`() {
        assertEquals(
            VoiceEnhancementTierBadge.BUILTIN,
            VoiceEnhancementUiFormatting.tierBadge(
                tier = VoiceEnhancementTier.OFF,
                isBypassedForHiRes = true,
                hasRequiredModels = false,
                hasLocalVoiceprint = false,
            ),
        )
        assertEquals(
            VoiceEnhancementTierBadge.BUILTIN,
            VoiceEnhancementUiFormatting.tierBadge(
                tier = VoiceEnhancementTier.STANDARD,
                isBypassedForHiRes = false,
                hasRequiredModels = false,
                hasLocalVoiceprint = false,
            ),
        )
        assertEquals(
            VoiceEnhancementTierBadge.BYPASSED_HIRES,
            VoiceEnhancementUiFormatting.tierBadge(
                tier = VoiceEnhancementTier.VOICE_LOCK_BVC,
                isBypassedForHiRes = true,
                hasRequiredModels = true,
                hasLocalVoiceprint = true,
            ),
        )
        assertEquals(
            VoiceEnhancementTierBadge.NOT_DOWNLOADED,
            VoiceEnhancementUiFormatting.tierBadge(
                tier = VoiceEnhancementTier.STUDIO_AI,
                isBypassedForHiRes = false,
                hasRequiredModels = false,
                hasLocalVoiceprint = false,
            ),
        )
        assertEquals(
            VoiceEnhancementTierBadge.READY,
            VoiceEnhancementUiFormatting.tierBadge(
                tier = VoiceEnhancementTier.STUDIO_AI,
                isBypassedForHiRes = false,
                hasRequiredModels = true,
                hasLocalVoiceprint = false,
            ),
        )
        assertEquals(
            VoiceEnhancementTierBadge.VOICEPRINT_REQUIRED,
            VoiceEnhancementUiFormatting.tierBadge(
                tier = VoiceEnhancementTier.VOICE_LOCK_BVC,
                isBypassedForHiRes = false,
                hasRequiredModels = true,
                hasLocalVoiceprint = false,
            ),
        )
        assertEquals(
            VoiceEnhancementTierBadge.READY,
            VoiceEnhancementUiFormatting.tierBadge(
                tier = VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE,
                isBypassedForHiRes = false,
                hasRequiredModels = true,
                hasLocalVoiceprint = true,
            ),
        )
        assertEquals(
            VoiceEnhancementTierBadge.DEGRADED_FALLBACK,
            VoiceEnhancementUiFormatting.tierBadge(
                tier = VoiceEnhancementTier.VOICE_LOCK_BVC,
                isBypassedForHiRes = false,
                hasRequiredModels = true,
                hasLocalVoiceprint = true,
                isDegradedForTier = true,
            ),
        )
    }

    @Test
    fun `hiRes bypass preserves requested tier and blocks selection changes`() {
        val state = VoiceEnhancementSettingsUiState(
            requestedTier = VoiceEnhancementTier.VOICE_LOCK_BVC,
            channelProfile = VoiceChannelAudioProfile.MUSIC_HIFI,
            hiResAudioEnabled = false,
        )
        assertTrue(state.isBypassedForHiRes)
        assertFalse(state.isDegraded)
        assertEquals(VoiceFallbackReason.HIRES_OR_MUSIC_BYPASS, state.effectiveFallbackReason)

        val updated = VoiceEnhancementUiFormatting.applySelectTier(state, VoiceEnhancementTier.STUDIO_AI)
        assertEquals(VoiceEnhancementTier.VOICE_LOCK_BVC, updated.requestedTier)
        assertEquals(VoiceEnhancementTierBadge.BYPASSED_HIRES, state.badgeFor(VoiceEnhancementTier.STUDIO_AI))
    }

    @Test
    fun `rtf and thermal degradation banners surface cleanly and allow keep standard`() {
        val rtfTelemetry = RedactedVoiceTelemetry(
            requestedTier = VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE,
            activeTier = VoiceEnhancementTier.STANDARD,
            fallbackReason = VoiceFallbackReason.RTF_OVERLOAD,
            rtfEma = 0.64,
            thermalLevel = ThermalLevel.MODERATE,
            voiceprintEnrolled = true,
            hardwareAecAvailable = true,
            processedHopCount = 120L,
            downgradeCount = 1L,
            errorCount = 0L,
        )
        val rtfState = VoiceEnhancementSettingsUiState(
            requestedTier = VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE,
            telemetry = rtfTelemetry,
        )
        assertTrue(rtfState.showDegradedBanner)
        assertTrue(
            VoiceEnhancementUiFormatting.degradedBannerHeadline(
                rtfState.effectiveFallbackReason,
                rtfState.effectiveThermalLevel,
            ).contains("RTF > 0.5"),
        )
        assertTrue(
            VoiceEnhancementUiFormatting.degradedBannerBody(
                rtfState.effectiveFallbackReason,
                rtfTelemetry.rtfEma,
                rtfState.effectiveThermalLevel,
            ).contains("0.64"),
        )

        val keptStandard = VoiceEnhancementUiFormatting.applyKeepStandard(rtfState)
        assertEquals(VoiceEnhancementTier.STANDARD, keptStandard.requestedTier)
        assertTrue(keptStandard.dismissedDegradedBanner)

        val thermalState = VoiceEnhancementSettingsUiState(
            requestedTier = VoiceEnhancementTier.STUDIO_AI,
            thermalLevel = ThermalLevel.SEVERE,
        )
        assertTrue(thermalState.isThermalThrottled)
        assertTrue(thermalState.showDegradedBanner)
        assertTrue(
            VoiceEnhancementUiFormatting.degradedBannerHeadline(
                thermalState.effectiveFallbackReason,
                thermalState.effectiveThermalLevel,
            ).contains("Thermal Throttle"),
        )
    }

    @Test
    fun `mobile constraint hint only appears on constrained neural tiers`() {
        assertNull(VoiceEnhancementUiFormatting.tierMobileConstraintHint(VoiceEnhancementTier.STANDARD, true))
        assertNull(VoiceEnhancementUiFormatting.tierMobileConstraintHint(VoiceEnhancementTier.OFF, true))
        assertNull(VoiceEnhancementUiFormatting.tierMobileConstraintHint(VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE, false))
        assertNotNull(VoiceEnhancementUiFormatting.tierMobileConstraintHint(VoiceEnhancementTier.VOICE_ISOLATION_PRO_TSE, true))
        assertNotNull(VoiceEnhancementUiFormatting.tierMobileConstraintHint(VoiceEnhancementTier.VOICE_LOCK_BVC, true))
        assertNotNull(VoiceEnhancementUiFormatting.tierMobileConstraintHint(VoiceEnhancementTier.STUDIO_AI, true))
    }

    @Test
    fun `requiredModelsInstalled and cache usage reflect catalog download status`() {
        val stdModel = sampleModel("deepfilternet3.standard.48k", VoiceModelTier.STANDARD, 8_000_000L)
        val vadModel = sampleModel("silero.vad.v5", VoiceModelTier.BVC_L1, 2_000_000L)
        val l2aModel = sampleModel("bvc.speaker.campplus.v1", VoiceModelTier.BVC_L2A, 29_000_000L)
        val builtinModel = sampleModel("rnnoise.builtin.v1", VoiceModelTier.FALLBACK_BUILTIN, 87_000L, bundled = true)

        val state = VoiceEnhancementSettingsUiState(
            models = listOf(
                VoiceModelUiItem(builtinModel, VoiceModelUiStatus.Builtin),
                VoiceModelUiItem(stdModel, VoiceModelUiStatus.Installed(sha256Verified = true)),
                VoiceModelUiItem(vadModel, VoiceModelUiStatus.Installed(sha256Verified = true)),
                VoiceModelUiItem(l2aModel, VoiceModelUiStatus.NotDownloaded),
            ),
        )
        assertTrue(state.hasRequiredModelsFor(VoiceEnhancementTier.STUDIO_AI))
        assertFalse(state.hasRequiredModelsFor(VoiceEnhancementTier.VOICE_LOCK_BVC))
        assertEquals(10_000_000L, state.totalCacheUsageBytes)
        assertEquals("10.0 MB", VoiceEnhancementUiFormatting.formattedByteCount(state.totalCacheUsageBytes))
    }

    @Test
    fun `mirror url validation rejects http userinfo and whitespace and accepts https`() {
        assertTrue(VoiceEnhancementUiFormatting.validateMirrorUrlDraft("").let {
            it is MirrorValidationResult.Valid && it.normalizedUrl.isEmpty()
        })
        assertTrue(
            VoiceEnhancementUiFormatting.validateMirrorUrlDraft("https://models.example.invalid/mumbo/voice/v1/")
                is MirrorValidationResult.Valid,
        )
        assertTrue(
            VoiceEnhancementUiFormatting.validateMirrorUrlDraft("http://models.example.invalid/mumbo/voice/v1/")
                is MirrorValidationResult.Invalid,
        )
        assertTrue(
            VoiceEnhancementUiFormatting.validateMirrorUrlDraft("https://user:pass@models.example.invalid/v1/")
                is MirrorValidationResult.Invalid,
        )
        assertTrue(
            VoiceEnhancementUiFormatting.validateMirrorUrlDraft("https://models.example.invalid/has space/")
                is MirrorValidationResult.Invalid,
        )

        val initial = VoiceEnhancementSettingsUiState()
        val applied = VoiceEnhancementUiFormatting.applyMirrorDraft(initial, "http://insecure.example.invalid/")
        assertNotNull(applied.mirrorValidationError)
        assertEquals("", applied.mirrorUrl)
        val reset = VoiceEnhancementUiFormatting.applyResetMirror(applied)
        assertNull(reset.mirrorValidationError)
        assertEquals("", reset.mirrorDraft)
    }

    @Test
    fun `download progress and result map cleanly to UI statuses`() {
        val progress = VoiceEnhancementUiFormatting.statusFromDownloadProgress(
            VoiceModelDownloadProgress("silero.vad.v5", bytesDownloaded = 500L, totalBytes = 1_000L, mirrorIndex = 0),
        )
        assertEquals(0.5f, progress.progress, 1e-4f)
        assertEquals("Downloading 50%", progress.displayLabel)

        val installed = VoiceEnhancementUiFormatting.statusFromDownloadResult(
            VoiceModelDownloadResult.Installed(
                modelId = "silero.vad.v5",
                file = File("silero.vad.v5.onnx"),
                sha256 = "a".repeat(64),
                sizeBytes = 1_000L,
                mirrorIndex = 0,
            ),
        )
        assertEquals("Ready (SHA-256 Verified)", installed.displayLabel)

        val failed = VoiceEnhancementUiFormatting.statusFromDownloadResult(
            VoiceModelDownloadResult.Failed("silero.vad.v5", "sha256_mismatch", "SHA-256 mismatch"),
        )
        assertTrue(failed is VoiceModelUiStatus.Failed)
        assertEquals("Download Failed", failed.displayLabel)
    }

    @Test
    fun `voiceprint summary never leaks raw embedding data`() {
        val notEnrolled = VoiceEnhancementUiFormatting.voiceprintStatusSummary(null, hasLocalVoiceprint = false)
        assertTrue(notEnrolled.contains("noBackupFilesDir"))
        assertTrue(notEnrolled.contains("never uploaded"))

        val metadata = LocalVoiceprintMetadata(enrolledDurationSeconds = 6.4, enrolledAtEpochMs = 0L)
        val enrolled = VoiceEnhancementUiFormatting.voiceprintStatusSummary(metadata, hasLocalVoiceprint = true)
        assertTrue(enrolled.contains("6.4s"))
        assertTrue(enrolled.contains("noBackupFilesDir"))
        assertTrue(metadata.toString().contains("redacted"))
    }

    @Test
    fun `enrollment controller rejects denied and restricted mic permissions with fallback text`() {
        val controller = VoiceprintEnrollmentController()
        val deniedSnap = controller.updatePermissionState(MicPermissionState.DENIED)
        assertFalse(deniedSnap.canStart)
        assertEquals(VoiceprintEnrollmentController.PERMISSION_DENIED_FALLBACK_MESSAGE, deniedSnap.permissionErrorMessage)
        assertTrue(deniedSnap.permissionErrorMessage!!.contains("Standard fallback"))
        assertFalse(controller.startRecording())
        assertTrue(controller.snapshot().phase is VoiceprintEnrollmentPhase.Failed)

        val restrictedSnap = controller.updatePermissionState(MicPermissionState.RESTRICTED)
        assertFalse(restrictedSnap.canStart)
        assertEquals(VoiceprintEnrollmentController.PERMISSION_RESTRICTED_FALLBACK_MESSAGE, restrictedSnap.permissionErrorMessage)
    }

    @Test
    fun `enrollment controller handles snr warning early finish auto-complete and buffer cleanup`() {
        val controller = VoiceprintEnrollmentController()
        controller.updatePermissionState(MicPermissionState.GRANTED)
        assertTrue(controller.startRecording())

        // High ambient noise should emit warning and NOT accumulate speech duration
        assertFalse(
            controller.ingestSample(
                normalizedLevel = 0.5f,
                deltaSeconds = 1.0,
                ambientNoiseFloor = 0.6f,
                pcmChunk = floatArrayOf(0.5f, -0.4f),
            ),
        )
        assertNotNull(controller.snapshot().snrWarningMessage)
        assertEquals(0.0, controller.snapshot().accumulatedSpeechSeconds, 1e-6)

        // Too short (< 5s) must fail and wipe buffer
        controller.ingestSample(normalizedLevel = 0.4f, deltaSeconds = 2.0, pcmChunk = floatArrayOf(0.3f, 0.2f))
        assertFalse(controller.snapshot().canCompleteEarly)
        assertNull(controller.completeEnrollment(voiceprintStore = null))
        assertTrue(controller.snapshot().phase is VoiceprintEnrollmentPhase.Failed)
        assertTrue(controller.isTransientBufferAllZero())

        // Cancel during recording immediately wipes transient PCM buffer
        assertTrue(controller.startRecording())
        controller.ingestSample(normalizedLevel = 0.4f, deltaSeconds = 3.0, pcmChunk = floatArrayOf(0.7f, -0.6f))
        assertTrue(controller.snapshot().hasBufferedSamples)
        controller.cancel()
        assertFalse(controller.snapshot().hasBufferedSamples)
        assertTrue(controller.isTransientBufferAllZero())
        assertEquals(VoiceprintEnrollmentPhase.Intro, controller.snapshot().phase)
    }

    @Test
    fun `enrollment controller persists encrypted voiceprint via LocalVoiceprintStore and wipes buffer`() {
        val storeDir = tempFolder.newFolder("voiceprint")
        val cipher = FakeXorVoiceprintCipher()
        val store = LocalVoiceprintStore(voiceprintDir = storeDir, cipher = cipher)

        val controller = VoiceprintEnrollmentController()
        controller.updatePermissionState(MicPermissionState.GRANTED)
        assertTrue(controller.startRecording())

        val chunk = FloatArray(16) { idx -> if (idx % 2 == 0) 0.4f else -0.35f }
        repeat(10) { step ->
            val reachedMax = controller.ingestSample(
                normalizedLevel = 0.45f,
                deltaSeconds = 1.0,
                ambientNoiseFloor = 0.05f,
                pcmChunk = chunk,
            )
            assertEquals(step == 9, reachedMax)
        }

        val duration = controller.completeEnrollment(store)
        assertNotNull(duration)
        assertEquals(10.0, duration!!, 1e-6)
        assertTrue(controller.snapshot().phase is VoiceprintEnrollmentPhase.Completed)
        assertTrue(controller.isTransientBufferAllZero())
        assertTrue(store.exists())

        val loaded = store.load()
        assertNotNull(loaded)
        assertEquals(VoiceprintEnrollmentController.EMBEDDING_DIMENSION, loaded!!.dimension)
        loaded.zeroize()
        assertTrue(store.clear())
        assertFalse(store.exists())
    }

    private fun sampleModel(
        id: String,
        tier: VoiceModelTier,
        sizeBytes: Long,
        bundled: Boolean = false,
    ): VoiceModelEntry = VoiceModelEntry(
        id = id,
        displayName = id,
        family = "test",
        tier = tier,
        runtime = VoiceModelRuntime.ONNX_RUNTIME,
        format = VoiceModelFormat.ONNX,
        license = "Apache-2.0",
        sizeBytes = sizeBytes,
        checksumAlgorithm = "sha256",
        sha256 = "0".repeat(64),
        mirrorUrls = listOf("https://models.example.invalid/mumbo/voice/v1/$id.onnx"),
        sampleRateHz = 48_000,
        hopSamples = 480,
        lookaheadSamples = 0,
        minClientVersion = "0.1.0",
        capabilities = VoiceModelCapabilities(
            requiresFarEndRef = false,
            requiresVoiceprint = tier == VoiceModelTier.BVC_L2A || tier == VoiceModelTier.BVC_L2B_TSE,
            emitsTargetProb = true,
            supportsStreaming = true,
            requiresResamplingAdapter = false,
            localOnly = true,
            bundledBuiltin = bundled,
        ),
    )

    private class FakeXorVoiceprintCipher : VoiceprintCipher {
        override fun encrypt(plaintext: ByteArray): ByteArray =
            ByteArray(plaintext.size) { i -> (plaintext[i].toInt() xor 0x5A).toByte() }

        override fun decrypt(ciphertext: ByteArray): ByteArray =
            ByteArray(ciphertext.size) { i -> (ciphertext[i].toInt() xor 0x5A).toByte() }
    }
}
