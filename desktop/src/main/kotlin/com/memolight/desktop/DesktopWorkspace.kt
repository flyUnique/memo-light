package com.memolight.desktop

import com.memolight.protocol.BackupLibrary
import com.memolight.protocol.BackupPhoto
import com.memolight.protocol.BackupSession
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.HostRoute
import com.memolight.protocol.OutgoingTransfer
import com.memolight.protocol.LanConnection
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.NearbyOffer
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.ReceiveDecision
import com.memolight.protocol.SendResult
import com.memolight.protocol.TransferSlots
import com.memolight.desktop.nearby.DesktopNearby
import com.memolight.desktop.nearby.DesktopNfc
import com.memolight.desktop.nearby.NfcResult
import com.memolight.desktop.pairing.DesktopNearbyPairing
import com.memolight.desktop.pairing.DesktopPairing
import com.memolight.desktop.storage.DesktopLibrary
import com.memolight.desktop.storage.DesktopSettings
import com.memolight.desktop.storage.SavedSettings
import java.io.Closeable
import java.io.OutputStream
import java.nio.file.Path
import java.time.Instant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal class DesktopWorkspace(
    private val scope: CoroutineScope,
    directory: Path,
    private val pairingAdapter: DesktopPairing = DesktopPairing(directory),
    private val cache: Path = directory.resolve("cache"),
    private val nearby: DesktopNearby = DesktopNearby(),
) {
    private data class Candidate(val connection: LanConnection, val nearby: DesktopNearbyPairing? = null) : Closeable {
        override fun close() {
            if (nearby != null) nearby.close() else connection.close()
        }
    }

    private class Attempt(var job: Job? = null, var candidate: Candidate? = null)
    private class Peer(
        val id: Int,
        val channel: PairingChannel,
        val candidate: Candidate,
        val session: BackupSession,
        val destination: SessionLibrary,
    ) {
        var sending: OutgoingTransfer? = null
        var receiveLease: Closeable? = null
        fun releaseReceive() {
            receiveLease?.close()
            receiveLease = null
        }
    }
    private class Consent(val incoming: Incoming, val decision: CompletableDeferred<Boolean> = CompletableDeferred())

    private val settingsStore = DesktopSettings(directory)
    private val nfc = DesktopNfc()
    private val snapshotLibrary = DesktopLibrary(directory.resolve("unselected"), cache)
    private val transferSlots = TransferSlots()
    private val peers = mutableMapOf<Int, Peer>()
    private var attempt: Attempt? = null
    private var retryExpiry: Job? = null
    private var nfcJob: Job? = null
    private var consent: Consent? = null
    private var nextId = 1
    private var nextSendAttempt = 1L

    /** A closing session must never follow a later folder selection. */
    private class SessionLibrary : BackupLibrary {
        @Volatile var accepted: DesktopLibrary? = null

        override fun contains(photo: BackupPhoto): Boolean = selectedLibrary().contains(photo)

        override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean =
            selectedLibrary().store(photo, body)

        private fun selectedLibrary(): DesktopLibrary = accepted ?: throw PhotoException(PhotoFailure.STORAGE)
    }

    private val mutable = MutableStateFlow(WorkspaceState(nearbyAvailable = nearby.available))
    val state = mutable.asStateFlow()
    private val catalog = DesktopCatalog(scope, cache, settingsStore, mutable)

    init {
        scope.launch {
            try {
                val saved = withContext(Dispatchers.IO) { settingsStore.load() }
                mutate { it.copy(settings = saved, settingsLoaded = true) }
                catalog.open()
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                mutate { it.copy(notice = "无法读取本机设置。已保存的资料仍保留。") }
            }
            refreshNfcReader()
        }
    }

    private suspend fun refreshNfcReader() {
        val hasReader = withContext(Dispatchers.IO) { nfc.hasReader() }
        mutate { it.copy(nfcAvailable = hasReader) }
    }

    fun navigate(page: Page) {
        if (page != state.value.page) cancelNfc()
        mutate { it.copy(page = page) }
        if (page == Page.LIBRARY) catalog.open()
        if (page == Page.SETTINGS || page == Page.WORKBENCH) scope.launch { refreshNfcReader() }
    }

    fun setChannel(channel: PairingChannel) {
        if (channel == state.value.selectedChannel) return
        if (state.value.pairing?.phase in setOf(PairingPhase.STARTING, PairingPhase.WAITING)) {
            cancelPairing(keepEntry = true)
        }
        mutate { it.copy(selectedChannel = channel) }
    }

    fun beginPairing(replacement: Int? = null) {
        if (attempt != null || !state.value.canReconnect) return
        if (replacement != null && state.value.devices.none { it.id == replacement && !it.connected }) return
        mutate { state -> state.copy(pairing = PairingState(replacement = replacement), notice = null,
            expiredRequest = state.expiredRequest?.takeUnless { it == replacement }) }
    }

    fun startWebTransfer() {
        if (state.value.selectedChannel != PairingChannel.LAN) return
        startAttempt(PairingChannel.LAN, browser = true) { pending ->
            Candidate(pairingAdapter.hostWeb { link, expiry, id ->
                waiting(pending, link, expiry, id, webFingerprint = link.substringAfterLast('.'))
            })
        }
    }

    fun createInvitation(throughNearby: Boolean = false) {
        val current = state.value
        val channel = current.selectedChannel
        val settings = current.settings
        val route = when (channel) {
            PairingChannel.LAN -> HostRoute.Lan()
            PairingChannel.TAILSCALE -> HostRoute.Tailnet(settings.tailnetAddress)
            PairingChannel.RELAY -> HostRoute.Relay(settings.relayHost, settings.relayPort, settings.relayKey)
            PairingChannel.BLUETOOTH -> HostRoute.Bluetooth
        }
        if (channel.requiresSettings(settings) || (channel == PairingChannel.BLUETOOTH && !nearby.available)) return
        startAttempt(channel) { pending ->
            if (channel == PairingChannel.BLUETOOTH || throughNearby) {
                fun publicationEnded(expiry: Instant) {
                    scope.launch {
                        if (attempt !== pending || state.value.pairing?.phase !in
                            setOf(PairingPhase.STARTING, PairingPhase.WAITING)
                        ) return@launch
                        val message = if (Instant.now() >= expiry) "附近配对已过期，请重新开启。"
                        else "附近广播已中断。请确认蓝牙已开启，然后重试。"
                        cancelPairing(message, keepEntry = true)
                    }
                }
                val paired = if (channel == PairingChannel.BLUETOOTH) {
                    pairingAdapter.hostBluetooth({ payload, expiry, bridge ->
                        val id = NearbyOffer.parse(payload).displayId
                        nearby.publishBluetooth(payload, expiry, bridge) { publicationEnded(expiry) }
                            .also { waiting(pending, null, expiry, id) }
                    }, {})
                } else {
                    pairingAdapter.hostNearby({ payload, expiry ->
                        val id = NearbyOffer.parse(payload).displayId
                        nearby.publish(payload, expiry) { publicationEnded(expiry) }
                            .also { waiting(pending, null, expiry, id) }
                    }, {})
                }
                Candidate(paired.connection, paired)
            } else {
                Candidate(pairingAdapter.host(route) { code, expiry, alternate ->
                    val displayId = LanInvitation.parse(code).displayId
                    scope.launch { waiting(pending, code, expiry, displayId, miniProgramCode = alternate) }
                })
            }
        }
    }

    fun editCode(code: String) {
        retryExpiry?.cancel()
        mutate { state -> state.copy(pairing = state.pairing?.copy(input = PairingInput(code), feedback = null)) }
    }

    fun join(code: String) {
        if (attempt != null || state.value.pairing?.phase != PairingPhase.ENTRY) return
        val invitation = try {
            LanInvitation.parseForJoin(code)
        } catch (error: PairingException) {
            editCode("")
            reportPairing(error.failure.message)
            return
        }
        startAttempt(invitation.channel, joining = true, input = code, expiresAt = invitation.expiresAt) {
            Candidate(pairingAdapter.join(code))
        }
    }

    fun findNearby() {
        if (!nearby.available || attempt != null || !state.value.canStartPairing) return
        val entry = state.value.pairing ?: PairingState()
        beginSearch(entry)
    }

    private fun beginSearch(entry: PairingState) {
        cancelNfc()
        retryExpiry?.cancel()
        val pending = Attempt()
        attempt = pending
        mutate { it.copy(page = Page.WORKBENCH, pairing = entry.copy(phase = PairingPhase.DISCOVERING, input = null, offers = emptyList(), feedback = null), notice = null) }
        pending.job = scope.launch {
            try {
                val offers = nearby.discover()
                if (attempt !== pending) return@launch
                mutate { it.copy(pairing = it.pairing?.copy(offers = offers,
                    feedback = if (offers.isEmpty()) "未找到附近设备。请先在另一端开启附近配对。" else null)) }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                if (attempt === pending) reportPairing("无法查找附近设备。请确认本机蓝牙已开启，也可以使用配对码连接。")
            } finally {
                if (attempt === pending) attempt = null
            }
        }
    }

    fun joinNearby(offer: NearbyOffer) {
        if (offer !in state.value.pairing?.offers.orEmpty()) return
        startAttempt(if (offer.psm == 0) PairingChannel.LAN else PairingChannel.BLUETOOTH, joining = true) {
            val paired = if (offer.psm == 0) pairingAdapter.joinNearby(offer)
            else pairingAdapter.joinBluetooth(offer) { nearby.openStream(offer) }
            Candidate(paired.connection, paired)
        }
    }

    private fun startAttempt(
        channel: PairingChannel,
        browser: Boolean = false,
        joining: Boolean = false,
        input: String? = null,
        expiresAt: Instant? = null,
        open: suspend (Attempt) -> Candidate,
    ) {
        val entry = state.value.pairing ?: return
        if (attempt != null || !state.value.canStartPairing) return
        cancelNfc()
        retryExpiry?.cancel()
        val pending = Attempt()
        attempt = pending
        val starting = PairingState(PairingPhase.STARTING, channel, entry.replacement, joining = joining)
        mutate { it.copy(pairing = starting, notice = null) }
        fun fail(message: String, reason: PairingFailure) {
            if (attempt !== pending) return
            cancelPairing(message, keepEntry = true)
            if (input == null || expiresAt == null || expiresAt <= Instant.now() ||
                reason !in setOf(PairingFailure.NETWORK, PairingFailure.TAILSCALE, PairingFailure.RELAY)
            ) return
            val retry = PairingInput(input, retry = true)
            mutate { it.copy(pairing = it.pairing?.copy(input = retry)) }
            retryExpiry = scope.launch {
                delay((expiresAt.toEpochMilli() - System.currentTimeMillis()).coerceIn(0L, 120_000L) + 1)
                if (state.value.pairing?.input === retry) {
                    cancelPairing(PairingFailure.EXPIRED.message, keepEntry = true)
                }
            }
        }
        pending.job = scope.launch {
            try {
                val candidate = open(pending)
                if (attempt !== pending) {
                    closeOffThread(candidate)
                    return@launch
                }
                pending.candidate = candidate
                mutate { it.copy(pairing = starting.copy(phase = PairingPhase.CONFIRMING,
                    webFingerprint = it.pairing?.webFingerprint,
                    verification = candidate.nearby?.verificationCode, displayId = candidate.connection.displayId, feedback = null)) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: PairingException) {
                val message = when {
                    entry.phase == PairingPhase.DISCOVERING && error.failure in setOf(PairingFailure.EXPIRED, PairingFailure.INVALID_CODE) ->
                        "附近邀请已过期，请让对方重新开启附近配对。"
                    browser && error.failure == PairingFailure.EXPIRED -> "网页链接已过期，请重新开启网页传输。"
                    browser && error.failure == PairingFailure.NETWORK ->
                        "网页传输不可用。请连接有局域网 IPv4 地址的 Wi-Fi 或有线网络，并检查防火墙设置。"
                    else -> error.failure.messageFor(channel)
                }
                fail(message, error.failure)
            } catch (_: Exception) {
                fail(PairingFailure.NETWORK.messageFor(channel), PairingFailure.NETWORK)
            }
        }
    }

    private fun waiting(
        pending: Attempt, code: String?, expiry: Instant, id: String,
        webFingerprint: String? = null, miniProgramCode: String? = null,
    ) {
        if (attempt !== pending || state.value.pairing?.phase != PairingPhase.STARTING) return
        mutate { state -> state.copy(pairing = state.pairing?.copy(
            phase = PairingPhase.WAITING, code = code, miniProgramCode = miniProgramCode, expiresAt = expiry, displayId = id, webFingerprint = webFingerprint,
        )) }
    }

    fun confirmPairing() {
        val pending = attempt ?: return
        val candidate = pending.candidate ?: return
        val entry = state.value.pairing ?: return
        if (entry.phase != PairingPhase.CONFIRMING) return
        mutate { it.copy(pairing = entry.copy(phase = PairingPhase.APPROVING)) }
        pending.job = scope.launch {
            try {
                pairingAdapter.approve(candidate.connection)
                if (attempt !== pending) return@launch
                attach(candidate, entry)
                pending.candidate = null
                attempt = null
            } catch (error: CancellationException) {
                throw error
            } catch (error: PairingException) {
                val message = if (entry.webFingerprint != null && error.failure == PairingFailure.NETWORK) {
                    "浏览器连接已断开。请重新开启网页传输。"
                } else error.failure.messageFor(entry.channel)
                if (attempt === pending) cancelPairing(message, keepEntry = true)
            } catch (_: Exception) {
                if (attempt === pending) cancelPairing(PairingFailure.NETWORK.messageFor(entry.channel), keepEntry = true)
            }
        }
    }

    private fun attach(candidate: Candidate, entry: PairingState) {
        val id = entry.replacement ?: nextId++
        val destination = SessionLibrary()
        val session = BackupSession(
            connection = candidate.connection, scope = scope, library = destination,
            onOffer = { count -> askToReceive(id, candidate, count) },
            onReceive = { progress, finished ->
                scope.launch {
                    val peer = peers[id]?.takeIf { it.candidate === candidate } ?: return@launch
                    updateDevice(id) { it.copy(received = progress, receivedFrom = it.label, declined = false,
                        phase = if (finished) DevicePhase.CONNECTED else DevicePhase.RECEIVING) }
                    if (finished) {
                        peer.releaseReceive()
                        catalog.refreshIfChanged()
                    }
                }
            },
            onDisconnected = { scope.launch { if (peers[id]?.candidate === candidate) disconnect(id) } },
            onReviewTimeout = {
                scope.launch { if (peers[id]?.candidate === candidate) disconnect(id, timedOut = true) }
            },
        )
        peers[id] = Peer(id, entry.channel, candidate, session, destination)
        mutate { state ->
            val previous = state.devices.firstOrNull { it.id == id }
            val device = (previous ?: DeviceState(id, entry.channel)).copy(
                channel = entry.channel, displayId = candidate.connection.displayId, browser = entry.webFingerprint != null,
                selected = true, phase = DevicePhase.CONNECTED, declined = false,
            )
            val devices = if (previous == null) state.devices + device else state.devices.map { if (it.id == id) device else it }
            state.copy(pairing = null, devices = devices, notice = null,
                expiredRequest = state.expiredRequest?.takeUnless { it == id })
        }
        session.start()
    }

    fun cancelPairing(message: String? = null, keepEntry: Boolean = false) {
        retryExpiry?.cancel()
        cancelNfc()
        val pending = attempt
        attempt = null
        pending?.job?.cancel()
        pending?.candidate?.let { candidate -> scope.launch { closeOffThread(candidate) } }
        mutate { old ->
            val entry = if (keepEntry || peers.isEmpty()) PairingState(
                replacement = old.pairing?.replacement?.takeIf { keepEntry }, feedback = message,
            ) else null
            old.copy(pairing = entry, notice = if (entry == null) message else null)
        }
    }

    suspend fun setSelection(paths: List<Path>) {
        if (paths.isEmpty() || state.value.preparingSelection) return
        mutate { it.copy(preparingSelection = true, selectionFeedback = null) }
        try {
            val selection = withContext(Dispatchers.IO) { DesktopSelection(paths, snapshotLibrary) }
            mutate { it.copy(selection = selection) }
        } finally {
            mutate { it.copy(preparingSelection = false) }
        }
    }

    fun toggleDevice(id: Int) = updateDevice(id) { if (it.connected) it.copy(selected = !it.selected) else it }

    fun send(displayed: WorkspaceState) {
        submit(SendReview(displayed.selection ?: return, displayed.selected, retry = false))
    }

    fun retry(device: DeviceState) {
        submit(SendReview(device.lastSelection ?: return, listOf(device), retry = true))
    }

    fun cancelReview(review: SendReview) {
        if (state.value.review === review) mutate { it.copy(review = null) }
    }

    fun confirmReview(review: SendReview) {
        if (state.value.review !== review) return
        cancelReview(review)
        submit(review, confirmed = true)
    }

    private fun submit(request: SendReview, confirmed: Boolean = false) {
        val current = state.value
        if (current.review != null) return
        val chosen = request.selection
        val valid = if (request.retry) {
            val target = request.targets.single()
            current.devices.any { it === target } && current.canRetry(target)
        } else {
            val selected = current.selected
            current.canSend && chosen === current.selection && selected.size == request.targets.size &&
                selected.indices.all { selected[it] === request.targets[it] }
        }
        if (!valid) {
            mutate { it.copy(selectionFeedback = "设备或选片已变化，请重新核对后发送。") }
            return
        }
        if (!confirmed && chosen.needsReview) {
            mutate { it.copy(review = request) }
            return
        }
        val ids = request.targets.map(DeviceState::id)
        val targets = ids.map { peers[it] ?: return }
        chosen.markSubmitted()
        val attempt = nextSendAttempt++
        mutate { state -> state.copy(selectionFeedback = null, devices = state.devices.map { device ->
            if (device.id !in ids) device else device.copy(phase = DevicePhase.QUEUED,
                sendAttempt = attempt, sendInterrupted = false, sentToBrowser = device.browser,
                lastSelection = chosen, sent = BatchProgress(chosen.files.size), sentTo = device.label, sendNotice = null)
        }) }
        for (peer in targets) {
            val transfer = OutgoingTransfer()
            peer.sending = transfer
            scope.launch(start = CoroutineStart.UNDISPATCHED) {
                transfer.run(transferSlots, peer.channel) { sendToPeer(peer, attempt, chosen) }
            }
        }
    }

    private suspend fun sendToPeer(peer: Peer, attempt: Long, selection: DesktopSelection) {
        try {
            if (peers[peer.id] !== peer) return
            updateDevice(peer.id) { it.copy(phase = DevicePhase.OFFERING) }
            val result = peer.session.send(selection.files.size, selection::prepare) { progress ->
                scope.launch { updateDevice(peer.id) { it.withSendProgress(attempt, progress) } }
            }
            if (peers[peer.id] !== peer) return
            updateDevice(peer.id) {
                if (it.sendAttempt != attempt) return@updateDevice it
                when (result) {
                    is SendResult.Completed -> it.copy(sent = result.progress, phase = DevicePhase.CONNECTED)
                    SendResult.Declined -> it.copy(sendNotice = "对方已拒绝本批", phase = DevicePhase.CONNECTED)
                    SendResult.Busy -> it.copy(sendNotice = "对方正在处理其他批次", phase = DevicePhase.CONNECTED)
                }
            }
        } catch (error: CancellationException) {
            if (peers[peer.id] === peer) disconnect(peer.id)
            throw error
        } catch (_: Exception) {
            if (peers[peer.id] === peer) disconnect(peer.id)
        }
    }

    private suspend fun askToReceive(id: Int, candidate: Candidate, count: Int): ReceiveDecision {
        val incoming = Incoming(id, count)
        return withContext(Dispatchers.Main) {
            val peer = peers[id]?.takeIf { it.candidate === candidate } ?: return@withContext ReceiveDecision.DECLINE
            if (consent != null || state.value.savingFolder || state.value.devices.any { it.id == id && it.sending }) {
                return@withContext ReceiveDecision.BUSY
            }
            peer.receiveLease = transferSlots.tryReserve(peer.channel) ?: return@withContext ReceiveDecision.BUSY
            val request = Consent(incoming)
            consent = request
            mutate { it.copy(incoming = request.incoming, viewedRequest = null, review = null) }
            var accepted = false
            try {
                accepted = request.decision.await()
                if (accepted) ReceiveDecision.ACCEPT else ReceiveDecision.DECLINE
            } finally {
                if (!accepted) peer.releaseReceive()
                if (consent === request) {
                    consent = null
                    mutate { it.copy(incoming = null, viewedRequest = null) }
                }
            }
        }
    }

    fun viewIncoming(incoming: Incoming) {
        if (consent?.incoming !== incoming || incoming.secondsLeft() == 0L) return
        cancelNfc()
        mutate { it.copy(viewedRequest = incoming, page = Page.WORKBENCH) }
    }

    fun decide(incoming: Incoming, accept: Boolean) {
        if (state.value.viewedRequest !== incoming) return
        val request = consent ?: return
        if (request.incoming !== incoming || incoming.secondsLeft() == 0L) return
        if (!accept) return finishDecision(request, false)
        val library = catalog.active ?: return
        if (state.value.savingFolder || state.value.checkingFolder) return
        mutate { it.copy(checkingFolder = true) }
        scope.launch {
            val valid = withContext(Dispatchers.IO) {
                try {
                    library.validate(requireWritable = true)
                    true
                } catch (_: PhotoException) { false }
            }
            mutate { it.copy(checkingFolder = false) }
            if (consent !== request || library !== catalog.active || incoming.secondsLeft() == 0L) return@launch
            if (valid) {
                peers[incoming.id]?.destination?.accepted = library
                finishDecision(request, true)
            } else catalog.unavailable()
        }
    }

    private fun finishDecision(request: Consent, accept: Boolean) {
        val incoming = request.incoming
        consent = null
        mutate { it.copy(incoming = null, viewedRequest = null) }
        updateDevice(incoming.id) { it.copy(declined = !accept,
            receiveInterrupted = !accept && it.receiveInterrupted,
            phase = if (accept) DevicePhase.RECEIVING else DevicePhase.DECLINED,
            receivedFrom = if (accept) it.label else it.receivedFrom,
            received = if (accept) BatchProgress(incoming.count) else it.received) }
        request.decision.complete(accept)
    }

    fun disconnect(id: Int, timedOut: Boolean = false) {
        val peer = peers.remove(id) ?: return
        peer.sending?.cancel()
        consent?.takeIf { it.incoming.id == id }?.let {
            consent = null
            it.decision.complete(false)
        }
        mutate { it.disconnected(id, timedOut) }
        scope.launch {
            try {
                withContext(NonCancellable + Dispatchers.IO) {
                    try { peer.session.closeAndWait() } finally { runCatching { peer.candidate.close() } }
                }
            } finally {
                peer.releaseReceive()
                catalog.refreshIfChanged()
            }
        }
    }

    fun remove(id: Int) {
        if (id in peers || state.value.pairing?.replacement == id) return
        mutate { state -> state.copy(devices = state.devices.filterNot { it.id == id },
            expiredRequest = state.expiredRequest?.takeUnless { it == id }) }
    }

    fun viewExpiredRequest(id: Int) = mutate {
        if (it.expiredRequest == id) it.copy(page = Page.WORKBENCH, expiredRequest = null) else it
    }

    fun clearRelayFeedback() = mutate { it.copy(relayFeedback = null) }
    fun clearTailnetFeedback() = mutate { it.copy(tailnetFeedback = null) }

    fun saveTailnet(address: String) {
        if (state.value.savingTailnet) return
        mutate { it.copy(savingTailnet = true, tailnetFeedback = null) }
        scope.launch {
            val saved = persisted { settingsStore.saveTailnet(address); settingsStore.load() }
            if (saved != null) mutate { it.copy(settings = it.settings.copy(tailnetAddress = saved.tailnetAddress)) }
            mutate { it.copy(savingTailnet = false, tailnetFeedback = if (saved != null) "已保存 Tailscale" else "无法保存，请检查 Tailscale 地址。") }
        }
    }

    fun saveRelay(host: String, port: String, key: String, onSaved: () -> Unit = {}) {
        if (state.value.savingRelay) return
        mutate { it.copy(savingRelay = true, relayFeedback = null) }
        scope.launch {
            val saved = persisted {
                settingsStore.saveRelay(host, port.toInt(), key)
                settingsStore.load()
            }
            if (saved != null) {
                mutate { it.copy(settings = it.settings.copy(
                    relayHost = saved.relayHost, relayPort = saved.relayPort, relayKey = saved.relayKey,
                )) }
                onSaved()
            }
            mutate { it.copy(savingRelay = false,
                relayFeedback = if (saved != null) "已保存公网中继" else "无法保存，请检查地址、端口和访问密钥。") }
        }
    }

    fun saveFolder(folder: Path) = catalog.select(folder)

    fun refreshLibrary() = catalog.open(force = true)

    fun useNfc(write: Boolean) {
        if (state.value.nfcBusy) return
        mutate { it.copy(nfcBusy = true, nfcWriting = write, nfcFeedback = "请把光影拾记标签靠近 NFC 读卡器。") }
        nfcJob = scope.launch {
            val result = try {
                if (write) nfc.write() else nfc.read()
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                null
            }
            nfcJob = null
            mutate { it.copy(nfcBusy = false, nfcFeedback = result?.message ?: "无法读取 NFC 设备。") }
            if (!write && result == NfcResult.MARKER && nearby.available) findNearby()
        }
    }

    fun cancelNfc() {
        nfcJob?.cancel()
        nfcJob = null
        mutate { it.copy(nfcBusy = false, nfcFeedback = null) }
    }

    suspend fun shutdown() {
        cancelNfc()
        retryExpiry?.cancel()
        val current = attempt
        val active = peers.values.toList()
        attempt = null
        peers.clear()
        current?.job?.cancel()
        consent?.decision?.complete(false)
        catalog.close()
        active.forEach { it.sending?.cancel() }
        withContext(NonCancellable + Dispatchers.IO) {
            runCatching { current?.candidate?.close() }
            active.forEach {
                runCatching { it.session.closeAndWait() }
                runCatching { it.candidate.close() }
                it.releaseReceive()
            }
        }
    }

    private fun reportPairing(message: String) =
        mutate { it.copy(pairing = it.pairing?.copy(feedback = message), notice = if (it.pairing == null) message else null) }

    fun show(message: String?) = mutate { it.copy(notice = message) }

    private suspend fun persisted(action: () -> SavedSettings): SavedSettings? =
        try { withContext(Dispatchers.IO) { action() } }
        catch (error: CancellationException) { throw error }
        catch (_: Exception) { null }

    private suspend fun closeOffThread(resource: Closeable) = withContext(NonCancellable + Dispatchers.IO) {
        runCatching { resource.close() }
        Unit
    }

    private fun mutate(update: (WorkspaceState) -> WorkspaceState) = mutable.update(update)

    private fun updateDevice(id: Int, edit: (DeviceState) -> DeviceState) =
        mutate { state -> state.copy(devices = state.devices.map { if (it.id == id) edit(it) else it }) }
}

internal fun PairingChannel.requiresSettings(saved: SavedSettings): Boolean = when (this) {
    PairingChannel.TAILSCALE -> saved.tailnetAddress.isBlank()
    PairingChannel.RELAY -> saved.relayHost.isBlank() || saved.relayKey.isBlank()
    else -> false
}

private fun PairingFailure.messageFor(channel: PairingChannel): String {
    if (this != PairingFailure.NETWORK) return message
    return when (channel) {
        PairingChannel.LAN -> message
        PairingChannel.TAILSCALE -> PairingFailure.TAILSCALE.message
        PairingChannel.RELAY -> "公网中继连接已中断。请检查网络后重试。"
        PairingChannel.BLUETOOTH -> PairingFailure.BLUETOOTH.message
    }
}

private val PairingFailure.message: String
    get() = when (this) {
        PairingFailure.INVALID_CODE -> "配对码无效，请重新复制完整配对码。"
        PairingFailure.EXPIRED -> "配对码已过期，请重新生成。"
        PairingFailure.CLOCK_MISMATCH -> "无法核实邀请，请将两台设备的时间设为自动，再重新配对。"
        PairingFailure.IDENTITY -> "设备身份校验失败，请在对方设备上重新生成配对码。"
        PairingFailure.VERSION -> "两端应用版本不兼容，请更新后再试。"
        PairingFailure.NETWORK -> "连接失败，请确认两台设备在同一局域网并允许应用通过防火墙。"
        PairingFailure.TAILSCALE -> "无法通过 Tailscale 连接，请检查设备地址和网络访问权限。"
        PairingFailure.RELAY -> "无法连接公网中继，请检查服务地址、证书和访问密钥。"
        PairingFailure.BLUETOOTH -> "无法通过蓝牙连接。请确认蓝牙已开启并让设备靠近，也可以使用配对码连接。"
    }

private val NfcResult.message: String
    get() = when (this) {
        NfcResult.MARKER -> "已识别光影拾记标签。"
        NfcResult.WRITTEN -> "已写入光影拾记标签。"
        NfcResult.EMPTY -> "这是一枚空白标签。"
        NfcResult.OCCUPIED -> "标签已有内容，已保留原内容。"
        NfcResult.READ_ONLY -> "这枚标签不可写。"
        NfcResult.NO_READER -> "未找到可用的 NFC 读卡器。"
        NfcResult.NO_TAG -> "未检测到标签，请将标签靠近读卡器。"
        NfcResult.UNSUPPORTED -> "这枚标签与当前读卡器不兼容。"
    }
