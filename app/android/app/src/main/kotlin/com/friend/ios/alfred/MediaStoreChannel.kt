package com.friend.ios.alfred

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

/** `com.omi/media_store`: publishes exported WAVs. All work is serialized on one background thread. */
object MediaStoreChannel {
    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    fun register(engine: FlutterEngine, context: Context) {
        val app = context.applicationContext
        MethodChannel(engine.dartExecutor.binaryMessenger, "com.omi/media_store").setMethodCallHandler { call, result ->
            if (call.method !in setOf("publishAudio", "isPublished", "deletePending", "sdkInt")) {
                result.notImplemented()
                return@setMethodCallHandler
            }
            if (call.method != "sdkInt" && Build.VERSION.SDK_INT < 31) {
                result.error("unsupported", "MediaStore export needs API 31+", null)
                return@setMethodCallHandler
            }
            executor.execute {
                try {
                    if (call.method == "sdkInt") {
                        main.post { result.success(Build.VERSION.SDK_INT) }
                        return@execute
                    }
                    val publisher = MediaStoreAudioPublisher(app.contentResolver, app.packageName)
                    val value: Any = when (call.method) {
                        "publishAudio" -> publisher.publish(
                            File(call.argument<String>("srcPath")!!), call.argument<String>("displayName")!!)
                        "isPublished" -> publisher.isPublished(call.argument<String>("displayName")!!)
                        else -> publisher.deletePending()
                    }
                    main.post { result.success(value) }
                } catch (e: Throwable) {
                    main.post { result.error("media_store_failed", e.toString(), null) }
                }
            }
        }
    }
}
