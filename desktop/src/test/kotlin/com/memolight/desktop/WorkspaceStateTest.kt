package com.memolight.desktop

import com.memolight.desktop.storage.DesktopLibrary
import com.memolight.desktop.storage.DesktopSettings
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import java.nio.file.Files
import java.nio.file.Path
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import org.junit.Rule
import org.junit.rules.TemporaryFolder

class WorkspaceStateTest {
    @Test
    fun duplicateIdsKeepTheirOrdinalWhenOneDeviceIsUnchecked() {
        val devices = (1..8).map { DeviceState(it, PairingChannel.LAN, displayId = if (it < 3) "AB12CD" else "DE000$it") }
        val state = WorkspaceState(devices = devices)
        assertEquals(8, state.selected.map(state::shortId).distinct().size)
        assertEquals("设备 AB12CD（1） · 局域网", state.label(1))
        val updated = state.copy(devices = devices.map { it.copy(selected = it.id != 1) })
        assertEquals("AB12CD（2）", updated.shortId(updated.selected.first()))
        assertEquals("DE0003", updated.shortId(devices[2]))
    }

    @Test
    fun channelFieldValidationMatchesTheLocalStore() {
        assertEquals(null, DesktopSettings.tailnetHost("192.168.1.1"))
        assertEquals("computer.ts.net", DesktopSettings.tailnetHost("Computer.ts.net"))
        assertEquals(null, DesktopSettings.relayHost("https://example.org"))
        assertEquals("example.org", DesktopSettings.relayHost("EXAMPLE.ORG."))
        for (invalid in listOf("0", "65536", "655359", "4a3", "+1")) assertEquals(null, DesktopSettings.relayPort(invalid))
        assertEquals(65535, DesktopSettings.relayPort("65535"))
        assertTrue(DesktopSettings.RELAY_KEY.matches("a".repeat(64)))
        assertFalse(DesktopSettings.RELAY_KEY.matches("A".repeat(65)))
    }

    @get:Rule
    val temporary = TemporaryFolder()

    private fun selection(path: Path = Path.of("fixture.jpg")) =
        DesktopSelection(listOf(path), DesktopLibrary(temporary.root.toPath(), temporary.root.toPath().resolve("cache")))

    @Test
    fun addingAndRestoringRespectTheSharedDeviceLimit() {
        val rows = Files.readAllLines(Path.of("../Tests/Fixtures/device-actions.csv"))
        assertTrue(rows.size > 1)
        for (row in rows.drop(1)) {
            val (count, pairing, pending, transferring, allowed) = row.split(',')
            val state = WorkspaceState(
                devices = List(count.toInt()) {
                    DeviceState(it, PairingChannel.LAN, phase = if (it == 0 && transferring.toBoolean())
                        DevicePhase.SENDING else DevicePhase.CONNECTED)
                } + DeviceState(100, PairingChannel.LAN, phase = DevicePhase.DISCONNECTED),
                pairing = if (pairing.toBoolean()) PairingState(PairingPhase.WAITING) else null,
                incoming = if (pending.toBoolean()) Incoming(1, 2) else null,
            )
            assertEquals(allowed.toBooleanStrict(), state.canAdd, row)
            assertEquals(allowed.toBooleanStrict(), state.canReconnect, row)
        }
    }

    @Test
    fun sendingRequiresSelectionAndAnIdleSelectedConnection() {
        val target = DeviceState(1, PairingChannel.LAN)
        val ready = WorkspaceState(devices = listOf(target), selection = selection())
        assertTrue(ready.canSend)
        assertFalse(ready.copy(selection = null).canSend)
        assertFalse(ready.copy(devices = listOf(target.copy(selected = false))).canSend)
        assertFalse(ready.copy(devices = listOf(target.copy(phase = DevicePhase.DISCONNECTED))).canSend)
        assertFalse(ready.copy(devices = listOf(target.copy(phase = DevicePhase.SENDING))).canSend)
    }

    @Test
    fun busyRecipientsMustBeExplicitlyUncheckedBeforeSendingToTheOthers() {
        val idle = DeviceState(1, PairingChannel.LAN)
        val receiving = DeviceState(2, PairingChannel.RELAY, phase = DevicePhase.RECEIVING)
        val workbench = WorkspaceState(devices = listOf(idle, receiving), selection = selection())
        assertFalse(workbench.canSend)
        assertEquals(listOf(receiving), workbench.blocked)
        assertTrue(workbench.canChoose)
        assertTrue(workbench.copy(devices = listOf(idle, receiving.copy(selected = false))).canSend)
        assertTrue(workbench.copy(devices = listOf(idle, receiving.copy(phase = DevicePhase.CONNECTED))).canSend)
        val sending = workbench.copy(devices = listOf(idle.copy(phase = DevicePhase.SENDING), receiving))
        assertFalse(sending.canSend)
        assertFalse(sending.canChoose)
    }

    @Test
    fun editingTargetsAndDraftLeavesAnActiveOrQueuedBatchIntact() {
        val old = selection(Path.of("lake.jpg"))
        val draft = selection(Path.of("coast.jpg"))
        val idle = DeviceState(2, PairingChannel.RELAY)
        for (phase in listOf(DevicePhase.QUEUED, DevicePhase.OFFERING, DevicePhase.SENDING)) {
            val active = DeviceState(1, PairingChannel.LAN, lastSelection = old, phase = phase)
            val waiting = WorkspaceState(devices = listOf(active, idle), selection = draft)
            assertTrue(waiting.canChoose)
            assertFalse(waiting.canSend)
            val ready = waiting.copy(devices = listOf(active.copy(selected = false), idle))
            assertTrue(ready.canSend)
            assertEquals(listOf(idle), ready.selected)
            assertEquals(old, ready.devices.first().lastSelection)
            assertEquals(phase, ready.devices.first().phase)
            assertEquals(draft, ready.selection)
        }
    }

    @Test
    fun aLastPhotoReceiptDoesNotSubstituteForTheFinalConfirmation() {
        val active = DeviceState(1, PairingChannel.LAN, lastSelection = selection(), phase = DevicePhase.SENDING,
            sent = BatchProgress(1, stored = 1), sendAttempt = 4)
        val offline = WorkspaceState(pairing = null, devices = listOf(active)).disconnected(1, timedOut = false)
        val interrupted = offline.devices.single()
        assertEquals(1, offline.pairing?.replacement)
        assertEquals("未收到本批最终确认", interrupted.sendOutcome)
        assertTrue(interrupted.needsRecovery)
        assertFalse(interrupted.repeat)
        val restored = interrupted.copy(phase = DevicePhase.CONNECTED)
        assertFalse(restored.repeat)
        assertTrue(offline.canRetry(restored))
        val success = active.copy(phase = DevicePhase.CONNECTED)
        assertTrue(success.repeat)
        assertFalse(WorkspaceState(devices = listOf(success)).disconnected(1, false).devices.single().needsRecovery)
    }

    @Test
    fun delayedReceiptsAdvanceTheInterruptedAttemptButCannotTouchARetry() {
        val active = DeviceState(1, PairingChannel.LAN, phase = DevicePhase.SENDING,
            sent = BatchProgress(2), lastSelection = selection(), sendAttempt = 3)
        val offline = WorkspaceState(devices = listOf(active)).disconnected(1, false).devices.single()
        val last = BatchProgress(2, skipped = 2)
        val updated = offline.withSendProgress(3, last)
        assertEquals(last, updated.sent)
        assertEquals(DevicePhase.INTERRUPTED, updated.phase)
        assertEquals("未收到本批最终确认", updated.sendOutcome)
        assertEquals(updated, updated.withSendProgress(3, BatchProgress(2, skipped = 1)))
        val next = active.copy(sendAttempt = 4)
        assertEquals(next, next.withSendProgress(3, last))
    }

    @Test
    fun onlyTheDeviceWithAnIncomingRequestLosesItsRetryAction() {
        val first = DeviceState(1, PairingChannel.LAN, lastSelection = selection())
        val second = DeviceState(2, PairingChannel.RELAY, lastSelection = selection())
        val workbench = WorkspaceState(devices = listOf(first, second), selection = selection(), incoming = Incoming(1, 1))
        assertFalse(workbench.canSend)
        assertFalse(workbench.canRetry(first))
        assertTrue(workbench.canRetry(second))
    }

    @Test
    fun retryIsIndependentOfDraftAndCheckboxButSuccessfulRepeatRequiresSelection() {
        val retry = DeviceState(1, PairingChannel.LAN, selected = false, lastSelection = selection(), sent = BatchProgress(1))
        val sending = DeviceState(2, PairingChannel.LAN, phase = DevicePhase.SENDING, lastSelection = selection())
        val receiving = DeviceState(3, PairingChannel.RELAY, phase = DevicePhase.RECEIVING)
        val workbench = WorkspaceState(devices = listOf(retry, sending, receiving))
        assertTrue(workbench.canChoose)
        assertFalse(workbench.canRetry(sending))
        assertTrue(workbench.canRetry(retry))
        val successful = retry.copy(sent = BatchProgress(1, stored = 1))
        assertFalse(workbench.canRetry(successful))
        assertTrue(workbench.canRetry(successful.copy(selected = true)))
    }

    @Test
    fun browserLimitsWarnUsingOriginalMetadataAndStillAllowOtherRecipientsAndDeduplication() {
        val limit = temporary.newFile("limit.png").toPath()
        val extra = temporary.newFile("extra.png").toPath()
        java.io.RandomAccessFile(limit.toFile(), "rw").use { it.setLength(128L * 1024 * 1024) }
        Files.write(extra, byteArrayOf(0))
        val library = DesktopLibrary(temporary.root.toPath(), temporary.root.toPath().resolve("cache"))
        assertFalse(DesktopSelection(listOf(limit, limit), library).mayExceedWebLimit)
        val large = DesktopSelection(listOf(limit, extra), library)
        assertTrue(large.mayExceedWebLimit)
        val files = List(501) { limit.resolveSibling("$it.png") }
        assertFalse(DesktopSelection(files.take(500), library).mayExceedWebLimit)
        assertTrue(DesktopSelection(files, library).mayExceedWebLimit)
        val targets = listOf(DeviceState(1, PairingChannel.LAN, browser = true), DeviceState(2, PairingChannel.LAN))
        assertTrue(WorkspaceState(devices = targets, selection = large).canSend)
    }

    @Test
    fun browserResultsKeepTheOriginalDestinationWhenRepairingOrDisconnecting() {
        val web = DeviceState(1, PairingChannel.LAN, lastSelection = selection(),
            browser = true, sentToBrowser = true, sent = BatchProgress(2, skipped = 2))
        assertEquals("网页已接收", web.sendOutcome)
        assertTrue(web.repeat)
        assertEquals("网页已接收", web.copy(browser = false).sendOutcome)
        assertEquals("2 张均已备份", web.copy(sentToBrowser = false).sendOutcome)
        val partial = web.copy(sent = BatchProgress(2, stored = 1, failed = 1, failures = setOf(PhotoFailure.STORAGE)))
        assertEquals("网页收到 1 张，1 张失败", partial.sendOutcome)
        assertFalse(partial.repeat)
        val interrupted = web.copy(phase = DevicePhase.SENDING, sent = BatchProgress(2, stored = 1))
        val offline = WorkspaceState(devices = listOf(interrupted)).disconnected(1, false)
        val last = offline.devices.single()
        assertEquals("发送中断 · 还有 1 张未确认", last.sendOutcome)
        assertEquals("发送中断 · 批次完成状态未确认", last.withSendProgress(0, BatchProgress(2, stored = 2)).sendOutcome)
        assertFalse(offline.canRetry(last))
        assertTrue(offline.canRetry(last.copy(phase = DevicePhase.CONNECTED)))
    }

    @Test
    fun resultSeparatesFailureIncompleteAndDuplicate() {
        assertEquals("本批照片备份失败 · 0 张成功", BatchProgress(1, failed = 1).outcome)
        assertEquals("部分照片备份失败 · 1 张成功", BatchProgress(2, failed = 1, skipped = 1).outcome)
        assertEquals("备份中断 · 还有 2 张未确认", BatchProgress(5, stored = 1, skipped = 1, failed = 1).outcome)
        assertEquals("2 张均已备份", BatchProgress(2, skipped = 2).outcome)
        assertEquals("备份完成", BatchProgress(2, skipped = 1, stored = 1).outcome)
    }

    @Test
    fun countdownUsesMonotonicDecisionStart() {
        val offer = Incoming(1, 2, start = 0)
        assertEquals(90L, offer.secondsLeft(0L))
        assertEquals(1L, offer.secondsLeft(89_999_999_999L))
        assertEquals(0L, offer.secondsLeft(90_000_000_000L))
        assertEquals(0L, offer.secondsLeft(120_000_000_000L))
    }

    @Test
    fun onlyLocalExpiryOffersRecoveryWithoutLeavingTheCurrentPage() {
        val first = DeviceState(1, PairingChannel.LAN)
        val other = DeviceState(2, PairingChannel.RELAY, phase = DevicePhase.SENDING)
        val waiting = WorkspaceState(page = Page.SETTINGS, pairing = null, devices = listOf(first, other),
            incoming = Incoming(1, 1))
        val expired = waiting.disconnected(1, timedOut = true)
        assertEquals(1, expired.expiredRequest)
        assertEquals(Page.SETTINGS, expired.page)
        assertEquals(null, expired.incoming)
        assertEquals(null, expired.pairing)
        assertEquals(other, expired.devices.last())
        assertEquals(null, waiting.disconnected(1, timedOut = false).expiredRequest)
        val single = waiting.copy(devices = listOf(first)).disconnected(1, timedOut = true)
        assertEquals(1, single.pairing?.replacement)
    }

    @Test
    fun aDeclinedPhotoCannotBeSubstitutedEvenWithSameLengthAndModificationTime() {
        val file = temporary.newFile("original.jpg").toPath()
        Files.write(file, byteArrayOf(1, 2, 3))
        val initial = selection(file)
        val modified = Files.getLastModifiedTime(file)
        Thread.sleep(30)
        Files.write(file, byteArrayOf(3, 2, 1))
        Files.setLastModifiedTime(file, modified)
        assertEquals(PhotoFailure.CHANGED, assertFailsWith<PhotoException> { initial.prepare(0) {} }.failure)
        selection(file).prepare(0) {}.close()
    }

    @Test
    fun changedOriginalIsNeverSubstitutedAfterDeclineOrSuccess() {
        val path = temporary.newFile("original.jpg").toPath()
        Files.write(path, byteArrayOf(1, 2))
        val beforeDecline = selection(path)
        Files.write(path, byteArrayOf(1, 2, 3))
        assertEquals(PhotoFailure.CHANGED, assertFailsWith<PhotoException> { beforeDecline.prepare(0) {} }.failure)
        val afterDecline = selection(path)
        val modified = Files.getLastModifiedTime(path)
        afterDecline.prepare(0) {}.close()
        Files.write(path, byteArrayOf(4, 5, 6))
        Files.setLastModifiedTime(path, modified)
        assertEquals(PhotoFailure.CHANGED, assertFailsWith<PhotoException> { afterDecline.prepare(0) {} }.failure)
        assertEquals(0L, Files.list(temporary.root.toPath().resolve("cache")).use { it.count() })
    }
}
