package com.yipai.app.core

import org.junit.Assert.assertEquals
import org.junit.Test

class BrollPlannerTest {
    private fun plan(keep: List<TimeRange>, speed: Double = 1.0) = EditPlan(keep, speed, emptyList(), 0, 0)

    private fun utt(start: Double, end: Double, text: String) = Utterance(
        start, end, text.mapIndexed { i, c -> Token(c.toString(), start + i * 0.25, start + (i + 1) * 0.25, "") },
    )

    @Test fun dedupeKeepsFirstUseOfItemAndLine() {
        assertEquals(listOf(0 to 3, 1 to 5), BrollPlanner.dedupe(listOf(0 to 3, 0 to 4, 2 to 3, 1 to 5)))
    }

    @Test fun mapsThroughCutsAndSpeed() {
        // 保留 0~10 和 20~30，2 倍速：原 22~24 秒 → 成品 (10+2)/2=6 ~ (10+4)/2=7
        val spans = BrollPlanner.toOutput(
            listOf(BrollMark("a", 22.0, 24.0)), plan(listOf(TimeRange(0.0, 10.0), TimeRange(20.0, 30.0)), 2.0),
        ) { true }
        assertEquals(listOf(InsertSpan("a", 6.0, 7.0)), spans)
    }

    @Test fun overlapStartsAfterPreviousAndDropsMissingOrTiny() {
        val p = plan(listOf(TimeRange(0.0, 30.0)))
        val spans = BrollPlanner.toOutput(
            listOf(
                BrollMark("a", 2.0, 6.0),
                BrollMark("b", 5.0, 9.0),
                BrollMark("gone", 12.0, 14.0),
                BrollMark("c", 9.0, 9.1),
            ),
            p,
        ) { it != "gone" }
        assertEquals(listOf(InsertSpan("a", 2.0, 6.0), InsertSpan("b", 6.0, 9.0)), spans)
    }

    @Test fun clampsToOutputEnd() {
        val spans = BrollPlanner.toOutput(listOf(BrollMark("a", 8.0, 15.0)), plan(listOf(TimeRange(0.0, 10.0)))) { true }
        assertEquals(listOf(InsertSpan("a", 8.0, 10.0)), spans)
    }

    @Test fun aiMarksCoverWholeSentenceWithinLimits() {
        val us = listOf(utt(0.0, 1.0, "开头"), utt(3.0, 3.5, "短"), utt(10.0, 25.0, "很长的一句话"))
        val marks = BrollPlanner.aiMarks(listOf(1 to 2, 0 to 1, 2 to 9), listOf("x", "y", "z"), us)
        assertEquals(listOf(BrollMark("x", 3.0, 5.0), BrollMark("y", 10.0, 18.0)), marks)
    }
}
