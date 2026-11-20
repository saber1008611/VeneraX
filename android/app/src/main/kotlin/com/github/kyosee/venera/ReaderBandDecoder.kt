package io.github.kyosee.venera

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.Rect
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.util.concurrent.Executors

/**
 * Region decoding for very tall pages.
 *
 * The Flutter path decodes a whole strip into one `ui.Image`, so a 1200x20000
 * scan costs a 12 MP decode and a 48 MB texture upload before the first frame.
 * This decoder only materialises the band the viewport is showing; Dart paints
 * the returned RGBA bands with a CustomPaint, so a page costs a few small
 * textures instead of one huge one. Unlike [ReaderTileView] this is not a
 * PlatformView: the pixels come back as bytes, so Flutter keeps ownership of
 * compositing and there is no hybrid-composition cost.
 */
object ReaderBandDecoder {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val decoders = mutableMapOf<String, BitmapRegionDecoder>()

    fun attach(channel: MethodChannel) {
        channel.setMethodCallHandler { call, result ->
            val args = call.arguments as? Map<*, *>
            when (call.method) {
                "open" -> {
                    val path = args?.get("path") as? String
                    if (path == null) {
                        result.error("bad_args", "path is required", null)
                        return@setMethodCallHandler
                    }
                    worker.execute {
                        val decoder = try {
                            decoders[path] ?: BitmapRegionDecoder.newInstance(path, false)
                                .also { decoders[path] = it }
                        } catch (e: Exception) {
                            null
                        }
                        main.post {
                            if (decoder == null) {
                                result.success(null)
                            } else {
                                result.success(mapOf("width" to decoder.width, "height" to decoder.height))
                            }
                        }
                    }
                }
                "decode" -> {
                    val path = args?.get("path") as? String
                    if (path == null) {
                        result.error("bad_args", "path is required", null)
                        return@setMethodCallHandler
                    }
                    val left = (args["left"] as? Number)?.toInt() ?: 0
                    val top = (args["top"] as? Number)?.toInt() ?: 0
                    val right = (args["right"] as? Number)?.toInt() ?: 0
                    val bottom = (args["bottom"] as? Number)?.toInt() ?: 0
                    val targetWidth = (args["targetWidth"] as? Number)?.toInt() ?: 0
                    worker.execute {
                        val out = try {
                            decodeBand(path, left, top, right, bottom, targetWidth)
                        } catch (e: Exception) {
                            null
                        }
                        main.post { result.success(out) }
                    }
                }
                "close" -> {
                    val path = args?.get("path") as? String
                    worker.execute {
                        val decoder = if (path == null) null else decoders.remove(path)
                        decoder?.recycle()
                        if (path == null) {
                            decoders.values.forEach { it.recycle() }
                            decoders.clear()
                        }
                        main.post { result.success(null) }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun decodeBand(
        path: String,
        left: Int,
        top: Int,
        right: Int,
        bottom: Int,
        targetWidth: Int,
    ): Map<String, Any>? {
        val decoder = decoders[path] ?: BitmapRegionDecoder.newInstance(path, false)
            .also { decoders[path] = it }
        val w = decoder.width
        val h = decoder.height
        val l = left.coerceIn(0, w - 1)
        val t = top.coerceIn(0, h - 1)
        val r = right.coerceIn(l + 1, w)
        val b = bottom.coerceIn(t + 1, h)
        val options = BitmapFactory.Options().apply {
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        var bitmap = decoder.decodeRegion(Rect(l, t, r, b), options) ?: return null
        if (targetWidth > 0 && bitmap.width != targetWidth) {
            val targetHeight = (bitmap.height.toLong() * targetWidth / bitmap.width)
                .toInt().coerceAtLeast(1)
            val scaled = Bitmap.createScaledBitmap(bitmap, targetWidth, targetHeight, true)
            if (scaled !== bitmap) bitmap.recycle()
            bitmap = scaled
        }
        val rowBytes = bitmap.rowBytes
        val bytes = ByteArray(rowBytes * bitmap.height)
        bitmap.copyPixelsToBuffer(ByteBuffer.wrap(bytes))
        val result = mapOf(
            "bytes" to bytes,
            "width" to bitmap.width,
            "height" to bitmap.height,
            "rowBytes" to rowBytes,
        )
        bitmap.recycle()
        return result
    }
}
