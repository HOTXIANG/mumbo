package com.mumbo.feature.channels

import com.mumbo.core.network.UpdateArch
import com.mumbo.core.network.UpdateArtifact
import com.mumbo.core.network.UpdateArtifactFormat
import com.mumbo.core.network.UpdateChannel
import com.mumbo.core.network.UpdateInstallMode
import com.mumbo.core.network.UpdateManifest
import com.mumbo.core.network.UpdatePlatform
import com.mumbo.feature.channels.ui.UpdateInstallPhase
import com.mumbo.feature.channels.ui.UpdateSheetLayoutMode
import com.mumbo.feature.channels.ui.UpdateSheetPolicy
import com.mumbo.feature.channels.ui.UpdateUiState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UpdateSheetStateTest {

    private fun sampleManifest(
        version: String = "0.2.0",
        channel: UpdateChannel = UpdateChannel.STABLE,
        minSupportedVersion: String? = "0.1.0",
    ): UpdateManifest = UpdateManifest(
        schemaVersion = 1,
        channel = channel,
        version = version,
        tag = if (channel == UpdateChannel.PREVIEW) "preview" else "v$version",
        generatedAt = "2026-12-27T00:00:00Z",
        minSupportedVersion = minSupportedVersion,
        releaseNotesMarkdown = "Synthetic update notes.",
        artifacts = listOf(sampleArtifact()),
    )

    private fun sampleArtifact(): UpdateArtifact = UpdateArtifact(
        platform = UpdatePlatform.ANDROID,
        arch = UpdateArch.ARM64,
        format = UpdateArtifactFormat.APK,
        installMode = UpdateInstallMode.APK_PACKAGE_INSTALLER,
        url = "https://example.invalid/mumbo/mumbo-android-arm64.apk",
        filename = "mumbo-android-arm64.apk",
        sha256 = "1".repeat(64),
        sizeBytes = 41_943_040L,
        minOsVersion = "24",
    )

    @Test
    fun `resolveLayoutMode switches between phone modal sheet and tablet centered dialog with hysteresis`() {
        assertEquals(
            UpdateSheetLayoutMode.PHONE_MODAL_SHEET,
            UpdateSheetPolicy.resolveLayoutMode(widthDp = 412f, currentlySplit = false),
        )
        assertEquals(
            UpdateSheetLayoutMode.PHONE_MODAL_SHEET,
            UpdateSheetPolicy.resolveLayoutMode(widthDp = 601f, currentlySplit = true),
        )
        assertEquals(
            UpdateSheetLayoutMode.TABLET_CENTERED_DIALOG,
            UpdateSheetPolicy.resolveLayoutMode(widthDp = 615f, currentlySplit = true),
        )
        assertEquals(
            UpdateSheetLayoutMode.PHONE_MODAL_SHEET,
            UpdateSheetPolicy.resolveLayoutMode(widthDp = 615f, currentlySplit = false),
        )
        assertEquals(
            UpdateSheetLayoutMode.TABLET_CENTERED_DIALOG,
            UpdateSheetPolicy.resolveLayoutMode(widthDp = 627f, currentlySplit = false),
        )
        assertEquals(
            UpdateSheetLayoutMode.TABLET_CENTERED_DIALOG,
            UpdateSheetPolicy.resolveLayoutMode(widthDp = 1024f, currentlySplit = false),
        )
    }

    @Test
    fun `active call defers unprompted install and updates cta labels`() {
        val available = UpdateUiState(
            phase = UpdateInstallPhase.UPDATE_AVAILABLE,
            manifest = sampleManifest(),
            artifact = sampleArtifact(),
        )
        assertEquals("Download & Install", UpdateSheetPolicy.primaryCtaLabel(available, isVoiceActive = false))
        assertEquals("Download Update", UpdateSheetPolicy.primaryCtaLabel(available, isVoiceActive = true))
        assertEquals("下载更新", UpdateSheetPolicy.primaryCtaLabel(available, isVoiceActive = true, isChinese = true))

        val ready = available.copy(
            phase = UpdateInstallPhase.READY_TO_INSTALL,
            verifiedApkPath = "/cache/updates/mumbo-android-arm64.apk",
            deferredForActiveCall = true,
            canRequestPackageInstalls = true,
        )
        assertTrue(UpdateSheetPolicy.shouldShowActiveCallBanner(ready, isVoiceActive = true))
        assertTrue(UpdateSheetPolicy.shouldShowActiveCallBanner(ready, isVoiceActive = false))
        assertFalse(UpdateSheetPolicy.canInstallNow(ready, isVoiceActive = true, userConfirmedInterruptingCall = false))
        assertTrue(UpdateSheetPolicy.canInstallNow(ready, isVoiceActive = true, userConfirmedInterruptingCall = true))
        assertTrue(UpdateSheetPolicy.canInstallNow(ready, isVoiceActive = false))
        assertEquals("Install After Call", UpdateSheetPolicy.primaryCtaLabel(ready, isVoiceActive = true))
        assertEquals("Install Update", UpdateSheetPolicy.primaryCtaLabel(ready, isVoiceActive = false))
    }

    @Test
    fun `unknown app sources banner and install gating block launch when permission denied`() {
        val state = UpdateUiState(
            phase = UpdateInstallPhase.READY_TO_INSTALL,
            manifest = sampleManifest(),
            artifact = sampleArtifact(),
            verifiedApkPath = "/cache/updates/mumbo-android-arm64.apk",
            canRequestPackageInstalls = false,
        )
        assertTrue(UpdateSheetPolicy.shouldShowUnknownSourcesBanner(state))
        assertFalse(UpdateSheetPolicy.canInstallNow(state, isVoiceActive = false))
        assertEquals("Allow Unknown Apps", UpdateSheetPolicy.primaryCtaLabel(state, isVoiceActive = false))
        assertEquals(
            "允许安装未知应用",
            UpdateSheetPolicy.primaryCtaLabel(state, isVoiceActive = false, isChinese = true),
        )
    }

    @Test
    fun `skipped version suppresses optional updates but never mandatory updates`() {
        assertFalse(
            UpdateSheetPolicy.shouldPromptUpdate(
                manifestVersion = "0.2.0",
                currentVersion = "0.1.0",
                skippedVersion = "0.2.0",
                isMandatory = false,
            ),
        )
        assertTrue(
            UpdateSheetPolicy.shouldPromptUpdate(
                manifestVersion = "0.2.0",
                currentVersion = "0.1.0",
                skippedVersion = "0.2.0",
                isMandatory = true,
            ),
        )
        assertTrue(
            UpdateSheetPolicy.shouldPromptUpdate(
                manifestVersion = "0.2.1",
                currentVersion = "0.1.0",
                skippedVersion = "0.2.0",
                isMandatory = false,
            ),
        )
        assertFalse(
            UpdateSheetPolicy.shouldPromptUpdate(
                manifestVersion = "0.1.0",
                currentVersion = "0.1.0",
                skippedVersion = null,
                isMandatory = false,
            ),
        )

        val optionalUpdate = UpdateUiState(
            phase = UpdateInstallPhase.UPDATE_AVAILABLE,
            isMandatory = false,
        )
        val mandatoryUpdate = optionalUpdate.copy(isMandatory = true)
        assertTrue(UpdateSheetPolicy.shouldShowSkipButton(optionalUpdate))
        assertFalse(UpdateSheetPolicy.shouldShowSkipButton(mandatoryUpdate))
    }

    @Test
    fun `error redaction and custom manifest url validation enforce https hygiene`() {
        val redacted = UpdateSheetPolicy.redactErrorMessage(
            "Failed to load https://user:pass@example.invalid/update-manifest.json?token=abc#sec",
        )
        assertFalse(redacted.contains("pass"))
        assertFalse(redacted.contains("token=abc"))
        assertFalse(redacted.contains("#sec"))
        assertTrue(redacted.contains("https://example.invalid/update-manifest.json"))

        assertNull(UpdateSheetPolicy.validateCustomManifestUrl(""))
        assertNull(UpdateSheetPolicy.validateCustomManifestUrl("https://mirror.example.invalid/mumbo"))
        assertNotNull(UpdateSheetPolicy.validateCustomManifestUrl("http://mirror.example.invalid/mumbo"))
        assertNotNull(UpdateSheetPolicy.validateCustomManifestUrl("https://user:pass@mirror.example.invalid/mumbo"))
        assertNotNull(UpdateSheetPolicy.validateCustomManifestUrl("http://bad.example.invalid", isChinese = true))
    }

    @Test
    fun `relative timestamps and bilingual status summaries format cleanly`() {
        val now = 1_700_000_000_000L
        assertEquals("Never checked", UpdateSheetPolicy.formatRelativeLastChecked(null, now))
        assertEquals("Just now", UpdateSheetPolicy.formatRelativeLastChecked(now - 10_000L, now))
        assertEquals("5 min ago", UpdateSheetPolicy.formatRelativeLastChecked(now - 300_000L, now))
        assertEquals("2 hr ago", UpdateSheetPolicy.formatRelativeLastChecked(now - 7_200_000L, now))
        assertEquals("3 d ago", UpdateSheetPolicy.formatRelativeLastChecked(now - 259_200_000L, now))
        assertEquals("刚刚", UpdateSheetPolicy.formatRelativeLastChecked(now - 5_000L, now, isChinese = true))

        val checking = UpdateUiState(phase = UpdateInstallPhase.CHECKING)
        assertEquals("Checking for updates…", UpdateSheetPolicy.statusSummary(checking))
        assertEquals("正在检查更新…", UpdateSheetPolicy.statusSummary(checking, isChinese = true))

        val downloading = UpdateUiState(phase = UpdateInstallPhase.DOWNLOADING, downloadProgress = 0.42f)
        assertEquals("Downloading update… 42%", UpdateSheetPolicy.statusSummary(downloading))
    }
}
