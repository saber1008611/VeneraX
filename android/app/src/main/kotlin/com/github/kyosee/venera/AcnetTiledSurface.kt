package io.github.kyosee.venera

import android.graphics.Bitmap
import android.graphics.BitmapRegionDecoder
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.util.Log
import android.view.Surface
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.util.concurrent.ConcurrentHashMap

/**
 * Renders enhanced pages into Flutter Textures.
 *
 * Flutter uploads a whole image the first time it paints it, and an enhanced
 * page is 3.7 MP (15 MB) — far more than a 144 Hz frame budget (6.9 ms), so
 * every page that scrolled into view cost one over-budget frame no matter how
 * the upscaler was scheduled. These surfaces keep pages outside Flutter's image
 * pipeline entirely: the file is decoded in bands on a private thread and
 * pushed straight onto a GPU surface, so the reader only composites a texture
 * it already owns.
 *
 * Textures are keyed by file path and kept alive across scroll passes: a page
 * that leaves the viewport and comes back reuses the texture it already owns
 * instead of decoding the file again. Without that, scrolling back and forth
 * allocated a fresh 15 MB buffer per pass, and the pages that could not get one
 * rendered blank.
 */
/// Height of one decoded band. Small enough that the first band appears almost
/// immediately (a 256 px band of a 1840 px wide page is ~1.8 MB), large enough
/// that a whole page is about eleven draws.
private const val BAND_HEIGHT = 256

/// How many finished textures stay resident. Each one holds a full-page buffer
/// (about 15 MB at 3.7 MP), so this is the ceiling on GPU memory the reader
/// spends on pages the user is not looking at.
private const val MAX_RESIDENT_PAGES = 16

private const val TAG = "AcnetSurface"

class AcnetTiledSurface(private val engine: FlutterEngine) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "venera/acnet_surface"
    }

    private val pages = ConcurrentHashMap<Int, TiledPage>()
    private val byPath = HashMap<String, TiledPage>()
    private var nextId = 1

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "create" -> result.success(create(call.argument<String>("path"), false))
            "warm" -> {
                // Prefetch: allocate the texture while the view is idle so the
                // first scroll over the page is a composite, not an allocation.
                create(call.argument<String>("path"), true)
                result.success(null)
            }
            "release" -> {
                val path = call.argument<String>("path")
                if (path != null) release(path)
                result.success(null)
            }
            "dispose" -> {
                val id = call.argument<Int>("id")
                if (id != null) {
                    pages[id]?.let { page ->
                        page.dispose()
                        pages.remove(page.id)
                        byPath.remove(page.path)
                    }
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    @Synchronized
    private fun create(path: String?, prefetch: Boolean): Int? {
        if (path == null) return null
        byPath[path]?.let { existing ->
            if (!prefetch) existing.refs++
            existing.touch()
            Log.i(TAG, "reuse id=${existing.id} refs=${existing.refs} path=$path")
            return existing.id
        }
        evictIfNeeded()
        val entry = try {
            engine.renderer.createSurfaceTexture()
        } catch (e: Throwable) {
            Log.w(TAG, "createSurfaceTexture failed", e)
            return null
        }
        val id = nextId++
        Log.i(TAG, "create id=$id path=$path")
        val page = TiledPage(engine, id, entry, path)
        if (prefetch) page.refs = 0
        pages[id] = page
        byPath[path] = page
        page.start()
        return id
    }

    @Synchronized
    private fun release(path: String) {
        val page = byPath[path] ?: return
        page.refs--
        page.touch()
        Log.i(TAG, "release id=${page.id} refs=${page.refs}")
    }

    /// Drops the least recently used idle texture once the pool is full.
    @Synchronized
    private fun evictIfNeeded() {
        if (byPath.size < MAX_RESIDENT_PAGES) return
        val victim = byPath.values
            .filter { it.refs <= 0 }
            .minByOrNull { it.lastUsed }
            ?: return
        Log.i(TAG, "evict id=${victim.id} path=${victim.path}")
        byPath.remove(victim.path)
        pages.remove(victim.id)
        victim.dispose()
    }
}

private class TiledPage(
    @Suppress("unused") private val engine: FlutterEngine,
    val id: Int,
    private val entry: TextureRegistry.SurfaceTextureEntry,
    val path: String,
) {
    private val surface = Surface(entry.surfaceTexture())
    private val thread = HandlerThread("acnet-tile-$id").apply { start() }
    private val handler = Handler(thread.looper)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val bands = HashMap<Int, Bitmap>()
    @Volatile private var repaints = 0

    @Volatile private var disposed = false
    @Volatile private var width = 0
    @Volatile private var height = 0
    @Volatile var refs = 1
    @Volatile var lastUsed = System.currentTimeMillis()

    fun touch() {
        lastUsed = System.currentTimeMillis()
    }

    fun start() {
        handler.post { decode() }
    }

    private fun decode() {
        val options = BitmapFactory.Options().apply { inSampleSize = 8 }
        val preview = try {
            BitmapRegionDecoder.newInstance(path, false)?.let { decoder ->
                val full = Rect(0, 0, decoder.width, decoder.height)
                val bmp = decoder.decodeRegion(full, options)
                decoder.recycle()
                bmp
            }
        } catch (e: Throwable) {
            Log.w(TAG, "preview failed: $path", e)
            null
        }

        val decoder = try {
            BitmapRegionDecoder.newInstance(path, false)
        } catch (e: Throwable) {
            Log.w(TAG, "open failed: $path", e)
            null
        }
        if (decoder == null) {
            Log.w(TAG, "decoder null for $path")
            clear(Color.DKGRAY)
            return
        }
        width = decoder.width
        height = decoder.height
        Log.i(TAG, "opened $width x $height")
        // The surface must match the page, not the viewport: Flutter places the
        // texture in the page slot and clips it, so the reader never re-uploads
        // anything while scrolling.
        entry.surfaceTexture().setDefaultBufferSize(width, height)

        // A blurry full-page pass first, so the slot is never blank while the
        // sharp bands are still being decoded.
        if (preview != null) {
            clearThen { canvas ->
                canvas.drawColor(Color.WHITE)
                canvas.drawBitmap(preview, null, Rect(0, 0, width, height), paint)
            }
            preview.recycle()
        } else {
            clear(Color.WHITE)
        }

        var top = 0
        while (top < height && !disposed) {
            val h = minOf(BAND_HEIGHT, height - top)
            val bitmap = try {
                decoder.decodeRegion(Rect(0, top, width, top + h), null)
            } catch (e: Throwable) {
                Log.w(TAG, "decode band $top failed", e)
                null
            }
            if (bitmap == null) break
            bands[top] = bitmap
            repaint()
            if (top == 0) Log.i(TAG, "first band drawn")
            top += h
        }
        decoder.recycle()
        // Every band is on the surface now; the bitmaps are dead weight from
        // here (about 11 MB per page) because the surface is not touched again
        // unless something changes.
        Log.i(TAG, "all bands drawn, repaints=$repaints")
        bands.values.forEach { it.recycle() }
        bands.clear()
    }

    /// Draws every band decoded so far.
    ///
    /// A SurfaceTexture hands out a different buffer on each lock, so the
    /// previous frame cannot be relied on: the whole (cheap, few-band) content
    /// is redrawn each time instead of patching one rect.
    private fun repaint() {
        if (disposed) return
        clearThen { canvas ->
            canvas.drawColor(Color.WHITE)
            for ((top, bitmap) in bands) {
                val dst = Rect(0, top, width, top + bitmap.height)
                canvas.drawBitmap(bitmap, null, dst, paint)
            }
        }
    }

    private fun clear(color: Int) = clearThen { canvas -> canvas.drawColor(color) }

    private inline fun clearThen(draw: (Canvas) -> Unit) {
        if (disposed) return
        val canvas: Canvas = try {
            val c = surface.lockHardwareCanvas()
            if (repaints < 3) Log.i(TAG, "lockHardwareCanvas ok (repaint $repaints)")
            c
        } catch (e: Throwable) {
            Log.w(TAG, "lockHardwareCanvas failed: $e")
            try {
                surface.lockCanvas(null)
            } catch (e2: Throwable) {
                Log.w(TAG, "lockCanvas failed too", e2)
                return
            }
        }
        repaints++
        try {
            draw(canvas)
        } catch (e: Throwable) {
            Log.w(TAG, "draw failed", e)
        } finally {
            try {
                surface.unlockCanvasAndPost(canvas)
            } catch (_: Throwable) {
            }
        }
    }

    fun dispose() {
        disposed = true
        Log.i(TAG, "dispose id=$id")
        handler.post {
            bands.values.forEach { it.recycle() }
            bands.clear()
            surface.release()
            thread.quitSafely()
            // Releasing the texture entry talks to the engine and is @UiThread
            // only: doing it here killed the process with
            // "Methods marked with @UiThread must be executed on the main thread".
            mainHandler.post { entry.release() }
        }
    }
}
