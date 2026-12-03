package com.memolight.android.ui

import androidx.compose.ui.unit.dp
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class WorkspaceLayoutTest {
    @Test
    fun `navigation moves to the side when the window reaches 600 dp`() {
        assertFalse(usesSideNavigation(599.dp))
        assertTrue(usesSideNavigation(600.dp))
    }
}
