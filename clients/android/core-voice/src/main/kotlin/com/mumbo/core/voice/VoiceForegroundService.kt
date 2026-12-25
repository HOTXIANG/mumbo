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
import android.os.IBinder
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

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureNotificationChannel(this)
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
                actionListener?.onDisconnect()
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_STOP_MEDIA_PROJECTION -> {
                screenShareGuard.reset()
                val roomName = intent.getStringExtra(EXTRA_ROOM_NAME) ?: "Voice Channel"
                val isMuted = intent.getBooleanExtra(EXTRA_IS_MUTED, false)
                val isDeafened = intent.getBooleanExtra(EXTRA_IS_DEAFENED, false)
                val notification = buildNotification(
                    roomName = roomName,
                    isMuted = isMuted,
                    isDeafened = isDeafened,
                    isScreenSharing = false,
                )
                ServiceCompat.startForeground(
                    this,
                    NOTIFICATION_ID,
                    notification,
                    resolveServiceType(includeMediaProjection = false),
                )
                return START_NOT_STICKY
            }

            ACTION_START_MEDIA_PROJECTION -> {
                val roomName = intent.getStringExtra(EXTRA_ROOM_NAME) ?: "Voice Channel"
                val isMuted = intent.getBooleanExtra(EXTRA_IS_MUTED, false)
                val isDeafened = intent.getBooleanExtra(EXTRA_IS_DEAFENED, false)
                val notification = buildNotification(
                    roomName = roomName,
                    isMuted = isMuted,
                    isDeafened = isDeafened,
                    isScreenSharing = true,
                )
                val serviceType = resolveServiceType(includeMediaProjection = true)
                ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, serviceType)
                val hasMediaProjectionType =
                    Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
                        (serviceType and ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION) != 0
                screenShareGuard.onForegroundServiceStarted(hasMediaProjectionType)
                mediaProjectionStartedListener?.invoke()
                return START_NOT_STICKY
            }

            ACTION_STOP -> {
                screenShareGuard.reset()
                ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }

            ACTION_START_OR_UPDATE, null -> {
                val roomName = intent?.getStringExtra(EXTRA_ROOM_NAME) ?: "Voice Channel"
                val isMuted = intent?.getBooleanExtra(EXTRA_IS_MUTED, false) ?: false
                val isDeafened = intent?.getBooleanExtra(EXTRA_IS_DEAFENED, false) ?: false
                val isScreenSharing = intent?.getBooleanExtra(EXTRA_IS_SCREEN_SHARING, false) ?: false
                val notification = buildNotification(
                    roomName = roomName,
                    isMuted = isMuted,
                    isDeafened = isDeafened,
                    isScreenSharing = isScreenSharing,
                )
                val serviceType = resolveServiceType(includeMediaProjection = isScreenSharing)
                ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, serviceType)
            }
        }
        return START_NOT_STICKY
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

    private fun buildNotification(
        roomName: String,
        isMuted: Boolean,
        isDeafened: Boolean,
        isScreenSharing: Boolean,
    ): Notification {
        val muteLabel = if (isMuted) "Unmute" else "Mute"
        val deafenLabel = if (isDeafened) "Undeafen" else "Deafen"
        val statusText = buildString {
            append("Connected to ")
            append(roomName)
            when {
                isDeafened -> append(" · Deafened")
                isMuted -> append(" · Muted")
            }
            if (isScreenSharing) append(" · Sharing screen")
        }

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

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setContentTitle("Mumbo Voice Active")
            .setContentText(statusText)
            .setOngoing(true)
            .setSilent(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setContentIntent(contentIntent)
            .addAction(0, muteLabel, serviceActionPendingIntent(ACTION_TOGGLE_MUTE, 1))
            .addAction(0, deafenLabel, serviceActionPendingIntent(ACTION_TOGGLE_DEAFEN, 2))
            .addAction(0, "Disconnect", serviceActionPendingIntent(ACTION_DISCONNECT, 3))
            .build()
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
        ) {
            val intent = Intent(context, VoiceForegroundService::class.java).apply {
                action = ACTION_START_OR_UPDATE
                putExtra(EXTRA_ROOM_NAME, roomName)
                putExtra(EXTRA_IS_MUTED, isMuted)
                putExtra(EXTRA_IS_DEAFENED, isDeafened)
                putExtra(EXTRA_IS_SCREEN_SHARING, isScreenSharing)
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
            val intent = Intent(context, VoiceForegroundService::class.java).apply {
                action = ACTION_STOP
            }
            context.stopService(intent)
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
