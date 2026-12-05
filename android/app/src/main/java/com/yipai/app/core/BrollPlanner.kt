package com.yipai.app.core

/** 一次插图：素材 + 原视频时间轴上的起止（秒）。拍摄时按住插图按钮记录，或由 AI 按说明决定 */
data class BrollMark(val itemId: String, val start: Double, val end: Double)

/** 成品时间轴上的一处插图（秒） */
data class InsertSpan(val itemId: String, val start: Double, val end: Double)

/** 配图的时间计算（与 iOS 版 Pipeline 的配图部分一致） */
object BrollPlanner {
    /** AI 插图最短、最长显示多久（秒，原视频时间） */
    const val AI_MIN_SECONDS = 2.0
    const val AI_MAX_SECONDS = 8.0
    /** 按插图按钮太短时补足到 1 秒 */
    const val MIN_PRESS_SECONDS = 1.0
    /** 成品里短于这个的插图丢掉 */
    const val MIN_OUTPUT_SECONDS = 0.3

    /** 大模型返回的 (素材下标, 句子下标)：每个素材、每句话只用一次，先到先得 */
    fun dedupe(picks: List<Pair<Int, Int>>): List<Pair<Int, Int>> {
        val usedItems = HashSet<Int>()
        val usedLines = HashSet<Int>()
        return picks.filter { (c, line) ->
            if (c in usedItems || line in usedLines) false
            else { usedItems += c; usedLines += line; true }
        }
    }

    /** AI 挑的句子 → 插图：从这句第一个字开始，显示整句话（2~8 秒） */
    fun aiMarks(picks: List<Pair<Int, Int>>, itemIds: List<String>, utterances: List<Utterance>): List<BrollMark> =
        dedupe(picks).mapNotNull { (c, line) ->
            val id = itemIds.getOrNull(c) ?: return@mapNotNull null
            val u = utterances.getOrNull(line)?.takeIf { it.tokens.isNotEmpty() } ?: return@mapNotNull null
            val start = u.tokens.first().start
            val end = minOf(maxOf(u.end, start + AI_MIN_SECONDS), start + AI_MAX_SECONDS)
            BrollMark(id, start, end)
        }.sortedBy { it.start }

    /** 原视频时间 → 成品时间；去掉素材已删除的、太短的，重叠时后一个从前一个结束处开始 */
    fun toOutput(marks: List<BrollMark>, plan: EditPlan, exists: (String) -> Boolean): List<InsertSpan> {
        val timeline = Timeline(plan.keep, plan.speed)
        val total = plan.outputDuration
        val out = mutableListOf<InsertSpan>()
        for (m in marks.sortedBy { it.start }) {
            if (!exists(m.itemId)) continue
            val start = maxOf(timeline.map(m.start), out.lastOrNull()?.end ?: 0.0)
            val end = minOf(timeline.map(m.end), total)
            if (end - start < MIN_OUTPUT_SECONDS) continue
            out += InsertSpan(m.itemId, start, end)
        }
        return out
    }
}
