package com.example.just_read_it

import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.RandomAccessFile
import java.util.Locale
import java.util.UUID

internal class AndroidTtsTiming(context: Context, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val appContext = context.applicationContext
    private val channel = MethodChannel(messenger, "just_read_it/android_tts_timing")
    private val main = Handler(Looper.getMainLooper())
    private val lock = Any()
    private var pending: Request? = null
    private var engine: TextToSpeech? = null
    private var initialized = false
    private var engineGeneration = 0
    private var closed = false

    private class Request(
        val text: String,
        val file: File,
        val locale: Locale,
        val voiceName: String?,
        val pitch: Float,
        val result: MethodChannel.Result,
    ) {
        val id: String = UUID.randomUUID().toString()
        val ranges = mutableListOf<Map<String, Int>>()
        var sampleRate = 0
        var terminal = false
        var timeout: Runnable? = null
    }

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "synthesize") {
            result.notImplemented()
            return
        }
        if (closed) {
            result.error("disposed", "Android TTS timing bridge is closed.", null)
            return
        }
        if (synchronized(lock) { pending != null }) {
            result.error("busy", "An Android TTS synthesis is already in progress.", null)
            return
        }
        val args = call.arguments as? Map<*, *>
        val text = args?.get("text") as? String
        val path = args?.get("path") as? String
        val localeTag = args?.get("locale") as? String
        val rawVoice = args?.get("voiceName")
        val pitch = (args?.get("pitch") as? Number)?.toDouble()
        if (text.isNullOrBlank() || path.isNullOrBlank() || !File(path).isAbsolute ||
            localeTag.isNullOrBlank() || Locale.forLanguageTag(localeTag).language.isEmpty() ||
            (rawVoice != null && (rawVoice !is String || rawVoice.isBlank())) ||
            pitch == null || !pitch.isFinite() || pitch <= 0 || !pitch.toFloat().isFinite() || pitch.toFloat() <= 0
        ) {
            result.error("invalid_arguments", "Invalid text, absolute path, locale, voiceName, or pitch.", null)
            return
        }
        if (text.length >= TextToSpeech.getMaxSpeechInputLength()) {
            result.error("invalid_arguments", "Text exceeds the Android TTS input limit.", null)
            return
        }
        val request = Request(text, File(path), Locale.forLanguageTag(localeTag), rawVoice, pitch.toFloat(), result)
        synchronized(lock) { pending = request }
        if (initialized) {
            synthesize(request)
        } else {
            initialize(request)
        }
    }

    private fun initialize(request: Request) {
        val generation = ++engineGeneration
        scheduleTimeout(request, INIT_TIMEOUT_MS, "init_timeout")
        try {
            engine = TextToSpeech(appContext) { status ->
                main.post {
                    if (closed || generation != engineGeneration || !isPending(request)) return@post
                    if (status != TextToSpeech.SUCCESS) {
                        resetEngine()
                        finishError(request, "init_failed", "Android TTS initialization failed.")
                        return@post
                    }
                    try {
                        val current = engine
                        if (current == null || current.setOnUtteranceProgressListener(listener) != TextToSpeech.SUCCESS) {
                            resetEngine()
                            finishError(request, "init_failed", "Could not register the Android TTS listener.")
                            return@post
                        }
                        initialized = true
                        synthesize(request)
                    } catch (error: RuntimeException) {
                        resetEngine()
                        finishError(request, "init_failed", "Could not initialize Android TTS: ${error.message}")
                    }
                }
            }
        } catch (error: RuntimeException) {
            resetEngine()
            finishError(request, "init_failed", "Android TTS initialization failed: ${error.message}")
        }
    }

    private fun synthesize(request: Request) {
        if (!isPending(request)) return
        val current = engine
        if (current == null) {
            finishError(request, "init_failed", "Android TTS is unavailable.")
            return
        }
        try {
            val languageStatus = current.setLanguage(request.locale)
            if (languageStatus == TextToSpeech.LANG_MISSING_DATA || languageStatus == TextToSpeech.LANG_NOT_SUPPORTED) {
                finishError(request, "language_unavailable", "The requested Android TTS locale is unavailable.")
                return
            }
            if (request.voiceName != null) {
                val voice = current.voices?.firstOrNull {
                    it.name == request.voiceName && it.locale == request.locale
                }
                if (voice != null && current.setVoice(voice) != TextToSpeech.SUCCESS) {
                    if (current.setLanguage(request.locale) < TextToSpeech.LANG_AVAILABLE) {
                        finishError(request, "configuration_failed", "Could not restore the default voice for the requested locale.")
                        return
                    }
                }
            }
            if (current.setSpeechRate(1.0f) != TextToSpeech.SUCCESS ||
                current.setPitch(request.pitch) != TextToSpeech.SUCCESS
            ) {
                finishError(request, "configuration_failed", "Could not configure Android TTS rate or pitch.")
                return
            }
            scheduleTimeout(request, SYNTH_TIMEOUT_MS, "synthesis_timeout")
            val status = current.synthesizeToFile(request.text, Bundle(), request.file, request.id)
            if (status != TextToSpeech.SUCCESS) {
                finishError(request, "submission_failed", "Android TTS rejected the file synthesis request.")
            }
        } catch (error: RuntimeException) {
            resetEngine()
            finishError(request, "synthesis_failed", "Android TTS synthesis failed: ${error.message}")
        }
    }

    private val listener = object : UtteranceProgressListener() {
        override fun onStart(utteranceId: String) = Unit

        override fun onBeginSynthesis(utteranceId: String, sampleRateInHz: Int, audioFormat: Int, channelCount: Int) {
            synchronized(lock) {
                val request = pending
                if (request != null && request.id == utteranceId && !request.terminal) {
                    request.sampleRate = sampleRateInHz
                }
            }
        }

        override fun onRangeStart(utteranceId: String, start: Int, end: Int, frame: Int) {
            synchronized(lock) {
                val request = pending
                if (request != null && request.id == utteranceId && !request.terminal) {
                    request.ranges.add(mapOf("start" to start, "end" to end, "frame" to frame))
                }
            }
        }

        override fun onDone(utteranceId: String) {
            val request: Request
            val sampleRate: Int
            val ranges: List<Map<String, Int>>
            synchronized(lock) {
                request = pending?.takeIf { it.id == utteranceId && !it.terminal } ?: return
                request.terminal = true
                sampleRate = request.sampleRate
                ranges = request.ranges.toList()
            }
            val wavSampleRate = readWavSampleRate(request.file)
            main.post {
                if (wavSampleRate == null || (sampleRate > 0 && sampleRate != wavSampleRate)) {
                    finishError(request, "invalid_audio", "Android TTS did not produce a valid WAV with the expected sample rate.")
                } else {
                    finishSuccess(request, wavSampleRate, ranges)
                }
            }
        }

        @Deprecated("Deprecated in Android")
        override fun onError(utteranceId: String) {
            callbackError(utteranceId, "synthesis_failed", "Android TTS reported a synthesis error.")
        }

        override fun onError(utteranceId: String, errorCode: Int) {
            callbackError(utteranceId, "synthesis_failed", "Android TTS reported synthesis error $errorCode.")
        }

        override fun onStop(utteranceId: String, interrupted: Boolean) {
            callbackError(utteranceId, "synthesis_stopped", "Android TTS stopped the synthesis request.")
        }
    }

    private fun callbackError(id: String, code: String, message: String) {
        val request = synchronized(lock) {
            pending?.takeIf { it.id == id && !it.terminal }?.also { it.terminal = true }
        } ?: return
        main.post { finishError(request, code, message) }
    }

    private fun isPending(request: Request): Boolean = synchronized(lock) { pending === request }

    private fun takePending(request: Request): Boolean {
        val taken = synchronized(lock) {
            if (pending !== request) false else {
                request.terminal = true
                pending = null
                true
            }
        }
        if (taken) request.timeout?.let(main::removeCallbacks)
        return taken
    }

    private fun finishSuccess(request: Request, sampleRate: Int, ranges: List<Map<String, Int>>) {
        if (takePending(request)) request.result.success(mapOf("sampleRate" to sampleRate, "ranges" to ranges))
    }

    private fun finishError(request: Request, code: String, message: String) {
        if (takePending(request)) request.result.error(code, message, null)
    }

    private fun scheduleTimeout(request: Request, delayMs: Long, code: String) {
        request.timeout?.let(main::removeCallbacks)
        val timeout = Runnable {
            if (isPending(request)) {
                resetEngine()
                finishError(request, code, "Android TTS did not complete in time.")
            }
        }
        request.timeout = timeout
        main.postDelayed(timeout, delayMs)
    }

    private fun resetEngine() {
        engineGeneration++
        initialized = false
        val old = engine
        engine = null
        try {
            old?.stop()
        } catch (_: RuntimeException) {
        }
        try {
            old?.shutdown()
        } catch (_: RuntimeException) {
        }
    }

    fun close() {
        if (closed) return
        closed = true
        channel.setMethodCallHandler(null)
        synchronized(lock) { pending }?.let {
            finishError(it, "disposed", "Android TTS timing bridge was detached.")
        }
        resetEngine()
    }

    private fun readWavSampleRate(file: File): Int? {
        return try {
            RandomAccessFile(file, "r").use { wav ->
                if (wav.length() < 12 || wav.readInt() != 0x52494646) return null
                wav.skipBytes(4)
                if (wav.readInt() != 0x57415645) return null
                var rate: Int? = null
                var hasData = false
                while (wav.filePointer + 8 <= wav.length()) {
                    val chunkId = wav.readInt()
                    val size = Integer.reverseBytes(wav.readInt()).toLong() and 0xffffffffL
                    val start = wav.filePointer
                    if (size > wav.length() - start) return null
                    if (chunkId == 0x666d7420 && size >= 16) {
                        wav.skipBytes(4)
                        rate = Integer.reverseBytes(wav.readInt()).takeIf { it > 0 } ?: return null
                    } else if (chunkId == 0x64617461) {
                        hasData = true
                    }
                    if (rate != null && hasData) return rate
                    val next = start + size + (size and 1)
                    if (next > wav.length()) return null
                    wav.seek(next)
                }
                null
            }
        } catch (_: Exception) {
            null
        }
    }

    companion object {
        private const val INIT_TIMEOUT_MS = 30_000L
        private const val SYNTH_TIMEOUT_MS = 180_000L
    }
}
