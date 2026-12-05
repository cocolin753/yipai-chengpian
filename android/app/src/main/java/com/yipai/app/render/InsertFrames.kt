package com.yipai.app.render

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.MediaMetadataRetriever
import java.io.File
import kotlin.math.roundToInt

/** 一处配图：素材文件 + 成品时间轴上的起止（秒） */
data class RenderInsert(val file: File, val isVideo: Boolean, val start: Double, val end: Double)

/**
 * 成品里插图那几秒的画面来源（只在导出线程上顺序调用）。
 * - 图片：解码一次，缩到刚好铺满画面的大小，之后每帧直接用
 * - 视频：MediaMetadataRetriever 按帧序号成批顺序解码，取到后立即缩小，只留当前一批在内存里
 */
class InsertFrames(private val inserts: List<RenderInsert>, private val width: Int, private val height: Int) {
    class Frame(val key: String, val bitmap: Bitmap)

    private var current = -1
    private var still: Bitmap? = null
    private var retriever: MediaMetadataRetriever? = null
    private var frameCount = 0
    private var fps = 30.0
    private var rotation = 0
    private var rawWidth = 0
    private var rawHeight = 0
    private var chunkStart = 0
    private var chunk: List<Bitmap> = emptyList()
    private var chunkSize = 1

    /** 成品时间 t 秒时的配图画面；这一刻没有插图（或素材读不出）返回 null */
    fun frameAt(t: Double): Frame? {
        val idx = inserts.indexOfFirst { t >= it.start && t < it.end }
        if (idx < 0) return null
        if (idx != current) open(idx)
        val ins = inserts[idx]
        if (!ins.isVideo) return still?.let { Frame("$idx", it) }
        val r = retriever ?: return null
        if (frameCount <= 0) return null
        val n = ((t - ins.start) * fps).toInt().coerceIn(0, frameCount - 1)
        if (n !in chunkStart until chunkStart + chunk.size) {
            chunk.forEach { it.recycle() }
            chunk = emptyList()
            val raw = runCatching { r.getFramesAtIndex(n, minOf(chunkSize, frameCount - n)) }.getOrNull().orEmpty()
            chunk = raw.map { scaled(upright(it)) }
            chunkStart = n
            if (chunk.isEmpty()) return null
        }
        return Frame("$idx:$n", chunk[n - chunkStart])
    }

    private fun open(idx: Int) {
        release()
        current = idx
        val ins = inserts[idx]
        if (!ins.isVideo) {
            still = decodeStill(ins.file)
            return
        }
        val r = MediaMetadataRetriever()
        try {
            r.setDataSource(ins.file.path)
            frameCount = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_FRAME_COUNT)?.toIntOrNull() ?: 0
            val durMs = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toDoubleOrNull() ?: 0.0
            fps = if (durMs > 0 && frameCount > 0) frameCount / (durMs / 1000.0) else 30.0
            rotation = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            rawWidth = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 1920
            rawHeight = r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 1080
            // 一批解码的原始帧不超过约 96MB（1080p 约 12 帧，4K 约 3 帧）
            chunkSize = (CHUNK_BYTES / (rawWidth.toLong() * rawHeight * 4)).toInt().coerceIn(1, 12)
            retriever = r
        } catch (e: Exception) {
            r.release()
            frameCount = 0
        }
    }

    /** 有的机型取出的帧没按旋转标记摆正：帧还是原始（未旋转）尺寸时自己转 */
    private fun upright(b: Bitmap): Bitmap {
        if (rotation % 180 == 0 || rawWidth == rawHeight) return b
        if (b.width != rawWidth || b.height != rawHeight) return b
        val m = Matrix().apply { postRotate(rotation.toFloat()) }
        return Bitmap.createBitmap(b, 0, 0, b.width, b.height, m, true).also { if (it !== b) b.recycle() }
    }

    /** 缩到刚好铺满画面（等比，短边对齐），省内存 */
    private fun scaled(b: Bitmap): Bitmap {
        val s = maxOf(width.toDouble() / b.width, height.toDouble() / b.height)
        if (s >= 1.0) return b
        val w = maxOf((b.width * s).roundToInt(), 1)
        val h = maxOf((b.height * s).roundToInt(), 1)
        return Bitmap.createScaledBitmap(b, w, h, true).also { if (it !== b) b.recycle() }
    }

    private fun decodeStill(file: File): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.path, bounds)
        if (bounds.outWidth <= 0) return null
        var sample = 1
        while (bounds.outWidth / (sample * 2) >= width && bounds.outHeight / (sample * 2) >= height) sample *= 2
        val b = BitmapFactory.decodeFile(file.path, BitmapFactory.Options().apply { inSampleSize = sample }) ?: return null
        return scaled(b)
    }

    /** 不主动 recycle 位图：导出被取消时导出线程可能还在用，交给 GC 回收 */
    fun release() {
        still = null
        chunk = emptyList()
        chunkStart = 0
        retriever?.release()
        retriever = null
        current = -1
    }

    private companion object {
        const val CHUNK_BYTES = 96L * 1024 * 1024
    }
}
