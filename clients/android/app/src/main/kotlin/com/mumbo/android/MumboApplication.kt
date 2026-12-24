package com.mumbo.android

import android.app.Application
import com.mumbo.core.voice.LiveKitVoiceTransport
import com.mumbo.core.voice.VoiceTransport

class MumboApplication : Application() {
    val voiceTransport: VoiceTransport by lazy {
        LiveKitVoiceTransport(applicationContext)
    }
}
