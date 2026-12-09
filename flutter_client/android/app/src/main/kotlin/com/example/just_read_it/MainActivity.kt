package com.example.just_read_it

import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : AudioServiceActivity() {
    private var androidTtsTiming: AndroidTtsTiming? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        androidTtsTiming?.close()
        androidTtsTiming = AndroidTtsTiming(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        androidTtsTiming?.close()
        androidTtsTiming = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
