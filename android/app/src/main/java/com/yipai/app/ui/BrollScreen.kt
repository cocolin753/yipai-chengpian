package com.yipai.app.ui

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.waitForUpOrCancellation
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.yipai.app.broll.BrollItem
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File

/** 配图页：从相册添加图片/视频，排序、写说明 */
@Composable
fun BrollScreen(vm: AppViewModel) {
    BackHandler(onBack = vm::backToRecord)
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia()) { vm.addBroll(it) }
    Column(Modifier.fillMaxSize().safeDrawingPadding().imePadding().padding(20.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("配图", style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
            TextButton(onClick = vm::clearBroll, enabled = vm.brollItems.isNotEmpty()) { Text("清空") }
            TextButton(onClick = { pick.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)) }) {
                Text("添加")
            }
        }
        Text(
            "拍摄时按住屏幕下方的「插图」大按钮，画面换成配图，松开回到人像；每按一次按顺序用下一个。声音和字幕不受影响。",
            color = Color.Gray, style = MaterialTheme.typography.bodySmall,
        )
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(vertical = 4.dp)) {
            Text("没按插图按钮时，AI 按说明自动配图", modifier = Modifier.weight(1f))
            Switch(vm.autoBroll, vm::updateAutoBroll)
        }
        if (vm.autoBroll && !vm.llm.enabled) {
            Text("AI 自动配图需要先在「设置」里填写大模型密钥", color = Color(0xFFFF9800), style = MaterialTheme.typography.bodySmall)
        }
        if (vm.brollImporting) {
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(vertical = 6.dp)) {
                CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                Spacer(Modifier.width(8.dp))
                Text("正在导入…")
            }
        }
        LazyColumn(Modifier.weight(1f).padding(vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            if (vm.brollItems.isEmpty()) {
                item { Text("还没有配图，点右上角「添加」从相册选择图片或视频", color = Color.Gray) }
            }
            itemsIndexed(vm.brollItems, key = { _, it -> it.id }) { i, item ->
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("${i + 1}", color = Color.Gray, modifier = Modifier.width(22.dp))
                    BrollThumb(vm.brollFile(item), item.isVideo, 56.dp)
                    Spacer(Modifier.width(8.dp))
                    OutlinedTextField(
                        item.caption, { vm.updateBrollCaption(item.id, it) },
                        placeholder = { Text("说明（给 AI 看，如：工厂外景）", fontSize = 13.sp) },
                        maxLines = 3,
                        modifier = Modifier.weight(1f),
                    )
                    Column {
                        TextButton(onClick = { vm.moveBroll(i, -1) }, enabled = i > 0) { Text("上移") }
                        TextButton(onClick = { vm.deleteBroll(item) }) { Text("删除", color = Color(0xFFE8453C)) }
                    }
                }
            }
        }
        Button(onClick = vm::backToRecord, modifier = Modifier.fillMaxWidth()) { Text("完成") }
    }
}

/** 素材缩略图（图片缩小解码，视频取第一帧） */
@Composable
fun BrollThumb(file: File, isVideo: Boolean, size: Dp) {
    val bitmap by produceState<Bitmap?>(null, file) {
        value = withContext(Dispatchers.IO) { runCatching { loadThumb(file, isVideo, 240) }.getOrNull() }
    }
    Box(Modifier.size(size).clip(RoundedCornerShape(6.dp)).background(Color(0x33FFFFFF))) {
        bitmap?.let {
            Image(it.asImageBitmap(), contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
        }
        if (isVideo) {
            Text(
                "视频", color = Color.White, fontSize = 10.sp,
                modifier = Modifier.align(Alignment.BottomEnd).background(Color(0x99000000)).padding(horizontal = 3.dp),
            )
        }
    }
}

private fun loadThumb(file: File, isVideo: Boolean, px: Int): Bitmap? {
    if (isVideo) {
        val r = MediaMetadataRetriever()
        return try {
            r.setDataSource(file.path)
            r.getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, px, px)
        } finally {
            r.release()
        }
    }
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(file.path, bounds)
    var sample = 1
    while (minOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= px) sample *= 2
    return BitmapFactory.decodeFile(file.path, BitmapFactory.Options().apply { inSampleSize = sample })
}

/**
 * 拍摄时的插图大按钮：放在录制按钮旁边（录制时那几个按钮本来就不能点），不挡提词器和字幕。
 * 按住开始插图，松开结束。
 */
@Composable
fun BrollButton(
    next: BrollItem?,
    nextFile: File?,
    index: Int,
    total: Int,
    onPress: () -> Unit,
    onRelease: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var pressed by remember { mutableStateOf(false) }
    val haptic = LocalHapticFeedback.current
    val enabled = next != null
    val press by rememberUpdatedState(onPress)
    val release by rememberUpdatedState(onRelease)
    Row(
        modifier
            .heightIn(min = 72.dp)
            .clip(RoundedCornerShape(14.dp))
            .background(if (!enabled) Color(0x66888888) else if (pressed) Color(0xFFFF9800) else Color(0xDD2F6FE0))
            .pointerInput(enabled) {
                if (!enabled) return@pointerInput
                awaitEachGesture {
                    awaitFirstDown()
                    pressed = true
                    haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                    press()
                    waitForUpOrCancellation()
                    pressed = false
                    release()
                }
            }
            .padding(horizontal = 12.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (next != null && nextFile != null) {
            BrollThumb(nextFile, next.isVideo, 52.dp)
            Spacer(Modifier.width(10.dp))
        }
        Column {
            Text(
                if (!enabled) "配图已用完" else if (pressed) "插图中…松开结束" else "按住 插图",
                color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold,
            )
            Text(
                if (next == null) "共 $total 个" else "第 ${index + 1}/$total 个" + if (next.caption.isBlank()) "" else "：${next.caption}",
                color = Color.White.copy(alpha = 0.85f), fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
        }
    }
}
