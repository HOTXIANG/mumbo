package com.mumbo.android

import android.app.Application
import com.mumbo.core.voice.LiveKitVoiceTransport
import com.mumbo.core.voice.VoiceTransport
import com.mumbo.feature.channels.SharedBitmapCacheRegistry

class MumboApplication : Application() {
    val voiceTransport: VoiceTransport by lazy {
        LiveKitVoiceTransport(applicationContext)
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
