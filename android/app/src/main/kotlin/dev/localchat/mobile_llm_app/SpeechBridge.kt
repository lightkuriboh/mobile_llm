package dev.localchat.mobile_llm_app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaPlayer
import android.media.MediaRecorder
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.sqrt

/**
 * Offline Android audio/speech bridge (`pocket/speech`):
 * - 16 kHz mono 16-bit PCM WAV recording with RMS amplitude callbacks
 * - WAV & raw PCM16 playback (`MediaPlayer` / `AudioTrack`)
 * - Offline `TextToSpeech` with sentence queueing (for streaming replies)
 * - Offline `SpeechRecognizer` dictation with partial results
 */
class SpeechBridge(private val activity: Activity) {
    private lateinit var channel: MethodChannel
    private val ioWorker = Executors.newSingleThreadExecutor()
    private val recording = AtomicBoolean(false)
    private var activeRecordingPath: String? = null
    private var recordingResult: MethodChannel.Result? = null
    private var pendingMicAction: (() -> Unit)? = null
    private var pendingMicResult: MethodChannel.Result? = null

    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var mediaPlayer: MediaPlayer? = null
    private var audioTrack: AudioTrack? = null
    private var speechRecognizer: SpeechRecognizer? = null

    companion object {
        const val MIC_PERMISSION_REQUEST = 793
        private const val SAMPLE_RATE = 16000
    }

    fun register(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "pocket/speech")
        channel.setMethodCallHandler(::handle)
        initTts()
    }

    private fun initTts() {
        tts = TextToSpeech(activity.applicationContext) { status ->
            ttsReady = status == TextToSpeech.SUCCESS
            if (ttsReady) {
                tts?.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                    override fun onStart(utteranceId: String?) {
                        activity.runOnUiThread { channel.invokeMethod("ttsState", "speaking") }
                    }
                    override fun onDone(utteranceId: String?) {
                        activity.runOnUiThread {
                            if (tts?.isSpeaking != true) {
                                channel.invokeMethod("ttsState", "idle")
                            }
                        }
                    }
                    @Deprecated("Android TTS callback")
                    override fun onError(utteranceId: String?) {
                        activity.runOnUiThread { channel.invokeMethod("ttsState", "idle") }
                    }
                })
            }
        }
    }

    private fun hasMicPermission(): Boolean =
        ContextCompat.checkSelfPermission(activity, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED

    private fun withMicPermission(result: MethodChannel.Result, action: () -> Unit) {
        if (hasMicPermission()) {
            action()
        } else {
            pendingMicAction = action
            pendingMicResult = result
            ActivityCompat.requestPermissions(
                activity,
                arrayOf(Manifest.permission.RECORD_AUDIO),
                MIC_PERMISSION_REQUEST,
            )
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != MIC_PERMISSION_REQUEST) return false
        val action = pendingMicAction
        val res = pendingMicResult
        pendingMicAction = null
        pendingMicResult = null
        if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            action?.invoke()
        } else {
            res?.error("micPermissionDenied", "Microphone permission denied", null)
        }
        return true
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> result.success(
                mapOf(
                    "ttsAvailable" to ttsReady,
                    "sttAvailable" to SpeechRecognizer.isRecognitionAvailable(activity),
                    "micGranted" to hasMicPermission(),
                )
            )
            "startRecording" -> {
                val path = call.argument<String>("path")!!
                val maxSeconds = (call.argument<Number>("maxSeconds")?.toInt() ?: 30).coerceIn(1, 120)
                withMicPermission(result) { startRecording(path, maxSeconds, result) }
            }
            "stopRecording" -> {
                if (!recording.get()) {
                    result.success(activeRecordingPath)
                } else {
                    recordingResult = result
                    recording.set(false)
                }
            }
            "cancelRecording" -> {
                val path = activeRecordingPath
                recording.set(false)
                activeRecordingPath = null
                recordingResult = null
                if (path != null) File(path).delete()
                result.success(null)
            }
            "speak" -> {
                val text = call.argument<String>("text") ?: ""
                val localeTag = call.argument<String>("locale") ?: "en-US"
                val rate = (call.argument<Number>("rate")?.toFloat() ?: 1.0f).coerceIn(0.5f, 2.0f)
                val queue = call.argument<Boolean>("queue") == true
                speak(text, localeTag, rate, queue, result)
            }
            "stopSpeaking" -> {
                tts?.stop()
                stopAudioTrack()
                channel.invokeMethod("ttsState", "idle")
                result.success(null)
            }
            "playFile" -> {
                val path = call.argument<String>("path")!!
                playFile(path, result)
            }
            "playPcm" -> {
                val pcm = call.argument<ByteArray>("pcm")!!
                val sampleRate = call.argument<Number>("sampleRate")?.toInt() ?: 22050
                playPcm(pcm, sampleRate, result)
            }
            "stopPlayback" -> {
                stopMediaPlayer()
                stopAudioTrack()
                channel.invokeMethod("playbackState", "idle")
                result.success(null)
            }
            "startDictation" -> {
                val localeTag = call.argument<String>("locale") ?: "en-US"
                withMicPermission(result) { startDictation(localeTag, result) }
            }
            "stopDictation" -> {
                activity.runOnUiThread {
                    speechRecognizer?.stopListening()
                    result.success(null)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun startRecording(path: String, maxSeconds: Int, result: MethodChannel.Result) {
        if (recording.getAndSet(true)) {
            result.error("speechUnavailable", "Recording already active", null)
            return
        }
        activeRecordingPath = path
        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        ).coerceAtLeast(4096)

        val recorder = try {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                minBuf * 2,
            )
        } catch (e: SecurityException) {
            recording.set(false)
            result.error("micPermissionDenied", e.message, null)
            return
        }
        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            recorder.release()
            recording.set(false)
            result.error("speechUnavailable", "AudioRecord initialization failed", null)
            return
        }

        result.success(null)
        ioWorker.execute {
            val file = File(path)
            var totalBytes = 0L
            val maxBytes = maxSeconds.toLong() * SAMPLE_RATE * 2L
            try {
                file.parentFile?.mkdirs()
                RandomAccessFile(file, "rw").use { raf ->
                    raf.setLength(0)
                    raf.write(ByteArray(44)) // Placeholder WAV header.
                    val buffer = ShortArray(1600) // 100 ms chunks at 16 kHz.
                    val byteBuf = ByteArray(buffer.size * 2)
                    recorder.startRecording()
                    while (recording.get() && totalBytes < maxBytes) {
                        val read = recorder.read(buffer, 0, buffer.size)
                        if (read <= 0) continue
                        var sumSq = 0.0
                        for (i in 0 until read) {
                            val s = buffer[i].toInt()
                            sumSq += (s * s).toDouble()
                            byteBuf[i * 2] = (s and 0xff).toByte()
                            byteBuf[i * 2 + 1] = ((s shr 8) and 0xff).toByte()
                        }
                        raf.write(byteBuf, 0, read * 2)
                        totalBytes += read * 2L
                        val rms = sqrt(sumSq / read) / 32768.0
                        val level = (rms * 4.0).coerceIn(0.0, 1.0)
                        activity.runOnUiThread { channel.invokeMethod("amplitude", level) }
                    }
                    writeWavHeader(raf, totalBytes, SAMPLE_RATE, 1, 16)
                }
            } catch (_: Exception) {
                file.delete()
                totalBytes = 0L
            } finally {
                try {
                    recorder.stop()
                } catch (_: Exception) {
                }
                recorder.release()
                recording.set(false)
                val finalPath = if (totalBytes > 0 && file.exists()) file.absolutePath else null
                activity.runOnUiThread {
                    val reply = recordingResult
                    recordingResult = null
                    reply?.success(finalPath)
                }
            }
        }
    }

    private fun writeWavHeader(
        raf: RandomAccessFile,
        pcmDataSize: Long,
        sampleRate: Int,
        channels: Int,
        bitsPerSample: Int,
    ) {
        val byteRate = sampleRate * channels * bitsPerSample / 8
        val blockAlign = (channels * bitsPerSample / 8).toShort()
        val header = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        header.put("RIFF".toByteArray(Charsets.US_ASCII))
        header.putInt((36 + pcmDataSize).toInt())
        header.put("WAVE".toByteArray(Charsets.US_ASCII))
        header.put("fmt ".toByteArray(Charsets.US_ASCII))
        header.putInt(16)
        header.putShort(1) // PCM
        header.putShort(channels.toShort())
        header.putInt(sampleRate)
        header.putInt(byteRate)
        header.putShort(blockAlign)
        header.putShort(bitsPerSample.toShort())
        header.put("data".toByteArray(Charsets.US_ASCII))
        header.putInt(pcmDataSize.toInt())
        raf.seek(0)
        raf.write(header.array())
    }

    private fun speak(
        text: String,
        localeTag: String,
        rate: Float,
        queue: Boolean,
        result: MethodChannel.Result,
    ) {
        val engine = tts
        if (!ttsReady || engine == null) {
            result.error("speechUnavailable", "Offline TextToSpeech not ready", null)
            return
        }
        val targetLocale = Locale.forLanguageTag(localeTag)
        // Prefer an installed offline voice for the requested language.
        val offlineVoice = engine.voices?.firstOrNull { v ->
            !v.isNetworkConnectionRequired &&
                v.locale.language.equals(targetLocale.language, ignoreCase = true)
        }
        if (offlineVoice != null) {
            engine.voice = offlineVoice
        } else {
            engine.language = targetLocale
        }
        engine.setSpeechRate(rate)
        val queueMode = if (queue) TextToSpeech.QUEUE_ADD else TextToSpeech.QUEUE_FLUSH
        val params = Bundle().apply {
            putString(TextToSpeech.Engine.KEY_PARAM_UTTERANCE_ID, UUID.randomUUID().toString())
        }
        val status = engine.speak(text, queueMode, params, params.getString(TextToSpeech.Engine.KEY_PARAM_UTTERANCE_ID))
        if (status == TextToSpeech.SUCCESS) {
            result.success(null)
        } else {
            result.error("speechUnavailable", "TextToSpeech speak failed ($status)", null)
        }
    }

    private fun playFile(path: String, result: MethodChannel.Result) {
        stopMediaPlayer()
        try {
            val player = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                setDataSource(path)
                setOnCompletionListener {
                    stopMediaPlayer()
                    activity.runOnUiThread { channel.invokeMethod("playbackState", "idle") }
                }
                prepare()
                start()
            }
            mediaPlayer = player
            channel.invokeMethod("playbackState", "playing")
            result.success(null)
        } catch (e: Exception) {
            result.error("speechUnavailable", e.message, null)
        }
    }

    private fun playPcm(pcm: ByteArray, sampleRate: Int, result: MethodChannel.Result) {
        stopAudioTrack()
        ioWorker.execute {
            try {
                val track = AudioTrack.Builder()
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .build()
                    )
                    .setAudioFormat(
                        AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(sampleRate)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                            .build()
                    )
                    .setBufferSizeInBytes(pcm.size.coerceAtLeast(4096))
                    .setTransferMode(AudioTrack.MODE_STATIC)
                    .build()
                audioTrack = track
                track.write(pcm, 0, pcm.size)
                track.play()
                val durationMs = (pcm.size.toLong() * 1000L) / (sampleRate.toLong() * 2L)
                Thread.sleep(durationMs.coerceIn(50L, 60_000L))
                activity.runOnUiThread { result.success(null) }
            } catch (e: Exception) {
                activity.runOnUiThread { result.error("speechUnavailable", e.message, null) }
            } finally {
                stopAudioTrack()
            }
        }
    }

    private fun startDictation(localeTag: String, result: MethodChannel.Result) {
        activity.runOnUiThread {
            if (!SpeechRecognizer.isRecognitionAvailable(activity)) {
                result.error("speechUnavailable", "Android SpeechRecognizer unavailable", null)
                return@runOnUiThread
            }
            speechRecognizer?.destroy()
            val recognizer = SpeechRecognizer.createSpeechRecognizer(activity)
            speechRecognizer = recognizer
            recognizer.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {
                    val normalized = ((rmsdB + 2f) / 12f).coerceIn(0f, 1f).toDouble()
                    channel.invokeMethod("amplitude", normalized)
                }
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onEndOfSpeech() {}
                override fun onError(error: Int) {
                    channel.invokeMethod("sttError", error)
                }
                override fun onResults(results: Bundle?) {
                    val text = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull() ?: ""
                    channel.invokeMethod("sttFinal", text)
                }
                override fun onPartialResults(partialResults: Bundle?) {
                    val text = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull() ?: ""
                    if (text.isNotEmpty()) channel.invokeMethod("sttPartial", text)
                }
                override fun onEvent(eventType: Int, params: Bundle?) {}
            })
            val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                putExtra(RecognizerIntent.EXTRA_LANGUAGE, localeTag)
                putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
            }
            recognizer.startListening(intent)
            result.success(null)
        }
    }

    private fun stopMediaPlayer() {
        try {
            mediaPlayer?.stop()
        } catch (_: Exception) {
        }
        mediaPlayer?.release()
        mediaPlayer = null
    }

    private fun stopAudioTrack() {
        try {
            audioTrack?.stop()
        } catch (_: Exception) {
        }
        audioTrack?.release()
        audioTrack = null
    }

    fun dispose() {
        recording.set(false)
        stopMediaPlayer()
        stopAudioTrack()
        tts?.stop()
        tts?.shutdown()
        tts = null
        speechRecognizer?.destroy()
        speechRecognizer = null
        ioWorker.shutdownNow()
    }
}
