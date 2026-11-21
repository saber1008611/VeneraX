package io.github.kyosee.venera

import android.view.Surface
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry

/**
 * C2 experiment: page images rendered into a Flutter external texture.
 *
 * Flutter's Impeller renderer backs `SurfaceProducer` with an ImageReader of
 * AHardwareBuffers, so whatever we draw into the producer's Surface reaches the
 * compositor without a CPU round-trip or a texture upload. This class owns the
 * Dart-facing side (channel `venera/reader_texture`) and the producer lifetime;
 * the EGL/GL side lives in `cpp/flutter_texture.cpp`.
 */
class ReaderTextures(private val registry: TextureRegistry) {
    companion object {
        init {
            System.loadLibrary("venera_acnet")
        }

        @JvmStatic
        external fun nativeCreate(surface: Surface, width: Int, height: Int): Long

        external fun nativeRelease(handle: Long)

        @JvmStatic
        external fun nativePageSlotAttach(handle: Long): Int

        @JvmStatic
        external fun nativePageSlotFindToken(token: Long): Int

        @JvmStatic
        external fun nativePageSlotPresent(index: Int, token: Long): Boolean

        @JvmStatic
        external fun nativePageSlotInfo(index: Int): IntArray?
        @JvmStatic
        external fun nativePageSlotPutPixels(
            token: Long,
            pixels: ByteArray,
            width: Int,
            height: Int,
        ): Boolean

        @JvmStatic
        external fun nativePageSlotPin(tokens: LongArray)

        @JvmStatic
        external fun nativePageSlotRelease()

    }

    private class Entry(
        val producer: TextureRegistry.SurfaceProducer,
        var handle: Long,
        var width: Int,
        var height: Int,
    )

    private val entries = HashMap<Long, Entry>()

    fun attach(channel: MethodChannel) {
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {

                    "createPageSlots" -> {
                        val count = call.argument<Int>("count") ?: 0
                        val width = call.argument<Int>("width") ?: 0
                        val height = call.argument<Int>("height") ?: 0
                        if (count <= 0 || width <= 0 || height <= 0) {
                            result.error("invalid_size", "count/width/height must be > 0", null)
                            return@setMethodCallHandler
                        }
                        result.success(createPageSlots(count, width, height))
                    }

                    "pageSlotForToken" -> {
                        val token = call.argument<String>("token")?.toLongOrNull()
                        result.success(if (token == null) null else pageSlotForToken(token))
                    }

                    "presentPageSlot" -> {
                        val index = call.argument<Int>("index") ?: -1
                        val token = call.argument<String>("token")?.toLongOrNull()
                        if (token == null) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        // eglSwapBuffers can block for tens of milliseconds when the
                        // producer's buffer queue is full. Running it on the platform
                        // thread delayed input and vsync delivery (measured 41.9 ms).
                        // Serialize presents on a worker and reply from there.
                        presentExecutor.execute {
                            val ok = presentPageSlot(index, token)
                            mainHandler.post {
                                // A delayed reply must never schedule a slot that has
                                // since been recycled for another page.
                                val current = ok && nativePageSlotFindToken(token) == index
                                if (current) {
                                    pageSlots.getOrNull(index)?.producer?.scheduleFrame()
                                }
                                // Give the compositor one frame with the freshly
                                // produced buffer before Dart swaps the page to
                                // this texture. Reporting immediately made the
                                // first sampled frame white. The Dart layer still
                                // waits for a real raster frame before revealing.
                                mainHandler.postDelayed(
                                    { result.success(current) },
                                    32L,
                                )
                            }
                        }
                    }

                    "pinTokens" -> {
                        @Suppress("UNCHECKED_CAST")
                        val tokens = (call.argument<List<Number>>("tokens") ?: emptyList())
                            .map { it.toLong() }
                            .toLongArray()
                        pinTokens(tokens)
                        result.success(null)
                    }

                    "putPagePixels" -> {
                        val token = call.argument<String>("token")?.toLongOrNull()
                        val path = call.argument<String>("path")
                        val width = call.argument<Int>("width") ?: 0
                        val height = call.argument<Int>("height") ?: 0
                        if (token == null || path.isNullOrEmpty()) {
                            result.success(false)
                        } else {
                            pagePixelExecutor.execute {
                                val ok = putPagePixels(token, path, width, height)
                                mainHandler.post { result.success(ok) }
                            }
                        }
                    }

                    "releasePageSlots" -> {
                        releasePageSlots()
                        result.success(null)
                    }

                    "release" -> {
                        val handle = call.argument<String>("handle")?.toLongOrNull()
                        release(handle)
                        result.success(null)
                    }

                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error("reader_texture", error.message, null)
            }
        }
    }

    private val pagePixelExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val presentExecutor = java.util.concurrent.Executors.newSingleThreadExecutor()
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

    // Decodes an enhanced page from the disk cache and hands the pixels to the
    // native slot pool. Runs off the platform thread: a 3.7MP JPEG costs tens of
    // milliseconds, and the reader is usually scrolling while this happens.
    private fun putPagePixels(token: Long, path: String, width: Int, height: Int): Boolean {
        return try {
            val options = android.graphics.BitmapFactory.Options()
            options.inPreferredConfig = android.graphics.Bitmap.Config.ARGB_8888
            val decoded = android.graphics.BitmapFactory.decodeFile(path, options)
                ?: return false
            val targetWidth = if (width > 0) width else decoded.width
            val targetHeight = if (height > 0) height else decoded.height
            val scaled = if (decoded.width == targetWidth && decoded.height == targetHeight) {
                decoded
            } else {
                android.graphics.Bitmap.createScaledBitmap(decoded, targetWidth, targetHeight, true)
            }
            val buffer = java.nio.ByteBuffer.allocate(scaled.byteCount)
            scaled.copyPixelsToBuffer(buffer)
            val pixels = buffer.array()
            val scaledWidth = scaled.width
            val scaledHeight = scaled.height
            if (scaled !== decoded) scaled.recycle()
            decoded.recycle()
            android.util.Log.i(
                "ReaderTexture",
                "decoded cached page ${scaledWidth}x${scaledHeight} token=$token",
            )
            nativePageSlotPutPixels(token, pixels, scaledWidth, scaledHeight)
        } catch (t: Throwable) {
            android.util.Log.e("ReaderTexture", "putPagePixels failed: ${t.message}")
            false
        }
    }

    private fun release(handle: Long?) {
        val entry = entries.remove(handle) ?: return
        nativeRelease(entry.handle)
        entry.producer.release()
    }


    // --- C2: page texture slots -------------------------------------------
    // Each slot owns its own SurfaceProducer; the upscale worker fills the
    // AHardwareBuffer behind slot N with the Vulkan copy of a finished page.

    private val pageSlots = ArrayList<Entry?>()

    private fun createPageSlots(count: Int, width: Int, height: Int): List<Int> {
        val ids = ArrayList<Int>(count)
        for (i in 0 until count) {
            val producer = registry.createSurfaceProducer()
            producer.setSize(width, height)
            val surface = producer.surface
            if (surface == null) {
                producer.release()
                ids.add(-1)
                pageSlots.add(null)
                continue
            }
            val handle = nativeCreate(surface, width, height)
            if (handle == 0L) {
                producer.release()
                ids.add(-1)
                pageSlots.add(null)
                continue
            }
            val entry = Entry(producer, handle, width, height)
            entries[handle] = entry
            val index = nativePageSlotAttach(handle)
            if (index != pageSlots.size) {
                // Native refused the slot; drop it instead of desyncing indices.
                nativeRelease(handle)
                entries.remove(handle)
                producer.release()
                ids.add(-1)
                pageSlots.add(null)
                continue
            }
            pageSlots.add(entry)
            ids.add(producer.id().toInt())
        }
        return ids
    }

    private fun pageSlotForToken(token: Long): Map<String, Any>? {
        val index = nativePageSlotFindToken(token)
        if (index < 0) return null
        val info = nativePageSlotInfo(index) ?: return null
        if (info.size < 3 || info[2] == 0) return null
        val entry = pageSlots.getOrNull(index) ?: return null
        return mapOf(
            "index" to index,
            "token" to token,
            "textureId" to entry.producer.id(),
            "width" to info[0],
            "height" to info[1],
        )
    }

    private fun presentPageSlot(index: Int, token: Long): Boolean {
        if (pageSlots.getOrNull(index) == null) return false
        return nativePageSlotPresent(index, token)
    }

    private fun pinTokens(tokens: LongArray) {
        nativePageSlotPin(tokens)
    }

    private fun releasePageSlots() {
        nativePageSlotRelease()
        for (entry in pageSlots) {
            if (entry != null) {
                entries.remove(entry.handle)
                nativeRelease(entry.handle)
                entry.producer.release()
            }
        }
        pageSlots.clear()
    }

    fun releaseAll() {
        for (handle in entries.keys.toList()) {
            release(handle)
        }
    }
}
