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
import kotlin.math.sqrt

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

    /**
     * The file exists but is not complete yet, or was truncated.
     *
     * This is *transient*: the cache writes an image while a fetch is still in
     * flight, so a decode that starts a millisecond too early sees a header
     * that promises more bytes than the file holds. It must never reach
     * [ImageDecoder]: on this vendor build (Lenovo TB371FC, ZUI 16) a truncated
     * WebP takes the process down with SIGSEGV in
     * `SkWebpCodec::MakeFromStream` — measured 2026-11-24 17:37:15, tombstone
     * `debuggerd`, backtrace `ImageDecoder_nCreateFd` -> `SkCodec::MakeFromStream`
     * -> `SkWebpCodec::MakeFromStream+204`, fault addr 0x18. A crash is not
     * something Dart can catch, so the check has to happen here.
     */
    private class IncompleteFile(message: String) : Exception(message)

    private val main = Handler(Looper.getMainLooper())
    private val slots = mutableListOf<Slot>()
    private val protectedKeys = mutableSetOf<String>()
    /**
     * Pages the reader has asked to have *ready*, without promising to recycle
     * no one else for them.
     *
     * The distinction is what stops the pool from thrashing. A prefetch that
     * may evict another prefetch is not a prefetch, it is a rotation: the
     * evicted page's widget immediately asks for its texture again (it still
     * wants it), that request evicts the next prefetch, and the whole window
     * spins at decoder speed doing work nobody sees. Measured on device
     * (2026-11-24, six minutes of steady scrolling) as 653 uploads for 383
     * pages — 1.7 full decodes and 14 MB uploads per page actually read, plus
     * 355 slots recycled.
     *
     * So a non-urgent request only recycles a slot that is wanted by nobody.
     * An urgent one — the page is protected, i.e. under the finger — may still
     * take a prefetch's slot, because a visible page must never be blurry.
     */
    private val wantedKeys = mutableSetOf<String>()
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    /**
     * Decoding runs on three threads, drawing on one.
     *
     * One thread was the throughput limit, not the pool: a prefetch window of
     * three pages is three full-size decodes of 1500x2394 hardware bitmaps, and
     * serially that is 600-900 ms. A drag crosses three pages in less than
     * that, so the third one always arrived after its top edge was already on
     * screen — measured on device (2026-11-24) as a 48.6 ms frame while the
     * finger was moving. Three decoders are safe here: [decode] is a pure
     * function of (path, maxWidth, pixelLimit) and every slot guards its own
     * [Slot.generation].
     *
     * Drawing stays serial on [drawer]: `lockHardwareCanvas` +
     * `unlockCanvasAndPost` are cheap and ordering them keeps the posted
     * frames in the same order the decodes finished.
     */
    private val decoder = Executors.newFixedThreadPool(DECODE_THREADS) { runnable ->
        Thread(runnable, "ReaderRawDecode")
    }
    private val drawer = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "ReaderRawDraw")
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
            "want" -> {
                val keys = (arguments as? Map<*, *>)?.get("keys") as? List<*>
                wantedKeys.clear()
                keys?.forEach { (it as? String)?.let(wantedKeys::add) }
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
        // Missing means urgent: a request that predates this flag keeps the old
        // "recycle anyone unprotected" behaviour rather than silently getting
        // weaker.
        val urgent = args?.get("urgent") as? Boolean ?: true
        // A/B switch for the 1:1 decode (see [decode]): `false` restores the
        // old shrink-only behaviour, for comparing texel crawl on device.
        val allowUpscale = args?.get("upscale") as? Boolean ?: true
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

        val slot = acquireSlot(key, urgent) ?: run {
            // A transient full pool must not permanently disable this page.
            result.error("busy", "All raw texture slots are protected or rendering", null)
            return
        }
        if (slot.key != null && slot.key != key) {
            if (wantedKeys.contains(slot.key)) {
                Log.i(TAG, "steal ${slot.key} for $key urgent=$urgent")
            }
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

        decoder.execute {
            val decoded = try {
                decode(path, maxWidth, pixelLimit, allowUpscale)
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
                    drawer.execute {
                        draw(slot, generation, producer, decoded)
                    }
                } catch (error: Throwable) {
                    decoded.bitmap.recycle()
                    finish(slot, generation, null, null, error)
                }
            }
        }
    }

    private fun acquireSlot(key: String, urgent: Boolean): Slot? {
        slots.firstOrNull { it.key == key && !it.busy }?.let { return it }
        slots.firstOrNull { it.key == null && !it.busy }?.let { return it }
        if (slots.size < POOL_SIZE) {
            return Slot().also(slots::add)
        }
        // A prefetch may only take a slot nobody wants; a visible page may take
        // a prefetch's. See [wantedKeys].
        return slots
            .filter { slot ->
                !slot.busy &&
                    slot.key != null &&
                    !protectedKeys.contains(slot.key) &&
                    (urgent || !wantedKeys.contains(slot.key))
            }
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
            } else if (error is IncompleteFile) {
                // Not a failure of this page, only of this moment: the file is
                // still being written. Dart retries these the way it retries
                // `busy` instead of permanently dropping to the bitmap path.
                Log.i(TAG, "incomplete, will retry: ${error.message}")
                waiters.forEach {
                    it.error("incomplete", error.message, null)
                }
            } else {
                Log.w(TAG, "render failed", error)
                waiters.forEach {
                    it.success(null)
                }
            }
        }
    }

    private fun decode(
        path: String,
        maxWidth: Int,
        pixelLimit: Int,
        allowUpscale: Boolean,
    ): Decoded {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            throw UnsupportedPage("ImageDecoder requires API 28")
        }
        val file = File(path)
        if (!file.isFile || file.length() <= 0L) {
            throw UnsupportedPage("Source file is missing or empty")
        }
        if (isAnimated(file)) throw UnsupportedPage("Animated page")
        // Before the decoder, not after: see [IncompleteFile].
        requireComplete(file)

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
            // Decode to the width the page is actually painted at, in *both*
            // directions. Only shrinking (the previous `sourceWidth >
            // maxWidth` guard) left a 1500 px scan painted across a 1840 px
            // viewport, i.e. a 1.2267x upscale by the sampler. That ratio is
            // what makes the picture crawl while it moves: the scroll offset
            // is a continuous position, so every frame lands the page on a
            // different non-integer texel phase, the bilinear kernel mixes in
            // different proportions each frame, and the apparent sharpness of
            // every edge oscillates. It is invisible when the page is still,
            // grows with scroll speed (25 > 15), and a 60 fps screen capture
            // cannot resolve it — which is exactly the report and exactly why
            // every geometry probe came back clean.
            //
            // Decoding 1:1 removes the resample: the sampler is then a pure
            // integer translation of texels. Costs ~50% more texture memory
            // (14.4 MB -> 21.6 MB at 1840x2937) and ~50% more decode time on
            // a worker thread; both are off the scroll path.
            val requested = if (maxWidth > 0) {
                maxWidth.toDouble() / sourceWidth.toDouble()
            } else {
                1.0
            }
            var scale = requested
            // A page that cannot be drawn 1:1 inside the budget is scaled down
            // instead of being rejected: rejecting it drops the page to the
            // bitmap path, which is slower *and* still non-integer.
            val budgetScale = sqrt(
                // 2% headroom: the decoder may emit a pixel more than asked,
                // and the post-decode check below rejects an over-budget page
                // outright rather than shrinking it.
                pixelLimit.toDouble() * 0.98 /
                    (sourceWidth.toDouble() * sourceHeight.toDouble()),
            )
            if (scale > budgetScale) scale = budgetScale
            if (!allowUpscale && scale > 1.0) scale = 1.0
            width = floor(sourceWidth * scale).toInt().coerceAtLeast(1)
            height = floor(sourceHeight * scale).toInt().coerceAtLeast(1)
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

    /**
     * Rejects a container whose declared length is longer than the file.
     *
     * Three formats are checked because they are the three the reader sees, and
     * each has a cheap, unambiguous end marker:
     *
     *  * RIFF/WEBP — bytes 4..8 hold the payload size; `size + 8` must fit.
     *  * PNG — the last chunk is `IEND`.
     *  * JPEG — the stream ends with `FFD9`.
     *
     * Anything else is handed to the decoder unchanged: an unknown container
     * gets whatever error the platform gives it, which is a Java exception and
     * therefore safe.
     */
    private fun requireComplete(file: File) {
        val length = file.length()
        val header = ByteArray(16)
        val read = FileInputStream(file).use { it.read(header) }
        if (read < 12) throw IncompleteFile("header is $read bytes")
        fun ascii(at: Int, count: Int) =
            String(header, at, count, Charsets.US_ASCII)

        when {
            ascii(0, 4) == "RIFF" && ascii(8, 4) == "WEBP" -> {
                var declared = 0L
                for (i in 7 downTo 4) {
                    declared = (declared shl 8) or (header[i].toLong() and 0xFF)
                }
                // `declared` is the RIFF payload; the file also holds the
                // 8-byte RIFF/WEBP preamble in front of it.
                if (declared + 8L > length) {
                    throw IncompleteFile(
                        "webp declares ${declared + 8} bytes, file has $length",
                    )
                }
            }
            header[0] == 0x89.toByte() && ascii(1, 3) == "PNG" -> {
                // A whole kilobyte of tail, not the last sixteen bytes: some
                // pipelines append metadata after `IEND`, and rejecting a valid
                // page would leave it on its preview forever.
                val tail = readTail(file, length, 1024)
                if (tail == null || !String(tail, Charsets.ISO_8859_1).contains("IEND")) {
                    throw IncompleteFile("png has no IEND chunk")
                }
            }
            header[0] == 0xFF.toByte() && header[1] == 0xD8.toByte() -> {
                val tail = readTail(file, length, 1024)
                var found = false
                if (tail != null) {
                    for (i in tail.size - 2 downTo 0) {
                        if (tail[i] == 0xFF.toByte() && tail[i + 1] == 0xD9.toByte()) {
                            found = true
                            break
                        }
                    }
                }
                if (!found) throw IncompleteFile("jpeg has no EOI marker")
            }
        }
    }

    private fun readTail(file: File, length: Long, count: Int): ByteArray? {
        // A small but complete image is shorter than the window; read what
        // there is instead of declaring a complete file incomplete.
        val size = minOf(count.toLong(), length).toInt()
        if (size <= 0) return null
        val tail = ByteArray(size)
        return try {
            java.io.RandomAccessFile(file, "r").use { raf ->
                raf.seek(length - size)
                raf.readFully(tail)
            }
            tail
        } catch (_: Throwable) {
            null
        }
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
        wantedKeys.clear()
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
            decoder.shutdown()
            drawer.shutdown()
        } else {
            main.post { releaseAll() }
        }
    }

    companion object {
        private const val TAG = "ReaderRawTexture"

        /**
         * Eight slots: a screen of pages, the pages ahead of it, and slack.
         *
         * The protection set is now "every page on screen plus three pages
         * ahead", which is six at 1254 px tall pages on a 1273 px viewport. Six
         * slots meant wanted and protected together exactly filled the pool, so
         * every new upload had to evict somebody — measured on device
         * (2026-11-24) as six pages rotating through the pool 20 times each in
         * ten seconds. Two spare slots end that contention; ~28 MB of texture
         * memory on a device that was using 49 MB of `Gfx dev` in total.
         *
         * Earlier note, kept because it is still the reason front slots are
         * generous: five slots, not four.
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
        private const val POOL_SIZE = 8
        private const val DECODE_THREADS = 3
    }
}
