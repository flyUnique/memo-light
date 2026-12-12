package com.memolight.android.ui

import com.memolight.protocol.BatchProgress
import kotlin.test.Test
import kotlin.test.assertEquals

class BatchResultTest {
    @Test
    fun completedAndUnconfirmedPhotosHaveDistinctResults() {
        assertEquals("本批照片备份失败", BatchProgress(1, failed = 1).resultTitle)
        assertEquals("部分照片备份失败", BatchProgress(2, skipped = 1, failed = 1).resultTitle)
        assertEquals("2 张均已备份", BatchProgress(2, skipped = 2).resultTitle)
        assertEquals("备份完成", BatchProgress(2, stored = 1, skipped = 1).resultTitle)
        assertEquals("备份中断 · 还有 1 张未确认", BatchProgress(2, failed = 1).resultTitle)
    }
}
