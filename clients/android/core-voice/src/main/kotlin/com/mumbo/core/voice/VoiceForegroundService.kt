package com.mumbo.core.voice

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * Callback interface allowing the host app to respond to persistent notification controls.
 */
interface VoiceNotificationActionListener {
    fun onToggleMute()
    fun onToggleDeafen()
    fun onDisconnect()
}

/**
 * Foreground service keeping microphone capture, remote audio playout, and optional Android 14+
 * `MediaProjection` screen sharing alive while the user switches apps during a voice session.
 * Started only after joining a channel.
 */
class VoiceForegroundService : Service() {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val coalescer = VoiceNotificationUpdateCoalescer(nowMs = { SystemClock.uptimeMillis() })
    private var pendingFlushRunnable: Runnable? = null

    @Volatile
    private var isStartedForeground: Boolean = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureNotificationChannel(this)
        activeInstance = this
    }

    override fun onDestroy() {
        isStartedForeground = false
        cancelPendingNotificationFlush()
        coalescer.reset()
        if (activeInstance === this) {
            activeInstance = null
        }
        super.onDestroy()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_TOGGLE_MUTE -> {
                actionListener?.onToggleMute()
                return START_NOT_STICKY
            }

            ACTION_TOGGLE_DEAFEN -> {
                actionListener?.onToggleDeafen()
                return START_NOT_STICKY
            }

            ACTION_DISCONNECT -> {
                screenShareGuard.reset()
                isStartedForeground = false
                cancelPendingNotificationFlush()
                coalescer.reset()
                if (activeInstance === this) {
                    activeInstance = null
                }
                actionListener?.onDisconnect()
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_STOP_MEDIA_PROJECTION -> {
                screenShareGuard.reset()
                cancelPendingNotificationFlush()
                val input = readNotificationInput(intent, forceScreenSharing = false)
                val presentation = coalescer.recordEmitted(input)
                val notification = buildNotification(presentation)
                ServiceCompat.startForeground(
                    this,
                    NOTIFICATION_ID,
                    notification,
                    resolveServiceType(includeMediaProjection = false),
                )
                isStartedForeground = true
                return START_NOT_STICKY
            }

            ACTION_START_MEDIA_PROJECTION -> {
                cancelPendingNotificationFlush()
                val input = readNotificationInput(intent, forceScreenSharing = true)
                val presentation = coalescer.recordEmitted(input)
                val notification = buildNotification(presentation)
                val serviceType = resolveServiceType(includeMediaProjection = true)
                ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, serviceType)
                isStartedForeground = true
                val hasMediaProjectionType =
                    Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
                        (serviceType and ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION) != 0
                screenShareGuard.onForegroundServiceStarted(hasMediaProjectionType)
                mediaProjectionStartedListener?.invoke()
                return START_NOT_STICKY
            }

            ACTION_STOP -> {
                screenShareGuard.reset()
                isStartedForeground = false
                cancelPendingNotificationFlush()
                coalescer.reset()
                if (activeInstance === this) {
                    activeInstance = null
                }
                ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_START_OR_UPDATE, null -> {
                cancelPendingNotificationFlush()
                val input = readNotificationInput(intent)
                val presentation = coalescer.recordEmitted(input)
                val notification = buildNotification(presentation)
                val serviceType = resolveServiceType(includeMediaProjection = input.isScreenSharing)
                ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, serviceType)
                isStartedForeground = true
            }
        }
        return START_NOT_STICKY
    }

    private fun enqueueInProcessNotificationUpdate(input: VoiceNotificationInput) {
        when (val decision = coalescer.submit(input)) {
            is VoiceNotificationUpdateDecision.Drop -> {
                if (!coalescer.hasPendingUpdate()) {
                    cancelPendingNotificationFlush()
                }
            }

            is VoiceNotificationUpdateDecision.EmitNow -> {
                cancelPendingNotificationFlush()
                postNotification(decision.presentation)
            }

            is VoiceNotificationUpdateDecision.Defer -> {
                schedulePendingNotificationFlush(decision.delayMs)
            }
        }
    }

    private fun schedulePendingNotificationFlush(delayMs: Long) {
        cancelPendingNotificationFlush()
        val runnable = object : Runnable {
            override fun run() {
                pendingFlushRunnable = null
                if (!isStartedForeground || activeInstance !== this@VoiceForegroundService) return
                val remainingMs = coalescer.pendingDelayMs() ?: return
                if (remainingMs > 0L) {
                    schedulePendingNotificationFlush(remainingMs)
                    return
                }
                val emitted = coalescer.flushPending() ?: return
                postNotification(emitted.presentation)
            }
        }
        pendingFlushRunnable = runnable
        mainHandler.postDelayed(runnable, delayMs.coerceAtLeast(1L))
    }

    private fun cancelPendingNotificationFlush() {
        val pending = pendingFlushRunnable ?: return
        pendingFlushRunnable = null
        mainHandler.removeCallbacks(pending)
    }

    private fun postNotification(presentation: VoiceNotificationPresentation) {
        val manager = getSystemService(NotificationManager::class.java) ?: return
        val notification = buildNotification(presentation)
        try {
            manager.notify(NOTIFICATION_ID, notification)
        } catch (_: SecurityException) {
            // POST_NOTIFICATIONS may be revoked on Android 13+; keep the voice session running.
        }
    }

    private fun resolveServiceType(includeMediaProjection: Boolean): Int {
        var type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
        } else {
            0
        }
        if (includeMediaProjection && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
        }
        return type
    }

    private fun buildNotification(presentation: VoiceNotificationPresentation): Notification {
        val contentIntent = packageManager
            .getLaunchIntentForPackage(packageName)
            ?.let { launchIntent ->
                PendingIntent.getActivity(
                    this,
                    0,
                    launchIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            }

        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(VoiceNotificationIconRenderer.smallIconResId(presentation.state))
            .setLargeIcon(VoiceNotificationIconRenderer.getLargeIcon(this, presentation.state))
            .setContentTitle("Mumbo Voice Active")
            .setContentText(presentation.statusText)
            .setColorized(false)
            .setOngoing(true)
            .setSilent(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setContentIntent(contentIntent)
            .addAction(0, presentation.muteActionLabel, serviceActionPendingIntent(ACTION_TOGGLE_MUTE, 1))
            .addAction(0, presentation.deafenActionLabel, serviceActionPendingIntent(ACTION_TOGGLE_DEAFEN, 2))
            .addAction(0, "Disconnect", serviceActionPendingIntent(ACTION_DISCONNECT, 3))

        val accentRgb = presentation.accentColorRgb
        if (accentRgb != null) {
            builder.setColor(0xFF000000.toInt() or accentRgb)
        }

        return builder.build()
    }

    private fun serviceActionPendingIntent(action: String, requestCode: Int): PendingIntent {
        val intent = Intent(this, VoiceForegroundService::class.java).apply {
            this.action = action
        }
        return PendingIntent.getService(
            this,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    companion object {
        const val CHANNEL_ID = "mumbo_voice_session"
        const val NOTIFICATION_ID = 1001

        const val ACTION_START_OR_UPDATE = "com.mumbo.core.voice.START_OR_UPDATE"
        const val ACTION_START_MEDIA_PROJECTION = "com.mumbo.core.voice.START_MEDIA_PROJECTION"
        const val ACTION_STOP_MEDIA_PROJECTION = "com.mumbo.core.voice.STOP_MEDIA_PROJECTION"
        const val ACTION_STOP = "com.mumbo.core.voice.STOP"
        const val ACTION_TOGGLE_MUTE = "com.mumbo.core.voice.TOGGLE_MUTE"
        const val ACTION_TOGGLE_DEAFEN = "com.mumbo.core.voice.TOGGLE_DEAFEN"
        const val ACTION_DISCONNECT = "com.mumbo.core.voice.DISCONNECT"

        private const val EXTRA_ROOM_NAME = "room_name"
        private const val EXTRA_IS_MUTED = "is_muted"
        private const val EXTRA_IS_DEAFENED = "is_deafened"
        private const val EXTRA_IS_SCREEN_SHARING = "is_screen_sharing"
        private const val EXTRA_IS_SPEAKING = "is_speaking"
        private const val EXTRA_IS_SERVER_MUTED = "is_server_muted"
        private const val EXTRA_IS_SERVER_DEAFENED = "is_server_deafened"

        @Volatile
        private var activeInstance: VoiceForegroundService? = null

        /** Strict 3-step guard enforcing Android 14+ MediaProjection authorization order. */
        val screenShareGuard: ScreenShareStateMachine = ScreenShareStateMachine()

        @Volatile
        var actionListener: VoiceNotificationActionListener? = null

        @Volatile
        var mediaProjectionStartedListener: (() -> Unit)? = null

        fun startOrUpdate(
            context: Context,
            roomName: String,
            isMuted: Boolean,
            isDeafened: Boolean,
            isScreenSharing: Boolean = false,
            isLocalSpeaking: Boolean = false,
            isServerMuted: Boolean = false,
            isServerDeafened: Boolean = false,
        ) {
            val input = VoiceNotificationInput(
                roomName = roomName,
                isMuted = isMuted,
                isDeafened = isDeafened,
                isServerMuted = isServerMuted,
                isServerDeafened = isServerDeafened,
                isLocalSpeaking = isLocalSpeaking,
                isScreenSharing = isScreenSharing,
            )
            val instance = activeInstance
            if (instance != null && instance.isStartedForeground) {
                if (Looper.myLooper() == Looper.getMainLooper()) {
                    instance.enqueueInProcessNotificationUpdate(input)
                } else {
                    instance.mainHandler.post {
                        if (activeInstance === instance && instance.isStartedForeground) {
                            instance.enqueueInProcessNotificationUpdate(input)
                        }
                    }
                }
                return
            }
            val intent = Intent(context, VoiceForegroundService::class.java).apply {
                action = ACTION_START_OR_UPDATE
                putNotificationInputExtras(this, input)
            }
            ContextCompat.startForegroundService(context, intent)
        }

        /**
         * Step 2 of Android 14+ MediaProjection flow: upgrades the foreground service to include
         * `FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION` after [screenShareGuard.onProjectionAuthorized].
         */
        fun startForMediaProjection(
            context: Context,
            roomName: String,
            isMuted: Boolean,
            isDeafened: Boolean,
        ) {
            if (screenShareGuard.step != ScreenShareStep.AUTHORIZED) {
                throw SecurityException(
                    "MediaProjection authorization must be recorded before starting foreground service.",
                )
            }
            val intent = Intent(context, VoiceForegroundService::class.java).apply {
                action = ACTION_START_MEDIA_PROJECTION
                putExtra(EXTRA_ROOM_NAME, roomName)
                putExtra(EXTRA_IS_MUTED, isMuted)
                putExtra(EXTRA_IS_DEAFENED, isDeafened)
            }
            ContextCompat.startForegroundService(context, intent)
        }

        fun stopMediaProjection(
            context: Context,
            roomName: String,
            isMuted: Boolean,
            isDeafened: Boolean,
        ) {
            screenShareGuard.reset()
            val intent = Intent(context, VoiceForegroundService::class.java).apply {
                action = ACTION_STOP_MEDIA_PROJECTION
                putExtra(EXTRA_ROOM_NAME, roomName)
                putExtra(EXTRA_IS_MUTED, isMuted)
                putExtra(EXTRA_IS_DEAFENED, isDeafened)
            }
            ContextCompat.startForegroundService(context, intent)
        }

        fun stop(context: Context) {
            screenShareGuard.reset()
            val instance = activeInstance
            if (instance != null) {
                instance.isStartedForeground = false
                if (activeInstance === instance) {
                    activeInstance = null
                }
                if (Looper.myLooper() == Looper.getMainLooper()) {
                    instance.cancelPendingNotificationFlush()
                    instance.coalescer.reset()
                } else {
                    instance.mainHandler.post {
                        instance.cancelPendingNotificationFlush()
                        instance.coalescer.reset()
                    }
                }
            }
            val intent = Intent(context, VoiceForegroundService::class.java).apply {
                action = ACTION_STOP
            }
            context.stopService(intent)
        }

        private fun putNotificationInputExtras(intent: Intent, input: VoiceNotificationInput) {
            intent.putExtra(EXTRA_ROOM_NAME, input.roomName)
            intent.putExtra(EXTRA_IS_MUTED, input.isMuted)
            intent.putExtra(EXTRA_IS_DEAFENED, input.isDeafened)
            intent.putExtra(EXTRA_IS_SCREEN_SHARING, input.isScreenSharing)
            intent.putExtra(EXTRA_IS_SPEAKING, input.isLocalSpeaking)
            intent.putExtra(EXTRA_IS_SERVER_MUTED, input.isServerMuted)
            intent.putExtra(EXTRA_IS_SERVER_DEAFENED, input.isServerDeafened)
        }

        private fun readNotificationInput(
            intent: Intent?,
            forceScreenSharing: Boolean? = null,
        ): VoiceNotificationInput {
            val roomName = intent?.getStringExtra(EXTRA_ROOM_NAME)
                ?.trim()
                ?.ifEmpty { DEFAULT_VOICE_ROOM_NAME }
                ?: DEFAULT_VOICE_ROOM_NAME
            return VoiceNotificationInput(
                roomName = roomName,
                isMuted = intent?.getBooleanExtra(EXTRA_IS_MUTED, false) ?: false,
                isDeafened = intent?.getBooleanExtra(EXTRA_IS_DEAFENED, false) ?: false,
                isServerMuted = intent?.getBooleanExtra(EXTRA_IS_SERVER_MUTED, false) ?: false,
                isServerDeafened = intent?.getBooleanExtra(EXTRA_IS_SERVER_DEAFENED, false) ?: false,
                isLocalSpeaking = intent?.getBooleanExtra(EXTRA_IS_SPEAKING, false) ?: false,
                isScreenSharing = forceScreenSharing
                    ?: (intent?.getBooleanExtra(EXTRA_IS_SCREEN_SHARING, false) ?: false),
            )
        }

        private fun ensureNotificationChannel(context: Context) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val manager = context.getSystemService(NotificationManager::class.java) ?: return
                if (manager.getNotificationChannel(CHANNEL_ID) != null) return
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "Voice Session",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "Shows controls while connected to a Mumbo voice channel."
                }
                manager.createNotificationChannel(channel)
            }
        }
    }
}
