package com.yipai.app.ui

import android.annotation.SuppressLint
import android.graphics.BitmapFactory
import android.os.SystemClock
import android.widget.Toast
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.Preview
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.lifecycle.awaitInstance
import androidx.camera.video.FallbackStrategy
import androidx.camera.video.FileOutputOptions
import androidx.camera.video.Quality
import androidx.camera.video.QualitySelector
import androidx.camera.video.Recorder
import androidx.camera.video.Recording
import androidx.camera.video.VideoCapture
import androidx.camera.video.VideoRecordEvent
import androidx.camera.view.PreviewView
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.yipai.app.FillLight
import com.yipai.app.render.CaptionPainter

private const val MAX_DURATION_MS = 20 * 60 * 1000L

@SuppressLint("MissingPermission") // 进入本页面前已申请相机和录音权限
@Composable
fun RecordScreen(vm: AppViewModel) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    var useFront by remember { mutableStateOf(false) }
    var recording by remember { mutableStateOf<Recording?>(null) }
    var elapsedMs by remember { mutableLongStateOf(0L) }
    // 录像开始的时刻（elapsedRealtime），用来把按插图按钮的时刻换算成录像时间
    var recordStartMs by remember { mutableLongStateOf(0L) }
    fun recordingTime(): Double =
        if (recordStartMs > 0) (SystemClock.elapsedRealtime() - recordStartMs) / 1000.0 else elapsedMs / 1000.0
    var camera by remember { mutableStateOf<Camera?>(null) }
    val lux by rememberAmbientLux()
    val isDark = !lux.isNaN() && lux < DARK_LUX
    // 自动模式只在按下录制时判断一次，录制中不开关，免得成片忽明忽暗
    var autoLightForTake by remember { mutableStateOf(false) }

    val previewView = remember {
        PreviewView(context).apply { scaleType = PreviewView.ScaleType.FIT_CENTER }
    }
    val recorder = remember {
        Recorder.Builder()
            .setQualitySelector(
                QualitySelector.from(Quality.FHD, FallbackStrategy.lowerQualityOrHigherThan(Quality.HD)),
            )
            .build()
    }
    val videoCapture = remember { VideoCapture.withOutput(recorder) }

    LaunchedEffect(useFront) {
        val provider = ProcessCameraProvider.awaitInstance(context)
        val preview = Preview.Builder().build().also { it.setSurfaceProvider(previewView.surfaceProvider) }
        val selector = if (useFront) CameraSelector.DEFAULT_FRONT_CAMERA else CameraSelector.DEFAULT_BACK_CAMERA
        provider.unbindAll()
        camera = provider.bindToLifecycle(lifecycleOwner, selector, preview, videoCapture)
    }
    DisposableEffect(Unit) {
        onDispose { recording?.stop() }
    }

    val pickImage = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri ->
        if (uri != null) vm.setTitleImage(uri)
    }

    fun startRecording() {
        autoLightForTake = isDark
        val file = vm.newRecordingFile()
        elapsedMs = 0
        recordStartMs = 0
        vm.recordingStarted()
        recording = recorder
            .prepareRecording(context, FileOutputOptions.Builder(file).setDurationLimitMillis(MAX_DURATION_MS).build())
            .withAudioEnabled()
            .start(ContextCompat.getMainExecutor(context)) { event ->
                when (event) {
                    is VideoRecordEvent.Start -> recordStartMs = SystemClock.elapsedRealtime()
                    is VideoRecordEvent.Status -> elapsedMs = event.recordingStats.recordedDurationNanos / 1_000_000
                    is VideoRecordEvent.Finalize -> {
                        // 录制结束时还按着插图按钮：插到结尾
                        vm.brollReleased(elapsedMs / 1000.0)
                        recordStartMs = 0
                        recording = null
                        val ok = !event.hasError() || event.error == VideoRecordEvent.Finalize.ERROR_DURATION_LIMIT_REACHED
                        when {
                            !ok -> Toast.makeText(context, "录制失败（${event.error}）", Toast.LENGTH_LONG).show()
                            elapsedMs < 1500 -> Toast.makeText(context, "录制太短", Toast.LENGTH_SHORT).show()
                            else -> vm.process(file)
                        }
                    }
                }
            }
    }

    val isRecording = recording != null
    val lightActive = when (vm.fillLight) {
        FillLight.ON -> true
        FillLight.OFF -> false
        FillLight.AUTO -> isRecording && autoLightForTake
    }
    val screenLight = lightActive && useFront
    val lightColor = fillLightColor(vm.fillLightWarm)
    LaunchedEffect(camera, lightActive, useFront, vm.fillLight) {
        camera?.let { applyFillLight(it, torch = lightActive && !useFront, lowLightBoost = vm.fillLight != FillLight.OFF) }
    }
    MaxScreenBrightness(screenLight)

    Box(Modifier.fillMaxSize().background(if (screenLight) lightColor else Color.Black)) {
        // 9:16 取景框，与成品画面一致；标题位置也按成品比例摆放
        BoxWithConstraints(
            Modifier
                .align(Alignment.TopCenter)
                .statusBarsPadding()
                .fillMaxWidth()
                .aspectRatio(9f / 16f),
        ) {
            AndroidView({ previewView }, Modifier.fillMaxSize())
            if (screenLight) ScreenFillLightRing(lightColor)
            if (!isRecording) {
                Column(
                    Modifier.align(Alignment.BottomCenter).padding(bottom = 12.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (vm.fillLight == FillLight.AUTO && isDark) HintChip("环境偏暗，录制时自动补光")
                    // 前置屏幕补光的光色，点一下切换
                    if (useFront && vm.fillLight != FillLight.OFF) {
                        HintChip("屏幕补光：${if (vm.fillLightWarm) "暖光" else "白光"}（点击切换）", Modifier.clickable(onClick = vm::toggleFillLightWarm))
                    }
                }
            }
            val prompter = vm.prompter
            val showPrompter = isRecording && prompter.show && prompter.script.isNotBlank()
            if (showPrompter) {
                // 提词器放在画面上部，靠近镜头，眼神不容易偏；只显示在屏幕上，不录进视频
                PrompterOverlay(
                    prompter,
                    onSpeedChange = { vm.updatePrompter(vm.prompter.copy(speed = it)) },
                    modifier = Modifier
                        .align(Alignment.TopCenter)
                        .padding(horizontal = if (screenLight) FillLightRingWidth + 4.dp else 10.dp)
                        .padding(top = 44.dp)
                        .fillMaxWidth()
                        .fillMaxHeight(0.42f),
                )
            } else {
                TitlePreview(
                    vm = vm,
                    modifier = Modifier
                        .align(Alignment.TopCenter)
                        .offset(y = maxHeight * CaptionPainter.TITLE_TOP)
                        .widthIn(max = maxWidth * 0.9f),
                    imageMaxHeight = maxHeight * 0.2f,
                )
            }
            if (isRecording) {
                Text(
                    formatTime(elapsedMs),
                    color = Color.White,
                    fontSize = 16.sp,
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(12.dp)
                        .background(Color(0xCCE8453C), RoundedCornerShape(6.dp))
                        .padding(horizontal = 8.dp, vertical = 2.dp),
                )
            }
        }

        Column(
            Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth()
                .background(Color(0x99000000))
                .navigationBarsPadding()
                .padding(horizontal = 16.dp, vertical = 12.dp),
        ) {
            if (!isRecording) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    if (vm.useTitleImage) {
                        Text("标题：PNG 图片", color = Color.White, modifier = Modifier.weight(1f))
                        TextButton(onClick = { pickImage.launch("image/png") }) { Text("换图") }
                        TextButton(onClick = vm::clearTitleImage) { Text("改用文字") }
                    } else {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            OutlinedTextField(
                                value = vm.titleText,
                                onValueChange = vm::updateTitle,
                                placeholder = { Text("主标题（大字黄色，回车换行）") },
                                maxLines = 3,
                                modifier = Modifier.fillMaxWidth(),
                            )
                            OutlinedTextField(
                                value = vm.subTitleText,
                                onValueChange = vm::updateSubTitle,
                                placeholder = { Text("副标题（白字，可不填，回车换行）") },
                                maxLines = 3,
                                modifier = Modifier.fillMaxWidth(),
                            )
                        }
                        TextButton(onClick = { pickImage.launch("image/png") }) { Text("用图片") }
                    }
                }
                Row(
                    Modifier.fillMaxWidth().clickable(onClick = vm::openBroll).padding(vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Text(
                        if (vm.brollItems.isEmpty()) "配图：未添加（拍摄时可按顺序插入图片/视频）"
                        else "配图：${vm.brollItems.size} 个，拍摄时按住「插图」插入",
                        color = Color.White, fontSize = 13.sp, modifier = Modifier.weight(1f),
                    )
                    Text("管理 ›", color = Color.Gray, fontSize = 13.sp)
                }
                Spacer(Modifier.height(4.dp))
            }
            if (isRecording && vm.brollItems.isNotEmpty()) {
                // 录制中：录制按钮 + 插图大按钮（占掉录制时不能用的那几个按钮的位置，操作区不变高，不挡提词器和字幕）
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    RecordButton(true) { recording?.stop() }
                    Spacer(Modifier.width(14.dp))
                    val next = vm.nextBrollItem
                    BrollButton(
                        next = next,
                        nextFile = next?.let(vm::brollFile),
                        index = vm.nextBrollIndex,
                        total = vm.brollItems.size,
                        onPress = { vm.brollPressed(recordingTime()) },
                        onRelease = { vm.brollReleased(recordingTime()) },
                        modifier = Modifier.weight(1f),
                    )
                }
            } else Row(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceEvenly,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                TextButton(onClick = vm::openSettings, enabled = !isRecording) { Text("设置") }
                TextButton(onClick = vm::openPrompter, enabled = !isRecording) {
                    Text(if (vm.prompter.script.isBlank()) "提词" else "提词 ✓")
                }
                RecordButton(isRecording) {
                    if (isRecording) recording?.stop() else startRecording()
                }
                TextButton(onClick = { useFront = !useFront }, enabled = !isRecording) { Text("翻转") }
                TextButton(onClick = vm::cycleFillLight, enabled = !isRecording) { Text("补光${vm.fillLight.label}") }
            }
        }
    }
}

@Composable
private fun TitlePreview(vm: AppViewModel, modifier: Modifier, imageMaxHeight: Dp) {
    if (vm.useTitleImage) {
        val bitmap = remember(vm.titleImageVersion) {
            BitmapFactory.decodeFile(vm.titleImageFile.path)?.asImageBitmap()
        }
        if (bitmap != null) {
            Image(bitmap, contentDescription = "标题图片", contentScale = ContentScale.Fit, modifier = modifier.heightIn(max = imageMaxHeight))
        }
    } else if (vm.titleText.isNotBlank() || vm.subTitleText.isNotBlank()) {
        val main = CaptionPainter.titleLines(vm.titleText)
        val sub = CaptionPainter.titleLines(vm.subTitleText)
        // 字号：一个汉字约等于一个字号宽，按 9:16 取景框约 300dp 宽估算，与成品的“放得下就最大”一致；
        // 多行时按最长的一行算，同一标题各行字号相同
        val mainSize = minOf(44f, 310f / maxOf(main.maxOfOrNull { it.length } ?: 1, 1))
        val subSize = minOf(mainSize * 0.62f, 310f / maxOf(sub.maxOfOrNull { it.length } ?: 1, 1))
        val gradient = Brush.verticalGradient(listOf(Color(0xFFFFF46E), Color(0xFFFFCD14), Color(0xFFFF9600)))
        Column(modifier, horizontalAlignment = Alignment.CenterHorizontally) {
            main.forEach { OutlinedTitleText(it, mainSize.sp, gradient) }
            sub.forEach { OutlinedTitleText(it, subSize.sp, SolidColor(Color.White)) }
        }
    }
}

/** 黑色粗描边 + 填充（渐变或纯色），与成品里的标题样式一致 */
@Composable
private fun OutlinedTitleText(text: String, size: TextUnit, fill: Brush) {
    val strokePx = with(LocalDensity.current) { size.toPx() * 0.26f }
    val base = TextStyle(fontSize = size, fontWeight = FontWeight.Black, fontStyle = FontStyle.Italic)
    Box {
        Text(
            text, maxLines = 1, softWrap = false,
            style = base.copy(color = Color.Black, drawStyle = Stroke(width = strokePx, join = StrokeJoin.Round)),
        )
        Text(text, maxLines = 1, softWrap = false, style = base.copy(brush = fill))
    }
}

@Composable
private fun HintChip(text: String, modifier: Modifier = Modifier) {
    Text(
        text,
        color = Color.White,
        fontSize = 13.sp,
        modifier = modifier
            .background(Color(0x99000000), RoundedCornerShape(6.dp))
            .padding(horizontal = 8.dp, vertical = 2.dp),
    )
}

@Composable
private fun RecordButton(isRecording: Boolean, onClick: () -> Unit) {
    Box(
        Modifier
            .size(72.dp)
            .border(4.dp, Color.White, CircleShape)
            .clip(CircleShape)
            .clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Box(
            Modifier
                .size(if (isRecording) 28.dp else 56.dp)
                .background(Color(0xFFE8453C), if (isRecording) RoundedCornerShape(6.dp) else CircleShape),
        )
    }
}

private fun formatTime(ms: Long): String {
    val s = ms / 1000
    return "%02d:%02d / %02d:00".format(s / 60, s % 60, MAX_DURATION_MS / 60_000)
}
