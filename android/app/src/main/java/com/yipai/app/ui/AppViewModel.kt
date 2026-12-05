package com.yipai.app.ui

import android.app.Application
import android.graphics.BitmapFactory
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.yipai.app.Pipeline
import com.yipai.app.PipelineResult
import com.yipai.app.PrompterSettings
import com.yipai.app.SettingsStore
import com.yipai.app.broll.BrollItem
import com.yipai.app.broll.BrollStore
import com.yipai.app.core.BrollMark
import com.yipai.app.core.BrollPlanner
import com.yipai.app.core.EditSettings
import com.yipai.app.llm.LlmConfig
import com.yipai.app.render.CaptionPainter
import com.yipai.app.render.TitleSpec
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

sealed interface Screen {
    data object Record : Screen
    data object Settings : Screen
    data object Prompter : Screen
    data object Broll : Screen
    data class Processing(val stage: String, val progress: Float) : Screen
    data class Done(val result: PipelineResult) : Screen
    data class Failed(val message: String, val input: File) : Screen
}

class AppViewModel(app: Application) : AndroidViewModel(app) {
    private val store = SettingsStore(app)
    private val brollStore = BrollStore(app)

    /** 配图素材（按使用顺序） */
    var brollItems by mutableStateOf(brollStore.loadItems())
        private set
    /** 没按插图按钮时，让 AI 按配图说明自动决定插在哪 */
    var autoBroll by mutableStateOf(brollStore.autoBroll)
        private set
    /** 本次录像里按住插图按钮记下的插图（原视频时间）；重试时继续用 */
    var brollMarks by mutableStateOf(brollStore.loadMarks())
        private set
    /** 正在按住插图按钮：(素材 id, 开始时间) */
    private var openMark: Pair<String, Double>? = null
    var brollImporting by mutableStateOf(false)
        private set

    fun brollFile(item: BrollItem): File = brollStore.file(item)

    private fun setBroll(items: List<BrollItem>) {
        brollItems = items
        brollStore.saveItems(items)
    }

    fun updateAutoBroll(v: Boolean) {
        autoBroll = v
        brollStore.autoBroll = v
    }

    fun updateBrollCaption(id: String, caption: String) =
        setBroll(brollItems.map { if (it.id == id) it.copy(caption = caption) else it })

    fun moveBroll(index: Int, delta: Int) {
        val to = index + delta
        if (index !in brollItems.indices || to !in brollItems.indices) return
        setBroll(brollItems.toMutableList().apply { add(to, removeAt(index)) })
    }

    fun deleteBroll(item: BrollItem) {
        brollStore.delete(item)
        setBroll(brollItems - item)
    }

    fun clearBroll() {
        brollItems.forEach(brollStore::delete)
        setBroll(emptyList())
    }

    fun addBroll(uris: List<Uri>) {
        if (uris.isEmpty()) return
        viewModelScope.launch {
            brollImporting = true
            val added = withContext(Dispatchers.IO) { uris.map { brollStore.import(it) } }
            brollImporting = false
            setBroll(brollItems + added.filterNotNull())
            val failed = added.count { it == null }
            if (failed > 0) message = "有 $failed 个文件导入失败"
        }
    }

    /** 下一个要插的素材（按顺序，每个用一次） */
    val nextBrollIndex: Int get() = brollMarks.size
    val nextBrollItem: BrollItem? get() = brollItems.getOrNull(nextBrollIndex)

    fun recordingStarted() {
        openMark = null
        brollMarks = emptyList()
        brollStore.saveMarks(brollMarks)
    }

    /** 按下插图按钮；[t] 为录像时间（秒） */
    fun brollPressed(t: Double) {
        val item = nextBrollItem ?: return
        if (openMark == null) openMark = item.id to t
    }

    /** 松开插图按钮（或录制结束时还按着） */
    fun brollReleased(t: Double) {
        val (id, start) = openMark ?: return
        openMark = null
        // 太短的按一下也给足 1 秒，免得一闪而过
        brollMarks = brollMarks + BrollMark(id, start, maxOf(t, start + BrollPlanner.MIN_PRESS_SECONDS))
        brollStore.saveMarks(brollMarks)
    }

    fun openBroll() { screen = Screen.Broll }

    var screen by mutableStateOf<Screen>(Screen.Record)
        private set
    var titleText by mutableStateOf(store.title)
        private set
    var subTitleText by mutableStateOf(store.subTitle)
        private set
    var llm by mutableStateOf(store.loadLlm())
        private set
    var prompter by mutableStateOf(store.loadPrompter())
        private set
    var fillLight by mutableStateOf(store.fillLight)
        private set
    var useTitleImage by mutableStateOf(store.useTitleImage)
        private set
    /** 每次换图片 +1，让预览重新加载 */
    var titleImageVersion by mutableIntStateOf(0)
        private set
    var settings by mutableStateOf(store.load())
        private set
    var message by mutableStateOf<String?>(null)

    val titleImageFile: File get() = store.titleImageFile

    fun updateTitle(text: String) {
        titleText = text
        store.title = text
    }

    fun updateSubTitle(text: String) {
        subTitleText = text
        store.subTitle = text
    }

    var fillLightWarm by mutableStateOf(store.fillLightWarm)
        private set

    fun toggleFillLightWarm() {
        fillLightWarm = !fillLightWarm
        store.fillLightWarm = fillLightWarm
    }

    fun cycleFillLight() {
        fillLight = fillLight.next()
        store.fillLight = fillLight
    }

    fun updatePrompter(p: PrompterSettings) {
        prompter = p
        store.savePrompter(p)
    }

    fun updateLlm(c: LlmConfig) {
        llm = c
        store.saveLlm(c)
    }

    /** 发布时复制到剪贴板的全部文字：标题 + 概要 + 关键字（带 # 号） */
    fun publishText(result: PipelineResult): String = buildString {
        val head = (CaptionPainter.titleLines(titleText) + CaptionPainter.titleLines(subTitleText)).joinToString(" ")
        if (head.isNotBlank()) append(head)
        if (result.summary.isNotBlank()) { if (isNotEmpty()) append('\n'); append(result.summary) }
        if (result.keywords.isNotEmpty()) {
            if (isNotEmpty()) append('\n')
            append(result.keywords.joinToString(" ") { "#$it" })
        }
    }

    fun setTitleImage(uri: Uri) {
        viewModelScope.launch {
            val ok = withContext(Dispatchers.IO) {
                runCatching {
                    val tmp = File(titleImageFile.path + ".tmp")
                    getApplication<Application>().contentResolver.openInputStream(uri)!!.use { input ->
                        tmp.outputStream().use { input.copyTo(it) }
                    }
                    val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    BitmapFactory.decodeFile(tmp.path, opts)
                    if (opts.outWidth <= 0) { tmp.delete(); false } else tmp.renameTo(titleImageFile)
                }.getOrDefault(false)
            }
            if (ok) {
                useTitleImage = true
                store.useTitleImage = true
                titleImageVersion++
            } else {
                message = "图片读取失败，请选择 PNG 图片"
            }
        }
    }

    fun clearTitleImage() {
        useTitleImage = false
        store.useTitleImage = false
    }

    fun updateSettings(s: EditSettings) {
        settings = s
        store.save(s)
    }

    fun openSettings() { screen = Screen.Settings }

    fun openPrompter() { screen = Screen.Prompter }

    fun backToRecord() { screen = Screen.Record }

    /** 开始新录制前清理旧的原始录像 */
    fun newRecordingFile(): File {
        val dir = getApplication<Application>().cacheDir
        dir.listFiles { f -> f.name.startsWith("rec_") }?.forEach { it.delete() }
        return File(dir, "rec_${System.currentTimeMillis()}.mp4")
    }

    fun process(input: File) {
        val title = TitleSpec(titleText, subTitleText, if (useTitleImage) titleImageFile.path else null)
        val s = settings
        val llmConfig = llm
        val script = prompter.let { if (it.correctSubtitles) it.script else "" }
        screen = Screen.Processing("准备中", 0f)
        viewModelScope.launch {
            screen = try {
                val broll = Pipeline.BrollInput(brollItems, brollMarks, autoBroll, brollStore::file)
                val result = Pipeline(getApplication()).run(input, title, s, llmConfig, script, broll) { stage, p ->
                    screen = Screen.Processing(stage, p)
                }
                Screen.Done(result)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Screen.Failed(e.message ?: e.toString(), input)
            }
        }
    }
}
