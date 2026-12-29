package com.mumbo.android

import android.app.Application
import com.mumbo.android.auth.AndroidKeyStoreSessionCredentialStore
import com.mumbo.android.update.ApkInstallHelper
import com.mumbo.core.network.AppUpdateService
import com.mumbo.core.network.SessionCredentialStore
import com.mumbo.core.voice.LiveKitVoiceTransport
import com.mumbo.core.voice.VoiceTransport
import com.mumbo.feature.channels.SharedBitmapCacheRegistry

class MumboApplication : Application() {
    val voiceTransport: VoiceTransport by lazy {
        LiveKitVoiceTransport(applicationContext)
    }

    val appUpdateService: AppUpdateService by lazy {
        AppUpdateService()
    }

    val apkInstallHelper: ApkInstallHelper by lazy {
        ApkInstallHelper(applicationContext)
    }

    val sessionCredentialStore: SessionCredentialStore by lazy {
        AndroidKeyStoreSessionCredentialStore.fromContext(applicationContext)
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        SharedBitmapCacheRegistry.trimMemory(level)
    }

    override fun onLowMemory() {
        super.onLowMemory()
        SharedBitmapCacheRegistry.clearAll()
    }
}
