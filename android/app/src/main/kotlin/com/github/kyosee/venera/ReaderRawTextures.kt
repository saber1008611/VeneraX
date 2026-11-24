package io.github.kyosee.venera

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.Paint
import android.graphics.PorterDuff
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.io.FileInputStream
import java.util.concurrent.Executors
import kotlin.math.floor

/** Plain reader pages rendered directly into Flutter external textures.
 *
 * This is deliberately independent from ReaderTextures / the ACNet C2 pool.
 * ImageDecoder produces a hardware bitmap on a worker and a hardware Canvas
 * draws it into SurfaceProducer. No ui.Image, ImmutableBuffer, RGBA readback or
 * first-draw upload on Flutter's raster thread is involved.
 *
 * Unsupported pages return null so Dart can keep the established ComicImage
 * path. Every producer and every piece of slot state is owned by the main
 * thread; only decoding and Canvas drawing run on the worker.
 */
class ReaderRawTextures(private val renderer: TextureRegistry) {
    private data class Decoded(
        val bitmap: Bitmap,
        val width: Int,
        val height: Int,
        val sourceWidth: Int,
        val sourceHeight: Int,
        val decodeMs: Long,
    )

    private inner class Slot {
        var producer: TextureRegistry.SurfaceProducer? = null
        var textureId: Int = -1
        var key: String? = null
        var path: String? = null
        var width: Int = 0
        var height: Int = 0
        var sourceWidth: Int = 0
        var sourceHeight: Int = 0
        var generation: Int = 0
        var busy: Boolean = false
        var ready: Boolean = false
        var lastUsed: Long = SystemClock.uptimeMillis()
        val waiters = mutableListOf<MethodChannel.Result>()
    }

    private class UnsupportedPage(message: String) : Exception(message)

    private val main = Handler(Looper.getMainLooper())
    private val slots = mutableListOf<Slot>()
    private val protectedKeys = mutableSetOf<String>()
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "ReaderRawTexture")
    }
    private var channel: MethodChannel? = null
    private var released = false

    fun attach(channel: MethodChannel) {
        this.channel = channel
        channel.setMethodCallHandler { call, result ->
            if (Looper.myLooper() == Looper.getMainLooper()) {
                handle(call.method, call.arguments, result)
            } else {
                main.post { handle(call.method, call.arguments, result) }
            }
        }
    }

    private fun handle(method: String, arguments: Any?, result: MethodChannel.Result) {
        when (method) {
            "render" -> render(arguments as? Map<*, *>, result)
            "touch" -> {
                val key = (arguments as? Map<*, *>)?.get("key") as? String
                slots.firstOrNull { it.key == key && it.ready }?.lastUsed =
                    SystemClock.uptimeMillis()
                result.success(null)
            }
            "protect" -> {
                val keys = (arguments as? Map<*, *>)?.get("keys") as? List<*>
                protectedKeys.clear()
                keys?.forEach { (it as? String)?.let(protectedKeys::add) }
                result.success(null)
            }
            "clear" -> {
                clear()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun render(args: Map<*, *>?, result: MethodChannel.Result) {
        if (released || Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            result.success(null)
            return
        }
        val key = args?.get("key") as? String
        val path = args?.get("path") as? String
        val maxWidth = (args?.get("maxWidth") as? Number)?.toInt() ?: 0
        val pixelLimit = (args?.get("pixelLimit") as? Number)?.toInt() ?: 6_000_000
        if (key.isNullOrEmpty() || path.isNullOrEmpty()) {
            result.error("bad_args", "key and path are required", null)
            return
        }

        slots.firstOrNull { it.key == key }?.let { existing ->
            if (existing.path == path && existing.ready) {
                existing.lastUsed = SystemClock.uptimeMillis()
                result.success(payload(existing))
                return
            }
            if (existing.path == path && existing.busy) {
                existing.waiters.add(result)
                return
            }
        }

        val slot = acquireSlot(key) ?: run {
            // A transient full pool must not permanently disable this page.
            result.error("busy", "All raw texture slots are protected or rendering", null)
            return
        }
        if (slot.key != null && slot.key != key) {
            notifyEvicted(slot)
            releaseProducer(slot)
        }
        slot.generation += 1
        slot.busy = true
        slot.ready = false
        slot.key = key
        slot.path = path
        slot.lastUsed = SystemClock.uptimeMillis()
        slot.waiters.add(result)
        val generation = slot.generation

        executor.execute {
            val decoded = try {
                decode(path, maxWidth, pixelLimit)
            } catch (error: Throwable) {
                main.post { finish(slot, generation, null, null, error) }
                return@execute
            }
            main.post {
                if (!isCurrent(slot, generation)) {
                    decoded.bitmap.recycle()
                    return@post
                }
                try {
                    val producer = ensureProducer(slot, decoded.width, decoded.height)
                    slot.sourceWidth = decoded.sourceWidth
                    slot.sourceHeight = decoded.sourceHeight
                    executor.execute {
                        draw(slot, generation, producer, decoded)
                    }
                } catch (error: Throwable) {
                    decoded.bitmap.recycle()
                    finish(slot, generation, null, null, error)
                }
            }
        }
    }

    private fun acquireSlot(key: String): Slot? {
        slots.firstOrNull { it.key == key && !it.busy }?.let { return it }
        slots.firstOrNull { it.key == null && !it.busy }?.let { return it }
        if (slots.size < POOL_SIZE) {
            return Slot().also(slots::add)
        }
        return slots
            .filter { !it.busy && it.key != null && !protectedKeys.contains(it.key) }
            .minByOrNull { it.lastUsed }
    }

    private fun ensureProducer(
        slot: Slot,
        width: Int,
        height: Int,
    ): TextureRegistry.SurfaceProducer {
        val current = slot.producer
        if (current != null && slot.width == width && slot.height == height) {
            return current
        }
        releaseProducer(slot)
        val producer = renderer.createSurfaceProducer()
        producer.setSize(width, height)
        slot.producer = producer
        slot.textureId = producer.id().toInt()
        slot.width = width
        slot.height = height
        producer.setCallback(object : TextureRegistry.SurfaceProducer.Callback {
            override fun onSurfaceDestroyed() {
                main.post {
                    if (slot.producer === producer && slot.ready) {
                        slot.ready = false
                        notifyEvicted(slot)
                    }
                }
            }
        })
        return producer
    }

    private fun draw(
        slot: Slot,
        generation: Int,
        producer: TextureRegistry.SurfaceProducer,
        decoded: Decoded,
    ) {
        val started = SystemClock.uptimeMillis()
        var surface: Surface? = null
        var canvas: Canvas? = null
        var posted = false
        try {
            surface = producer.surface
            if (!surface.isValid) throw IllegalStateException("Surface is not valid")
            canvas = surface.lockHardwareCanvas()
            canvas.drawColor(Color.TRANSPARENT, PorterDuff.Mode.CLEAR)
            canvas.drawBitmap(
                decoded.bitmap,
                null,
                Rect(0, 0, decoded.width, decoded.height),
                paint,
            )
            surface.unlockCanvasAndPost(canvas)
            posted = true
            val drawMs = SystemClock.uptimeMillis() - started
            main.post {
                if (!isCurrent(slot, generation)) return@post
                producer.scheduleFrame()
                finish(slot, generation, decoded, drawMs, null)
            }
        } catch (error: Throwable) {
            if (canvas != null && !posted) {
                runCatching { surface?.unlockCanvasAndPost(canvas) }
            }
            main.post { finish(slot, generation, null, null, error) }
        } finally {
            // Canvas / the posted hardware frame retain their own native refs.
            decoded.bitmap.recycle()
        }
    }

    private fun finish(
        slot: Slot,
        generation: Int,
        decoded: Decoded?,
        drawMs: Long?,
        error: Throwable?,
    ) {
        if (!isCurrent(slot, generation)) return
        slot.busy = false
        slot.ready = decoded != null && error == null
        slot.lastUsed = SystemClock.uptimeMillis()
        val waiters = slot.waiters.toList()
        slot.waiters.clear()
        if (slot.ready) {
            val result = payload(slot)
            Log.i(
                TAG,
                "ready ${slot.width}x${slot.height} source=${slot.sourceWidth}x${slot.sourceHeight} " +
                    "decode=${decoded!!.decodeMs}ms draw=${drawMs}ms texture=${slot.textureId}",
            )
            waiters.forEach { it.success(result) }
        } else {
            if (error is UnsupportedPage) {
                Log.i(TAG, "fallback: ${error.message}")
                waiters.forEach { it.success(null) }
            } else {
                Log.w(TAG, "render failed", error)
                waiters.forEach {
                    it.success(null)
                }
            }
        }
    }

    private fun decode(path: String, maxWidth: Int, pixelLimit: Int): Decoded {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            throw UnsupportedPage("ImageDecoder requires API 28")
        }
        val file = File(path)
        if (!file.isFile || file.length() <= 0L) {
            throw UnsupportedPage("Source file is missing or empty")
        }
        if (isAnimated(file)) throw UnsupportedPage("Animated page")

        val started = SystemClock.uptimeMillis()
        val source = ImageDecoder.createSource(file)
        var width = 0
        var height = 0
        var sourceWidth = 0
        var sourceHeight = 0
        val bitmap = ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
            sourceWidth = info.size.width
            sourceHeight = info.size.height
            if (sourceWidth <= 0 || sourceHeight <= 0) {
                throw UnsupportedPage("Invalid source dimensions")
            }
            if (sourceHeight >= sourceWidth * 4L) {
                throw UnsupportedPage("Tall page uses band decoding")
            }
            if (sourceWidth.toLong() * sourceHeight.toLong() > 32_000_000L) {
                throw UnsupportedPage("Source exceeds native texture budget")
            }
            val widthScale = if (maxWidth > 0 && sourceWidth > maxWidth) {
                maxWidth.toDouble() / sourceWidth.toDouble()
            } else {
                1.0
            }
            width = floor(sourceWidth * widthScale).toInt().coerceAtLeast(1)
            height = floor(sourceHeight * widthScale).toInt().coerceAtLeast(1)
            if (width.toLong() * height.toLong() > pixelLimit.toLong()) {
                throw UnsupportedPage("Decoded page exceeds native texture budget")
            }
            if (width != sourceWidth || height != sourceHeight) {
                decoder.setTargetSize(width, height)
            }
            decoder.allocator = ImageDecoder.ALLOCATOR_HARDWARE
        }
        // Header transforms may adjust the exact decoder output by a pixel.
        width = bitmap.width
        height = bitmap.height
        if (width.toLong() * height.toLong() > pixelLimit.toLong()) {
            bitmap.recycle()
            throw UnsupportedPage("Decoder output exceeds native texture budget")
        }
        return Decoded(
            bitmap,
            width,
            height,
            sourceWidth,
            sourceHeight,
            SystemClock.uptimeMillis() - started,
        )
    }

    private fun isAnimated(file: File): Boolean {
        val header = ByteArray(128)
        val count = FileInputStream(file).use { it.read(header) }
        if (count >= 6) {
            val signature = String(header, 0, 6, Charsets.US_ASCII)
            if (signature.startsWith("GIF8")) return true
        }
        if (count >= 21) {
            val chunk = String(header, 12, 4, Charsets.US_ASCII)
            if (chunk == "VP8X" && (header[20].toInt() and 0x02) != 0) return true
        }
        if (count >= 16) {
            for (i in 12..count - 4) {
                if (header[i] == 'A'.code.toByte() &&
                    header[i + 1] == 'N'.code.toByte() &&
                    header[i + 2] == 'I'.code.toByte() &&
                    header[i + 3] == 'M'.code.toByte()
                ) return true
            }
        }
        return false
    }

    private fun payload(slot: Slot): Map<String, Any?> = mapOf(
        "key" to slot.key,
        "textureId" to slot.textureId,
        "width" to slot.width,
        "height" to slot.height,
        "sourceWidth" to slot.sourceWidth,
        "sourceHeight" to slot.sourceHeight,
    )

    private fun isCurrent(slot: Slot, generation: Int): Boolean =
        !released && slot.generation == generation && slot.busy

    private fun notifyEvicted(slot: Slot) {
        val key = slot.key ?: return
        channel?.invokeMethod(
            "onEvicted",
            mapOf("key" to key, "textureId" to slot.textureId),
        )
    }

    private fun releaseProducer(slot: Slot) {
        slot.ready = false
        slot.producer?.setCallback(null)
        slot.producer?.release()
        slot.producer = null
        slot.textureId = -1
        slot.width = 0
        slot.height = 0
    }

    private fun clear() {
        protectedKeys.clear()
        slots.forEach { slot ->
            slot.generation += 1
            slot.busy = false
            if (slot.key != null) notifyEvicted(slot)
            val waiters = slot.waiters.toList()
            slot.waiters.clear()
            waiters.forEach { it.success(null) }
            releaseProducer(slot)
            slot.key = null
            slot.path = null
        }
    }

    fun releaseAll() {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            released = true
            clear()
            channel?.setMethodCallHandler(null)
            channel = null
            executor.shutdown()
        } else {
            main.post { releaseAll() }
        }
    }

    companion object {
        private const val TAG = "ReaderRawTexture"

        /**
         * Five slots, not four.
         *
         * The reader protects every page whose box is on screen (three at
         * 1840x2944 with ~2900 px tall pages) plus the page about to come in.
         * With four slots that leaves the protection set one member too big,
         * and `acquireSlot` then has to recycle a slot under a page the user is
         * *looking at*: the page drops to its 900 px preview and re-renders
         * ~100 ms later. Measured on device (2026-11-23 log): one page lost
         * its texture 8 times in a single drag, and 9 of 24 page entries were
         * blurry or blank on the frame they appeared. One spare slot is what
         * keeps the page under the finger sharp.
         */
        private const val POOL_SIZE = 6
    }
}
