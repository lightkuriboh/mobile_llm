package dev.localchat.mobile_llm_app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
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
import android.speech.tts.Voice
import android.util.Log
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
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.sqrt

/**
 * Offline Android audio/speech bridge (`pocket/speech`):
 * - 16 kHz mono 16-bit PCM WAV recording with RMS amplitude callbacks on a
 *   dedicated recording executor (never blocked by playback)
 * - Async WAV playback (`MediaPlayer.prepareAsync`) & streaming PCM16 playback
 *   (`AudioTrack.MODE_STREAM`) with generation-guarded cancellation
 * - Offline `TextToSpeech` with cached installed offline voice lookup
 * - Offline `SpeechRecognizer` dictation with partial results & clean teardown
 */
class SpeechBridge(private val activity: Activity) {
    private val appContext: Context = activity.applicationContext
    private val audioManager = appContext.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private var channel: MethodChannel? = null

    private val recordWorker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PocketSpeechRecord").apply { isDaemon = true }
    }
    private val playbackWorker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "PocketSpeechPlayback").apply { isDaemon = true }
    }

    private val disposed = AtomicBoolean(false)
    private val recording = AtomicBoolean(false)
    private val recordingCancelled = AtomicBoolean(false)
    private val recordingLock = Any()
    private var activeRecordingPath: String? = null
    private var recordingResult: MethodChannel.Result? = null

    private var pendingMicAction: (() -> Unit)? = null
    private var pendingMicResult: MethodChannel.Result? = null

    private var tts: TextToSpeech? = null
    @Volatile
    private var ttsReady = false
    private val voiceCache = ConcurrentHashMap<String, Voice?>()

    private val playbackLock = Any()
    private var mediaPlayer: MediaPlayer? = null
    private var audioTrack: AudioTrack? = null
    private val playbackGen = AtomicLong(0L)
    private var activeFocusRequest: AudioFocusRequest? = null

    private var speechRecognizer: SpeechRecognizer? = null

    companion object {
        private const val TAG = "PocketSpeech"
        const val MIC_PERMISSION_REQUEST = 793
        private const val SAMPLE_RATE = 16000
    }

    fun register(messenger: BinaryMessenger) {
        channel = MethodChannel(messenger, "pocket/speech").also {
            it.setMethodCallHandler(::handle)
        }
        initTts()
    }

    private fun invokeChannel(method: String, arguments: Any?) {
        if (disposed.get()) return
        activity.runOnUiThread {
            if (!disposed.get()) {
                runCatching { channel?.invokeMethod(method, arguments) }
            }
        }
    }

    private fun requestAudioFocus(transientExclusive: Boolean) {
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val gain = if (transientExclusive) {
            AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_EXCLUSIVE
        } else {
            AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK
        }
        val req = AudioFocusRequest.Builder(gain)
            .setAudioAttributes(attrs)
            .build()
        synchronized(playbackLock) {
            activeFocusRequest?.let { runCatching { audioManager.abandonAudioFocusRequest(it) } }
            activeFocusRequest = req
            runCatching { audioManager.requestAudioFocus(req) }
        }
    }

    private fun abandonAudioFocus() {
        synchronized(playbackLock) {
            activeFocusRequest?.let { runCatching { audioManager.abandonAudioFocusRequest(it) } }
            activeFocusRequest = null
        }
    }

    private fun initTts() {
        tts = TextToSpeech(appContext) { status ->
            if (disposed.get()) return@TextToSpeech
            ttsReady = status == TextToSpeech.SUCCESS
            voiceCache.clear()
            if (ttsReady) {
                tts?.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                    override fun onStart(utteranceId: String?) {
                        invokeChannel("ttsState", "speaking")
                    }

                    override fun onDone(utteranceId: String?) {
                        if (disposed.get()) return
                        activity.runOnUiThread {
                            if (!disposed.get() && tts?.isSpeaking != true) {
                                abandonAudioFocus()
                                runCatching { channel?.invokeMethod("ttsState", "idle") }
                            }
                        }
                    }

                    @Deprecated("Android TTS callback")
                    override fun onError(utteranceId: String?) {
                        Log.w(TAG, "TTS utterance error (id=$utteranceId)")
                        abandonAudioFocus()
                        invokeChannel("ttsState", "idle")
                    }

                    override fun onError(utteranceId: String?, errorCode: Int) {
                        Log.w(TAG, "TTS utterance error code=$errorCode")
                        abandonAudioFocus()
                        invokeChannel("ttsState", "idle")
                    }
                })
            } else {
                Log.w(TAG, "Offline TextToSpeech initialization failed with status=$status")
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
            if (pendingMicResult != null) {
                result.error("speechUnavailable", "Microphone permission request already pending", null)
                return
            }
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
        if (disposed.get()) {
            result.error("disposed", "SpeechBridge disposed", null)
            return
        }
        when (call.method) {
            "status" -> result.success(
                mapOf(
                    "ttsAvailable" to ttsReady,
                    "sttAvailable" to SpeechRecognizer.isRecognitionAvailable(appContext),
                    "micGranted" to hasMicPermission(),
                )
            )
            "startRecording" -> {
                val path = call.argument<String>("path")
                if (path.isNullOrBlank()) {
                    result.error("speechUnavailable", "Missing recording path", null)
                    return
                }
                val maxSeconds = (call.argument<Number>("maxSeconds")?.toInt() ?: 30).coerceIn(1, 120)
                withMicPermission(result) { startRecording(path, maxSeconds, result) }
            }
            "stopRecording" -> {
                synchronized(recordingLock) {
                    if (!recording.get()) {
                        val path = activeRecordingPath
                        activeRecordingPath = null
                        val existing = if (path != null && File(path).exists()) path else null
                        result.success(existing)
                    } else {
                        recordingResult?.success(null)
                        recordingResult = result
                        recording.set(false)
                    }
                }
            }
            "cancelRecording" -> {
                var stalePathToDelete: String? = null
                synchronized(recordingLock) {
                    recordingCancelled.set(true)
                    if (recording.get()) {
                        recording.set(false)
                    } else {
                        stalePathToDelete = activeRecordingPath
                        activeRecordingPath = null
                        recordingResult?.success(null)
                        recordingResult = null
                    }
                }
                stalePathToDelete?.let { path ->
                    val f = File(path)
                    recordWorker.execute { runCatching { f.delete() } }
                }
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
                abandonAudioFocus()
                invokeChannel("ttsState", "idle")
                result.success(null)
            }
            "playFile" -> {
                val path = call.argument<String>("path")
                if (path.isNullOrBlank()) {
                    result.error("speechUnavailable", "Missing audio file path", null)
                    return
                }
                playFile(path, result)
            }
            "playPcm" -> {
                val pcm = call.argument<ByteArray>("pcm")
                if (pcm == null || pcm.isEmpty()) {
                    result.error("speechUnavailable", "Missing PCM audio data", null)
                    return
                }
                val sampleRate = (call.argument<Number>("sampleRate")?.toInt() ?: 22050).coerceIn(8000, 96000)
                playPcm(pcm, sampleRate, result)
            }
            "stopPlayback" -> {
                stopMediaPlayer()
                stopAudioTrack()
                abandonAudioFocus()
                invokeChannel("playbackState", "idle")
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
        synchronized(recordingLock) {
            recordingCancelled.set(false)
            activeRecordingPath = path
            recordingResult = null
        }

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
            synchronized(recordingLock) { activeRecordingPath = null }
            result.error("micPermissionDenied", e.message, null)
            return
        }
        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            recorder.release()
            recording.set(false)
            synchronized(recordingLock) { activeRecordingPath = null }
            result.error("speechUnavailable", "AudioRecord initialization failed", null)
            return
        }

        requestAudioFocus(transientExclusive = true)
        result.success(null)
        recordWorker.execute {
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
                    while (recording.get() && !recordingCancelled.get() && totalBytes < maxBytes) {
                        val read = recorder.read(buffer, 0, buffer.size)
                        if (read < 0) {
                            Log.w(TAG, "AudioRecord.read returned error code=$read; ending capture")
                            break
                        }
                        if (read == 0) continue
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
                        invokeChannel("amplitude", level)
                    }
                    if (!recordingCancelled.get() && totalBytes > 0) {
                        writeWavHeader(raf, totalBytes, SAMPLE_RATE, 1, 16)
                    }
                }
                if (recordingCancelled.get() || totalBytes <= 0L) {
                    file.delete()
                    totalBytes = 0L
                }
            } catch (e: Exception) {
                Log.w(TAG, "Audio recording failed: ${e.message}")
                file.delete()
                totalBytes = 0L
            } finally {
                runCatching { recorder.stop() }
                runCatching { recorder.release() }
                abandonAudioFocus()
                val finalPath: String?
                val reply: MethodChannel.Result?
                synchronized(recordingLock) {
                    recording.set(false)
                    val cancelled = recordingCancelled.getAndSet(false)
                    finalPath = if (!cancelled && totalBytes > 0 && file.exists()) file.absolutePath else null
                    activeRecordingPath = if (replyPendingUnsafe()) null else finalPath
                    reply = recordingResult
                    recordingResult = null
                    if (reply != null) activeRecordingPath = null
                }
                if (reply != null) {
                    activity.runOnUiThread { runCatching { reply.success(finalPath) } }
                }
            }
        }
    }

    private fun replyPendingUnsafe(): Boolean = recordingResult != null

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

    private fun resolveOfflineVoice(engine: TextToSpeech, targetLocale: Locale): Voice? {
        val cacheKey = targetLocale.toLanguageTag()
        if (voiceCache.containsKey(cacheKey)) {
            return voiceCache[cacheKey]
        }
        val voices = runCatching { engine.voices }.getOrNull() ?: return null
        val offlineInstalled = voices.filter { v ->
            !v.isNetworkConnectionRequired &&
                !(v.features?.contains(TextToSpeech.Engine.KEY_FEATURE_NOT_INSTALLED) ?: false)
        }
        val exact = offlineInstalled.firstOrNull { v ->
            v.locale.language.equals(targetLocale.language, ignoreCase = true) &&
                v.locale.country.equals(targetLocale.country, ignoreCase = true)
        }
        val langMatch = exact ?: offlineInstalled.firstOrNull { v ->
            v.locale.language.equals(targetLocale.language, ignoreCase = true)
        }
        voiceCache[cacheKey] = langMatch
        return langMatch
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
        val offlineVoice = resolveOfflineVoice(engine, targetLocale)
        if (offlineVoice != null) {
            engine.voice = offlineVoice
        } else {
            engine.language = targetLocale
        }
        engine.setSpeechRate(rate)
        requestAudioFocus(transientExclusive = false)
        val maxLen = TextToSpeech.getMaxSpeechInputLength().coerceAtLeast(1000)
        val trimmed = if (text.length > maxLen) text.substring(0, maxLen) else text
        val queueMode = if (queue) TextToSpeech.QUEUE_ADD else TextToSpeech.QUEUE_FLUSH
        val utteranceId = UUID.randomUUID().toString()
        val params = Bundle().apply {
            putString(TextToSpeech.Engine.KEY_PARAM_UTTERANCE_ID, utteranceId)
        }
        val status = engine.speak(trimmed, queueMode, params, utteranceId)
        if (status == TextToSpeech.SUCCESS) {
            result.success(null)
        } else {
            abandonAudioFocus()
            result.error("speechUnavailable", "TextToSpeech speak failed ($status)", null)
        }
    }

    private fun playFile(path: String, result: MethodChannel.Result) {
        stopMediaPlayer()
        var player: MediaPlayer? = null
        val replied = AtomicBoolean(false)
        try {
            player = MediaPlayer().apply {
                setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                setDataSource(path)
                setOnPreparedListener { mp ->
                    requestAudioFocus(transientExclusive = false)
                    runCatching { mp.start() }
                    invokeChannel("playbackState", "playing")
                    if (replied.compareAndSet(false, true)) {
                        runCatching { result.success(null) }
                    }
                }
                setOnCompletionListener {
                    stopMediaPlayer()
                    abandonAudioFocus()
                    invokeChannel("playbackState", "idle")
                }
                setOnErrorListener { _, what, extra ->
                    Log.w(TAG, "MediaPlayer error what=$what extra=$extra")
                    stopMediaPlayer()
                    abandonAudioFocus()
                    invokeChannel("playbackState", "idle")
                    if (replied.compareAndSet(false, true)) {
                        runCatching { result.error("speechUnavailable", "MediaPlayer error ($what/$extra)", null) }
                    }
                    true
                }
            }
            synchronized(playbackLock) { mediaPlayer = player }
            player.prepareAsync()
        } catch (e: Exception) {
            Log.w(TAG, "playFile setup failed: ${e.message}")
            runCatching { player?.release() }
            synchronized(playbackLock) { if (mediaPlayer === player) mediaPlayer = null }
            if (replied.compareAndSet(false, true)) {
                result.error("speechUnavailable", e.message, null)
            }
        }
    }

    private fun playPcm(pcm: ByteArray, sampleRate: Int, result: MethodChannel.Result) {
        val myGen = playbackGen.incrementAndGet()
        stopAudioTrack(bumpGen = false)
        playbackWorker.execute {
            var track: AudioTrack? = null
            try {
                if (disposed.get() || playbackGen.get() != myGen) {
                    activity.runOnUiThread { runCatching { result.success(null) } }
                    return@execute
                }
                val minBuf = AudioTrack.getMinBufferSize(
                    sampleRate,
                    AudioFormat.CHANNEL_OUT_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                ).coerceAtLeast(4096)
                track = AudioTrack.Builder()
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
                    .setBufferSizeInBytes(minBuf * 2)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build()
                synchronized(playbackLock) {
                    if (disposed.get() || playbackGen.get() != myGen) {
                        track.release()
                        track = null
                        return@execute
                    }
                    audioTrack = track
                }
                requestAudioFocus(transientExclusive = false)
                track.play()
                var offset = 0
                val chunkBytes = minBuf
                while (offset < pcm.size && !disposed.get() && playbackGen.get() == myGen) {
                    val toWrite = minOf(chunkBytes, pcm.size - offset)
                    val written = track.write(pcm, offset, toWrite, AudioTrack.WRITE_BLOCKING)
                    if (written <= 0) break
                    offset += written
                }
                activity.runOnUiThread { runCatching { result.success(null) } }
            } catch (e: Exception) {
                Log.w(TAG, "PCM playback failed: ${e.message}")
                activity.runOnUiThread { runCatching { result.error("speechUnavailable", e.message, null) } }
            } finally {
                val owned = track
                if (owned != null) {
                    synchronized(playbackLock) {
                        if (audioTrack === owned) {
                            audioTrack = null
                        }
                    }
                    runCatching { owned.stop() }
                    runCatching { owned.release() }
                }
                if (playbackGen.get() == myGen) {
                    abandonAudioFocus()
                }
            }
        }
    }

    private fun destroyRecognizer() {
        speechRecognizer?.destroy()
        speechRecognizer = null
    }

    private fun startDictation(localeTag: String, result: MethodChannel.Result) {
        activity.runOnUiThread {
            if (!SpeechRecognizer.isRecognitionAvailable(appContext)) {
                result.error("speechUnavailable", "Android SpeechRecognizer unavailable", null)
                return@runOnUiThread
            }
            destroyRecognizer()
            val recognizer = SpeechRecognizer.createSpeechRecognizer(activity)
            speechRecognizer = recognizer
            recognizer.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {}
                override fun onBeginningOfSpeech() {}
                override fun onRmsChanged(rmsdB: Float) {
                    val normalized = ((rmsdB + 2f) / 12f).coerceIn(0f, 1f).toDouble()
                    invokeChannel("amplitude", normalized)
                }
                override fun onBufferReceived(buffer: ByteArray?) {}
                override fun onEndOfSpeech() {}
                override fun onError(error: Int) {
                    Log.w(TAG, "SpeechRecognizer error code=$error")
                    destroyRecognizer()
                    invokeChannel("sttError", error)
                }
                override fun onResults(results: Bundle?) {
                    val text = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull() ?: ""
                    destroyRecognizer()
                    invokeChannel("sttFinal", text)
                }
                override fun onPartialResults(partialResults: Bundle?) {
                    val text = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull() ?: ""
                    if (text.isNotEmpty()) invokeChannel("sttPartial", text)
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
        val player = synchronized(playbackLock) {
            mediaPlayer.also { mediaPlayer = null }
        }
        if (player != null) {
            runCatching { player.stop() }
            runCatching { player.release() }
        }
    }

    private fun stopAudioTrack(bumpGen: Boolean = true) {
        if (bumpGen) playbackGen.incrementAndGet()
        val track = synchronized(playbackLock) {
            audioTrack.also { audioTrack = null }
        }
        if (track != null) {
            runCatching { track.pause() }
            runCatching { track.flush() }
            runCatching { track.stop() }
            runCatching { track.release() }
        }
    }

    fun dispose() {
        if (!disposed.compareAndSet(false, true)) return
        channel?.setMethodCallHandler(null)
        channel = null
        recordingCancelled.set(true)
        recording.set(false)
        stopMediaPlayer()
        stopAudioTrack()
        abandonAudioFocus()
        tts?.stop()
        tts?.shutdown()
        tts = null
        ttsReady = false
        voiceCache.clear()
        destroyRecognizer()
        pendingMicResult?.error("disposed", "Activity destroyed", null)
        pendingMicResult = null
        pendingMicAction = null
        recordWorker.shutdownNow()
        playbackWorker.shutdownNow()
    }
}
