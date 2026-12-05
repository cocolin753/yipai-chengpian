package com.yipai.app.broll

import android.content.Context
import android.graphics.Bitmap
import android.graphics.ImageDecoder
import android.net.Uri
import com.yipai.app.core.BrollMark
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID

/** 一个配图素材（图片或视频），文件在 filesDir/broll 下 */
data class BrollItem(
    val id: String = UUID.randomUUID().toString(),
    /** 文件名（相对 [BrollStore.dir]） */
    val file: String,
    val isVideo: Boolean,
    /** 一句话说明，给 AI 判断该插在哪句话上（例如“工厂外景”） */
    val caption: String = "",
)

/** 配图素材和本次录像的插图记录的本地保存 */
class BrollStore(private val context: Context) {
    private val prefs = context.getSharedPreferences("broll", Context.MODE_PRIVATE)

    val dir: File get() = File(context.filesDir, "broll").apply { mkdirs() }

    fun file(item: BrollItem) = File(dir, item.file)

    var autoBroll: Boolean
        get() = prefs.getBoolean("auto", true)
        set(v) = prefs.edit().putBoolean("auto", v).apply()

    fun loadItems(): List<BrollItem> = runCatching {
        val arr = JSONArray(prefs.getString("items", "[]"))
        List(arr.length()) { i ->
            val o = arr.getJSONObject(i)
            BrollItem(o.getString("id"), o.getString("file"), o.getBoolean("video"), o.optString("caption"))
        }.filter { file(it).exists() }
    }.getOrDefault(emptyList())

    fun saveItems(items: List<BrollItem>) {
        val arr = JSONArray()
        items.forEach {
            arr.put(JSONObject().put("id", it.id).put("file", it.file).put("video", it.isVideo).put("caption", it.caption))
        }
        prefs.edit().putString("items", arr.toString()).apply()
    }

    fun loadMarks(): List<BrollMark> = runCatching {
        val arr = JSONArray(prefs.getString("marks", "[]"))
        List(arr.length()) { i ->
            val o = arr.getJSONObject(i)
            BrollMark(o.getString("id"), o.getDouble("start"), o.getDouble("end"))
        }
    }.getOrDefault(emptyList())

    fun saveMarks(marks: List<BrollMark>) {
        val arr = JSONArray()
        marks.forEach { arr.put(JSONObject().put("id", it.itemId).put("start", it.start).put("end", it.end)) }
        prefs.edit().putString("marks", arr.toString()).apply()
    }

    /** 从相册导入：图片转成摆正的 JPEG（长边不超过 2160），视频原样复制。失败返回 null。阻塞调用。 */
    fun import(uri: Uri): BrollItem? = runCatching {
        val type = context.contentResolver.getType(uri).orEmpty()
        if (type.startsWith("video/")) {
            val name = UUID.randomUUID().toString() + ".mp4"
            context.contentResolver.openInputStream(uri)!!.use { input ->
                File(dir, name).outputStream().use { input.copyTo(it) }
            }
            BrollItem(file = name, isVideo = true)
        } else {
            // ImageDecoder 会按 EXIF 自动摆正
            val bitmap = ImageDecoder.decodeBitmap(ImageDecoder.createSource(context.contentResolver, uri)) { decoder, info, _ ->
                val w = info.size.width
                val h = info.size.height
                val s = minOf(1.0, MAX_SIDE.toDouble() / maxOf(w, h))
                decoder.setTargetSize(maxOf((w * s).toInt(), 1), maxOf((h * s).toInt(), 1))
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
            }
            val name = UUID.randomUUID().toString() + ".jpg"
            File(dir, name).outputStream().use { bitmap.compress(Bitmap.CompressFormat.JPEG, 90, it) }
            bitmap.recycle()
            BrollItem(file = name, isVideo = false)
        }
    }.getOrNull()

    fun delete(item: BrollItem) {
        file(item).delete()
    }

    private companion object {
        const val MAX_SIDE = 2160
    }
}
