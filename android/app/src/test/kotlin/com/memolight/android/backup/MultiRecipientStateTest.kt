package com.memolight.android.backup

import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingFailure
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class MultiRecipientStateTest {
    @Test
    fun requestIdentityAndDuplicateDisplayIdsSurviveChangesInSelection() {
        val peers = (1..8).map { PairedDevice(it, PairingChannel.LAN, displayId = if (it < 3) "AB12CD" else "DE000$it") }
        val offer = IncomingOffer(1, 2)
        val state = BackupUiState(devices = peers, incoming = offer, connection = ConnectionPhase.READY)
        assertEquals(null, state.viewing(IncomingOffer(1, 2)).viewedOffer)
        assertEquals(offer, state.viewing(offer).viewedOffer)
        assertEquals(8, state.targets.map(state::shortId).distinct().size)
        assertEquals("AB12CD（1）", state.toggleRecipient(2).shortId(peers.first()))
        assertEquals("DE0003", state.shortId(peers[2]))
    }

    @Test
    fun retryOnlyUsesLiveInvitationsAfterTransportFailures() {
        val now = Instant.ofEpochSecond(42)
        for (failure in PairingFailure.entries) {
            assertFalse(failure.canRetryCode(now, now))
            assertEquals(failure in listOf(PairingFailure.NETWORK, PairingFailure.TAILSCALE, PairingFailure.RELAY),
                failure.canRetryCode(now.plusSeconds(1), now))
        }
    }

    private val photos = SelectedPhotos(1) { error("A draft must not read a photo") }

    private fun BackupUiState.matchesSubmission(shown: BackupUiState) =
        accepts(SendRequest(checkNotNull(shown.selection), shown.targets, retry = false))

    @Test
    fun draftAndRecipientChangesCannotRetargetAnExistingResult() {
        val target = PairedDevice(1, PairingChannel.LAN, outgoing = OutgoingPhase.DECLINED, sentPhotos = photos)
        val another = PairedDevice(2, PairingChannel.LAN)
        val shown = BackupUiState(connection = ConnectionPhase.READY, devices = listOf(target, another), selection = photos)
        val draft = shown.copy(selection = SelectedPhotos(1) { error("Only the new draft may read B") })
        assertFalse(draft.matchesSubmission(shown))
        assertEquals(photos, draft.devices.first().sentPhotos)
        assertTrue(draft.canRetry(target.id))
        val withOffer = draft.copy(incoming = IncomingOffer(target.id, 2))
        assertFalse(withOffer.canStart)
        assertFalse(withOffer.matchesSubmission(draft))
        val unchecked = withOffer.copy(devices = listOf(target.copy(selected = false), another))
        assertTrue(unchecked.canStart)
        assertEquals(listOf(another), unchecked.targets)
        assertTrue(unchecked.matchesSubmission(unchecked))
        assertFalse(unchecked.matchesSubmission(draft))
        assertTrue(unchecked.copy(incoming = null).canRetry(target.id))
        val done = target.copy(outgoing = OutgoingPhase.COMPLETED, selected = false)
        assertFalse(draft.copy(devices = listOf(done)).canRetry(done.id))
        assertTrue(draft.copy(devices = listOf(done.copy(selected = true))).canRetry(done.id))
    }

    @Test
    fun changingTheNextDraftWhileOnePeerIsBusyKeepsItsOriginalBatch() {
        val idle = PairedDevice(2, PairingChannel.LAN)
        val original = PairedDevice(1, PairingChannel.LAN, displayId = "AB12CD", sentPhotos = photos)
        val next = SelectedPhotos(2) { error("Do not open a draft while choosing recipients") }
        for (busy in listOf(
            original.copy(outgoing = OutgoingPhase.QUEUED),
            original.copy(outgoing = OutgoingPhase.WAITING),
            original.copy(outgoing = OutgoingPhase.SENDING),
            original.copy(receiving = true),
        )) {
            val single = BackupUiState(connection = ConnectionPhase.READY, devices = listOf(busy), selection = photos)
            assertFalse(single.canChoosePhotos)
            val both = single.copy(devices = listOf(busy, idle))
            assertTrue(both.canChoosePhotos)
            assertTrue(both.canChooseTargets)
            assertFalse(both.canStart)
            assertTrue(both.blockedReason.orEmpty().contains(busy.displayId))
            val other = both.toggleRecipient(busy.id).copy(selection = next)
            assertTrue(other.canStart)
            assertTrue(other.matchesSubmission(other))
            assertFalse(other.matchesSubmission(both))
            assertEquals(listOf(idle), other.targets)
            assertEquals(busy.copy(selected = false), other.devices.first())
            assertFalse(other.canRetry(busy.id))
            assertFalse(other.toggleRecipient(busy.id).canStart)
        }
    }

    @Test
    fun lateItemReceiptDoesNotReplaceInterruptedBatchWithSuccess() {
        val attempt = Any()
        val interrupted = PairedDevice(
            id = 1, channel = PairingChannel.LAN, outgoing = OutgoingPhase.INTERRUPTED,
            connected = false, selected = false, sentPhotos = photos, outgoingAttempt = attempt,
        )
        val allStored = com.memolight.protocol.BatchProgress(1, stored = 1)
        val late = interrupted.reportOutgoingProgress(attempt, allStored)
        assertEquals(allStored, late.outgoingProgress)
        assertEquals(OutgoingPhase.INTERRUPTED, late.outgoing)
        assertTrue(late.needsRetry)
        assertFalse(BackupUiState(devices = listOf(late)).canRetry(late.id))
        val paired = late.copy(connected = true, selected = true, outgoingAttempt = null)
        assertTrue(BackupUiState(devices = listOf(paired)).canRetry(paired.id))
        assertTrue(paired.needsRetry)
        assertEquals(photos, paired.sentPhotos)
    }

    @Test
    fun decisionClockAndPreviousBatchAreIndependent() {
        val offer = IncomingOffer(1, 4, 0)
        assertEquals(90L, offer.remainingSeconds(0))
        assertEquals(1L, offer.remainingSeconds(89_999_999_999))
        assertEquals(0L, offer.remainingSeconds(90_000_000_000))
        val saved = com.memolight.protocol.BatchProgress(3, stored = 3)
        val previous = PairedDevice(1, PairingChannel.LAN, incomingProgress = saved)
        val declined = previous.receiveDecision(1, false)
        assertTrue(declined.incomingRejected)
        assertEquals(saved, declined.incomingProgress)
        val receiving = declined.receiveDecision(2, true)
        assertFalse(receiving.incomingRejected)
        assertEquals(2, receiving.incomingProgress?.total)
    }

    @Test
    fun `only checked connected devices count for submission and the pairing limit`() {
        val connected = List(MAX_PAIRED_DEVICES) { PairedDevice(it + 1, PairingChannel.LAN, selected = false) }
        val offline = PairedDevice(MAX_PAIRED_DEVICES + 1, PairingChannel.LAN, connected = false)
        val full = BackupUiState(connection = ConnectionPhase.READY, devices = connected + offline, selection = photos)
        assertFalse(full.canAddDevice)
        assertFalse(full.canStart)
        val available = full.copy(devices = connected.dropLast(1).map { it.copy(selected = true) } + offline)
        assertTrue(available.canAddDevice)
        assertTrue(available.canStart)
    }

    @Test
    fun `retry targets only its connected idle peer while other transfers or pairing continue`() {
        val failed = PairedDevice(1, PairingChannel.LAN, outgoing = OutgoingPhase.DECLINED, sentPhotos = photos)
        val sending = PairedDevice(2, PairingChannel.LAN, outgoing = OutgoingPhase.SENDING)
        val receiving = PairedDevice(3, PairingChannel.BLUETOOTH, receiving = true)
        val offline = PairedDevice(4, PairingChannel.LAN, connected = false, outgoing = OutgoingPhase.INTERRUPTED)
        val state = BackupUiState(
            connection = ConnectionPhase.CONFIRM,
            devices = listOf(failed, sending, receiving, offline),
            selection = photos,
            incoming = IncomingOffer(5, 1),
        )
        assertTrue(state.canRetry(failed.id))
        assertFalse(state.canRetry(sending.id))
        assertFalse(state.canRetry(receiving.id))
        assertFalse(state.canRetry(offline.id))
        assertFalse(state.copy(incoming = IncomingOffer(failed.id, 1)).canRetry(failed.id))
    }

    @Test
    fun `accepting a confirmation leaves the next peer eligible to request consent`() {
        val receiving = PairedDevice(1, PairingChannel.LAN, receiving = true)
        val other = PairedDevice(2, PairingChannel.LAN)
        val queued = PairedDevice(3, PairingChannel.LAN, outgoing = OutgoingPhase.QUEUED)
        val state = BackupUiState(devices = listOf(receiving, other, queued))
        assertTrue(state.canReviewIncoming(other.id))
        assertFalse(state.canReviewIncoming(receiving.id))
        assertFalse(state.canReviewIncoming(queued.id))
        assertFalse(state.copy(incoming = IncomingOffer(receiving.id, 2)).canReviewIncoming(other.id))
    }
}
