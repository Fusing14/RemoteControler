package com.remotecontroler.securedeck

import android.Manifest
import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Base64
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import androidx.core.app.NotificationCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {

    companion object {
        private const val INSTALLER_CHANNEL = "com.remotecontroler.securedeck/installer"
        private const val MIC_METHOD_CHANNEL = "com.remotecontroler.securedeck/mic"
        private const val MIC_EVENT_CHANNEL = "com.remotecontroler.securedeck/mic_stream"
        private const val UPDATER_METHOD_CHANNEL = "com.remotecontroler.securedeck/updater"
        private const val WAKELOCK_METHOD_CHANNEL = "com.remotecontroler.securedeck/wakelock"
        private const val NOTIFICATION_CHANNEL_ID = "securedeck_updates"
        private const val RECORD_AUDIO_REQ_CODE = 2001
    }

    @Volatile
    private var isRecording = false
    @Volatile
    private var activeSampleRate = 48000
    private var permissionReply: MethodChannel.Result? = null
    private var startReply: MethodChannel.Result? = null
    private var foreground = false
    @Volatile
    private var audioRecord: AudioRecord? = null
    private var recordingThread: Thread? = null
    private var micEventSink: EventChannel.EventSink? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // 1. Canal de instalación nativa con AndroidX FileProvider
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, INSTALLER_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "openInstallPermissionSettings" -> {
                    openUnknownAppSourcesSettings()
                    result.success(true)
                }
                "installApk" -> {
                    val filePath = call.argument<String>("filePath")
                    if (filePath.isNullOrEmpty()) {
                        result.error("INVALID_PATH", "Ruta de archivo no proporcionada", null)
                        return@setMethodCallHandler
                    }

                    val sourceFile = File(filePath)
                    if (!sourceFile.exists() || !sourceFile.isFile || sourceFile.length() <= 4L) {
                        result.error("FILE_NOT_FOUND", "El archivo APK no existe o está vacío en $filePath", null)
                        return@setMethodCallHandler
                    }

                    // Zero-Trust: restringir instalación exclusivamente a archivos .apk dentro de cacheDir
                    val cachePrefix = cacheDir.canonicalPath.trimEnd(File.separatorChar) + File.separator
                    val canonicalApkPath = try {
                        sourceFile.canonicalPath
                    } catch (e: Exception) {
                        result.error("SECURITY_ERROR", "Ruta de APK inválida", null)
                        return@setMethodCallHandler
                    }
                    if (!canonicalApkPath.startsWith(cachePrefix) ||
                        !sourceFile.name.endsWith(".apk", ignoreCase = true)
                    ) {
                        result.error(
                            "SECURITY_ERROR",
                            "Solo se permite instalar archivos .apk verificados dentro del directorio de caché de la app.",
                            null
                        )
                        return@setMethodCallHandler
                    }

                    // Validar cabecera PKZIP (PK\x03\x04) como segunda barrera nativa antes de FileProvider
                    val hasValidApkHeader = try {
                        val header = ByteArray(4)
                        val readBytes = sourceFile.inputStream().use { it.read(header) }
                        readBytes == 4 &&
                            header[0] == 0x50.toByte() &&
                            header[1] == 0x4B.toByte() &&
                            header[2] == 0x03.toByte() &&
                            header[3] == 0x04.toByte()
                    } catch (_: Exception) {
                        false
                    }
                    if (!hasValidApkHeader) {
                        sourceFile.delete()
                        result.error(
                            "INVALID_APK",
                            "El archivo descargado no tiene una cabecera APK/PKZIP válida.",
                            null
                        )
                        return@setMethodCallHandler
                    }

                    // En Android 8.0+ verificar permiso de instalación de fuentes desconocidas
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        if (!packageManager.canRequestPackageInstalls()) {
                            openUnknownAppSourcesSettings()
                            result.success("PERMISSION_REQUIRED")
                            return@setMethodCallHandler
                        }
                    }

                    try {
                        val contentUri: Uri = FileProvider.getUriForFile(
                            this,
                            "$packageName.fileprovider",
                            sourceFile
                        )

                        val installIntent = Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(contentUri, "application/vnd.android.package-archive")
                            clipData = ClipData.newRawUri("SecureDeck APK", contentUri)
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP)
                        }
                        startActivity(installIntent)
                        result.success("INSTALL_STARTED")
                    } catch (se: SecurityException) {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                            !packageManager.canRequestPackageInstalls()
                        ) {
                            openUnknownAppSourcesSettings()
                            result.success("PERMISSION_REQUIRED")
                        } else {
                            result.error("PERMISSION_DENIED", "Permiso denegado al abrir el instalador: ${se.message}", null)
                        }
                    } catch (e: Exception) {
                        result.error("INSTALL_ERROR", "Error al abrir el instalador: ${e.message}", null)
                    }
                }
                else -> result.notImplemented()
            }
        }

        // 2. Canal de control de micrófono (permisos y estado)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MIC_METHOD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "requestPermission" -> {
                    when {
                        !foreground || permissionReply != null -> result.success(false)
                        ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) ==
                            PackageManager.PERMISSION_GRANTED -> result.success(true)
                        else -> {
                            permissionReply = result
                            try {
                                ActivityCompat.requestPermissions(this, arrayOf(Manifest.permission.RECORD_AUDIO), RECORD_AUDIO_REQ_CODE)
                            } catch (_: Exception) {
                                permissionReply = null
                                result.success(false)
                            }
                        }
                    }
                }
                "startMic" -> {
                    if (!foreground || audioRecord != null || startReply != null || micEventSink == null) {
                        result.success(0)
                    } else {
                        startReply = result
                        try {
                            startRecording()
                        } catch (_: Exception) {
                            stopRecording()
                        }
                        if (!isRecording) finishStart(0)
                    }
                }
                "stopMic" -> {
                    if (stopRecording()) result.success(null)
                    else result.error("MIC_STOP", "No se pudo liberar el micrófono.", null)
                }
                else -> result.notImplemented()
            }
        }

        // 3. Canal de eventos de audio en tiempo real (PCM 16-bit Mono @ 16kHz)
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, MIC_EVENT_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    micEventSink = events
                }

                override fun onCancel(arguments: Any?) {
                    stopRecording()
                    micEventSink = null
                }
            }
        )

        // 4. Canal de notificaciones nativas de actualización
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATER_METHOD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "showUpdateNotification" -> {
                    val title = call.argument<String>("title") ?: "Actualización disponible"
                    val message = call.argument<String>("message") ?: "Hay una nueva versión de SecureDeck"
                    showNativeUpdateNotification(title, message)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        // 5. Canal nativo de Wakelock (FLAG_KEEP_SCREEN_ON) para Modo Reposo seguro en primer plano
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, WAKELOCK_METHOD_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "enable" -> {
                    runOnUiThread {
                        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    }
                    result.success(true)
                }
                "disable" -> {
                    runOnUiThread {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    }
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun openUnknownAppSourcesSettings() {
        try {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).apply {
                    data = Uri.parse("package:$packageName")
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            } else {
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.parse("package:$packageName")
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            }
            startActivity(intent)
        } catch (_: Exception) {
            try {
                val fallback = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.parse("package:$packageName")
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(fallback)
            } catch (_: Exception) {
            }
        }
    }

    private fun showNativeUpdateNotification(title: String, message: String) {
        val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                NOTIFICATION_CHANNEL_ID,
                "Actualizaciones de SecureDeck",
                NotificationManager.IMPORTANCE_DEFAULT
            ).apply {
                description = "Notificaciones de nuevas versiones de la aplicación"
            }
            notificationManager.createNotificationChannel(channel)
        }

        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pendingIntent = PendingIntent.getActivity(this, 0, intent, flags)

        val notification = NotificationCompat.Builder(this, NOTIFICATION_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(title)
            .setContentText(message)
            .setStyle(NotificationCompat.BigTextStyle().bigText(message))
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setContentIntent(pendingIntent)
            .setAutoCancel(true)
            .build()

        try {
            notificationManager.notify(1001, notification)
        } catch (_: SecurityException) {
            // En Android 13+ sin permiso POST_NOTIFICATIONS, degradar silenciosamente sin crash
        }
    }

    @Synchronized
    private fun startRecording() {
        if (isRecording) return
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            return
        }

        val channelConfig = AudioFormat.CHANNEL_IN_MONO
        val audioFormat = AudioFormat.ENCODING_PCM_16BIT
        // Preferir 48 kHz (960 frames = 20 ms) con fallback limpio a 44.1 kHz (1024 frames) o 16 kHz (320 frames)
        val candidateConfigs = listOf(
            Pair(48000, 960),
            Pair(44100, 1024),
            Pair(16000, 320)
        )

        var selectedRecord: AudioRecord? = null
        var selectedRate = 48000
        var selectedChunkBytes = 1920

        for ((rate, framesPerChunk) in candidateConfigs) {
            val minBuf = AudioRecord.getMinBufferSize(rate, channelConfig, audioFormat)
            if (minBuf <= 0) continue
            val chunkBytes = framesPerChunk * 2
            val bufferSize = maxOf(minBuf, chunkBytes * 2)
            for (source in listOf(MediaRecorder.AudioSource.VOICE_COMMUNICATION, MediaRecorder.AudioSource.MIC)) {
                try {
                    val rec = AudioRecord(source, rate, channelConfig, audioFormat, bufferSize)
                    if (rec.state == AudioRecord.STATE_INITIALIZED) {
                        selectedRecord = rec
                        selectedRate = rate
                        selectedChunkBytes = chunkBytes
                        break
                    }
                    rec.release()
                } catch (_: Exception) {
                }
            }
            if (selectedRecord != null) break
        }

        val record = selectedRecord ?: return
        try {
            activeSampleRate = selectedRate
            audioRecord = record
            record.startRecording()
            check(record.recordingState == AudioRecord.RECORDSTATE_RECORDING)
            isRecording = true
            val delivering = java.util.concurrent.atomic.AtomicBoolean(false)
            recordingThread = Thread {
                val buffer = ByteArray(selectedChunkBytes)
                try {
                    while (audioRecord === record && isRecording) {
                        val read = record.read(buffer, 0, buffer.size)
                        if (read <= 0) break
                        if (!delivering.compareAndSet(false, true)) continue
                        val chunk = Base64.encodeToString(buffer, 0, read, Base64.NO_WRAP)
                        runOnUiThread {
                            try {
                                if (audioRecord === record && foreground && isRecording) {
                                    finishStart(activeSampleRate)
                                    micEventSink?.success(chunk)
                                }
                            } finally {
                                delivering.set(false)
                            }
                        }
                    }
                } catch (_: Exception) {
                    // Reportar únicamente el estado de la captura.
                } finally {
                    runOnUiThread {
                        if (audioRecord === record && isRecording) {
                            stopRecording()
                            micEventSink?.error("MIC_READ", "Captura interrumpida.", null)
                        }
                    }
                }
            }.apply {
                name = "SecureDeck-MicThread"
                priority = Thread.MAX_PRIORITY - 1
                isDaemon = true
                start()
            }
        } catch (e: Exception) {
            stopRecording()
        }
    }

    private fun finishStart(rate: Int) {
        val reply = startReply
        startReply = null
        reply?.success(rate)
    }

    private fun stopRecording(): Boolean {
        isRecording = false
        finishStart(0)
        val record = audioRecord ?: return true
        try {
            record.stop()
        } catch (_: Exception) {
            // release también es necesario si stop falla.
        }
        return try {
            record.release()
            audioRecord = null
            recordingThread = null
            true
        } catch (_: Exception) {
            false
        }
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, permissions, results)
        if (code == RECORD_AUDIO_REQ_CODE) {
            val reply = permissionReply
            permissionReply = null
            reply?.success(results.firstOrNull() == PackageManager.PERMISSION_GRANTED)
        }
    }

    override fun onResume() {
        super.onResume()
        foreground = true
    }

    override fun onPause() {
        foreground = false
        if (audioRecord != null) {
            stopRecording()
            micEventSink?.error("MIC_PAUSED", "Captura detenida.", null)
        }
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        super.onPause()
    }

    override fun onDestroy() {
        foreground = false
        permissionReply?.success(false)
        permissionReply = null
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        stopRecording()
        super.onDestroy()
    }
}
