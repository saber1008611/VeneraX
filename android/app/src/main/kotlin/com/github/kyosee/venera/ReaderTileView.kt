package io.github.kyosee.venera

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.BitmapRegionDecoder
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import android.util.LruCache
import android.view.View
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/**
 * EXPERIMENT (milestone 1): draw one page the way a native reader would.
 *
 * The Flutter reader uploads a whole page as a single texture, so every frame
 * that shows a fresh page pays for it (measured: 7~11ms of raster time, and a
 * 30ms build on the frame the image arrives). Mihon avoids that by decoding
 * only the visible region into small tiles, so a texture is at most 512x512.
 *
 * This view is that idea reduced to its smallest form: one image file, a
 * scroll offset and a scale, decoded tile by tile into an LruCache and drawn
 * straight onto the canvas. It exists to answer one question before we commit
 * to the full rewrite: does a platform view composited next to Flutter content
 * stay smooth at 144Hz, or does hybrid composition cost more than the texture
 * upload we are trying to remove?
 */
class ReaderTileView(
    context: Context,
    messenger: BinaryMessenger,
    id: Int,
) : PlatformView {

    private val view = TileView(context)
    private val channel = MethodChannel(messenger, "venera/reader_tiles_$id")

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "setPage" -> {
                    val args = call.arguments as? Map<*, *>
                    if (args == null) {
                        result.error("bad_args", "setPage needs a map", null)
                        return@setMethodCallHandler
                    }
                    view.setPage(
                        path = args["path"] as? String,
                        width = (args["width"] as? Number)?.toInt() ?: 0,
                        height = (args["height"] as? Number)?.toInt() ?: 0,
                    )
                    result.success(view.pageSize())
                }
                "setViewport" -> {
                    val args = call.arguments as? Map<*, *>
                    if (args == null) {
                        result.error("bad_args", "setViewport needs a map", null)
                        return@setMethodCallHandler
                    }
                    view.setViewport(
                        offsetY = (args["offsetY"] as? Number)?.toFloat() ?: 0f,
                        scale = (args["scale"] as? Number)?.toFloat() ?: 1f,
                    )
                    result.success(null)
                }
                "stats" -> result.success(view.stats())
                else -> result.notImplemented()
            }
        }
    }

    override fun getView(): View = view

    override fun dispose() {
        channel.setMethodCallHandler(null)
        view.release()
    }
}

class ReaderTileViewFactory(private val messenger: BinaryMessenger) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, id: Int, args: Any?): PlatformView =
        ReaderTileView(context, messenger, id)
}

/**
 * Decodes the visible part of one tall image in [TILE] pixel squares.
 *
 * Everything here runs on the platform thread except the decode itself, which
 * goes to a single worker so a fling never queues dozens of decodes: a newer
 * scroll position bumps [generation] and stale results are dropped instead of
 * being drawn.
 */
private class TileView(context: Context) : View(context) {

    private companion object {
        const val TILE = 512
        const val CACHE_BYTES = 48 * 1024 * 1024
    }

    private var decoder: BitmapRegionDecoder? = null
    private var imageWidth = 0
    private var imageHeight = 0
    private var offsetY = 0f
    private var scale = 1f

    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val tiles = object : LruCache<Long, Bitmap>(CACHE_BYTES) {
        override fun sizeOf(key: Long, value: Bitmap): Int = value.byteCount
    }

    private val worker = Executors.newSingleThreadExecutor()
    private val generation = AtomicInteger(0)
    private var decodeCount = 0
    private var lastDrawMicros = 0L

    init {
        setBackgroundColor(Color.BLACK)
    }

    fun setPage(path: String?, width: Int, height: Int) {
        generation.incrementAndGet()
        decoder?.recycle()
        decoder = null
        tiles.evictAll()
        if (path == null) {
            invalidate()
            return
        }
        decoder = try {
            BitmapRegionDecoder.newInstance(path, false)
        } catch (e: Exception) {
            null
        }
        // The probe does not have to know the page size: the decoder does.
        val d = decoder
        imageWidth = if (width > 0) width else d?.width ?: 0
        imageHeight = if (height > 0) height else d?.height ?: 0
        invalidate()
    }

    fun setViewport(offsetY: Float, scale: Float) {
        if (offsetY == this.offsetY && scale == this.scale) return
        this.offsetY = offsetY
        this.scale = scale
        // A new position invalidates any decode that was still queued.
        generation.incrementAndGet()
        invalidate()
    }

    fun stats(): Map<String, Any> = mapOf(
        "decodes" to decodeCount,
        "tiles" to tiles.size(),
        "lastDrawMicros" to lastDrawMicros,
    )

    fun pageSize(): Map<String, Any> = mapOf(
        "width" to imageWidth,
        "height" to imageHeight,
    )

    fun release() {
        generation.incrementAndGet()
        decoder?.recycle()
        decoder = null
        tiles.evictAll()
        worker.shutdownNow()
    }

    override fun onDraw(canvas: Canvas) {
        val started = System.nanoTime()
        val d = decoder
        if (d == null || imageWidth <= 0 || imageHeight <= 0) {
            super.onDraw(canvas)
            return
        }
        // Source rectangle that the viewport shows, in image pixels.
        val viewW = width.toFloat()
        val viewH = height.toFloat()
        val srcW = (viewW / scale).toInt().coerceAtMost(imageWidth)
        val srcTop = offsetY.toInt().coerceIn(0, (imageHeight - 1).coerceAtLeast(0))
        val srcH = (viewH / scale).toInt().coerceAtMost(imageHeight - srcTop).coerceAtLeast(1)

        val gen = generation.get()
        val dstScale = scale

        var ty = srcTop / TILE
        val lastTy = (srcTop + srcH - 1) / TILE
        while (ty <= lastTy) {
            var tx = 0
            val lastTx = (srcW - 1) / TILE
            while (tx <= lastTx) {
                val key = (tx.toLong() shl 32) or ty.toLong()
                val cached = tiles.get(key)
                if (cached != null) {
                    drawTile(canvas, cached, tx, ty, srcTop, dstScale)
                } else {
                    requestTile(d, gen, key, tx, ty)
                }
                tx++
            }
            ty++
        }
        lastDrawMicros = (System.nanoTime() - started) / 1000
    }

    private fun drawTile(
        canvas: Canvas,
        bmp: Bitmap,
        tx: Int,
        ty: Int,
        srcTop: Int,
        dstScale: Float,
    ) {
        val src = Rect(
            0, 0,
            bmp.width, bmp.height,
        )
        val dst = Rect(
            (tx * TILE * dstScale).toInt(),
            ((ty * TILE - srcTop) * dstScale).toInt(),
            ((tx * TILE + bmp.width) * dstScale).toInt(),
            ((ty * TILE + bmp.height - srcTop) * dstScale).toInt(),
        )
        canvas.drawBitmap(bmp, src, dst, paint)
    }

    private fun requestTile(
        d: BitmapRegionDecoder,
        gen: Int,
        key: Long,
        tx: Int,
        ty: Int,
    ) {
        val left = tx * TILE
        val top = ty * TILE
        val right = (left + TILE).coerceAtMost(imageWidth)
        val bottom = (top + TILE).coerceAtMost(imageHeight)
        if (right <= left || bottom <= top) return
        worker.execute {
            if (generation.get() != gen) return@execute
            val bmp = try {
                d.decodeRegion(
                    Rect(left, top, right, bottom),
                    BitmapFactory.Options().apply { inPreferredConfig = Bitmap.Config.ARGB_8888 },
                )
            } catch (e: Exception) {
                null
            }
            if (bmp == null) return@execute
            if (generation.get() != gen) return@execute
            post {
                decodeCount++
                tiles.put(key, bmp)
                invalidate()
            }
        }
    }
}
