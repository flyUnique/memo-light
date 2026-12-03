package com.memolight.desktop

import com.memolight.protocol.BackupLibrary
import com.memolight.protocol.BackupPhoto
import com.memolight.protocol.BackupSession
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.HostRoute
import com.memolight.protocol.LanConnection
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.NearbyOffer
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.PreparedPhoto
import com.memolight.protocol.ReceiveDecision
import com.memolight.protocol.SendResult
import com.memolight.protocol.SharedPhotoSnapshots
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
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.withContext

internal class DesktopWorkspace(
    private val scope: CoroutineScope,
    directory: Path,
    private val pairingAdapter: DesktopPairing = DesktopPairing(directory),
    private val cache: Path = directory.resolve("cache"),
) {
    private data class Candidate(val connection: LanConnection, val nearby: DesktopNearbyPairing? = null) : Closeable {
        override fun close() {
            if (nearby != null) nearby.close() else connection.close()
        }
    }

    private class Attempt(var job: Job? = null, var candidate: Candidate? = null)
    private class Peer(val id: Int, val channel: PairingChannel, val candidate: Candidate, val session: BackupSession) {
        var sending: Job? = null
        var receiveLease: Closeable? = null
        fun releaseReceive() {
            receiveLease?.close()
            receiveLease = null
        }
    }
    private class Consent(val incoming: Incoming, val decision: CompletableDeferred<Boolean> = CompletableDeferred())

    private val settingsStore = DesktopSettings(directory)
    private val nearby = DesktopNearby()
    private val nfc = DesktopNfc()
    private val snapshotLibrary = DesktopLibrary(directory.resolve("unselected"), cache)
    private val transferSlots = TransferSlots()
    private val peers = mutableMapOf<Int, Peer>()
    private var attempt: Attempt? = null
    private var consent: Consent? = null
    private var selection: List<Path> = emptyList()
    private var nextId = 1
    private var libraryRefresh: Job? = null
    private var loadedLibrary: DesktopLibrary? = null
    @Volatile private var activeLibrary: DesktopLibrary? = null
    private val writableLibrary = object : BackupLibrary {
        override fun contains(photo: BackupPhoto): Boolean = selectedLibrary().contains(photo)

        override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean =
            selectedLibrary().store(photo, body)

        private fun selectedLibrary(): DesktopLibrary = activeLibrary ?: throw PhotoException(PhotoFailure.STORAGE)
    }

    private val mutable = MutableStateFlow(WorkspaceState(nearbyAvailable = nearby.available))
    val state = mutable.asStateFlow()

    init {
        scope.launch {
            try {
                val saved = withContext(Dispatchers.IO) { settingsStore.load() }
                useSettings(saved)
                mutate { it.copy(settingsLoaded = true) }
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
        mutate { it.copy(page = page) }
        if (page == Page.LIBRARY && loadedLibrary !== activeLibrary) refreshLibrary()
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
        if (attempt != null || peers.size >= MAX_DEVICES) return
        mutate { it.copy(pairing = PairingState(replacement = replacement), notice = null) }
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
                Candidate(pairingAdapter.host(route) { code, expiry ->
                    scope.launch { waiting(pending, code, expiry) }
                })
            }
        }
    }

    fun join(code: String) {
        val invitation = try {
            LanInvitation.parse(code)
        } catch (error: PairingException) {
            reportPairing(error.failure.message)
            return
        }
        startAttempt(invitation.channel) { Candidate(pairingAdapter.join(code)) }
    }

    fun findNearby() {
        if (!nearby.available || attempt != null || peers.size >= MAX_DEVICES) return
        val entry = state.value.pairing ?: PairingState()
        beginSearch(entry)
    }

    private fun beginSearch(entry: PairingState) {
        val pending = Attempt()
        attempt = pending
        mutate { it.copy(page = Page.WORKBENCH, pairing = entry.copy(phase = PairingPhase.DISCOVERING, offers = emptyList(), feedback = null), notice = null) }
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
        startAttempt(if (offer.psm == 0) PairingChannel.LAN else PairingChannel.BLUETOOTH) {
            val paired = if (offer.psm == 0) pairingAdapter.joinNearby(offer)
            else pairingAdapter.joinBluetooth(offer) { nearby.openStream(offer) }
            Candidate(paired.connection, paired)
        }
    }

    private fun startAttempt(channel: PairingChannel, open: suspend (Attempt) -> Candidate) {
        val entry = state.value.pairing ?: return
        if (attempt != null || peers.size >= MAX_DEVICES) return
        val pending = Attempt()
        attempt = pending
        mutate { it.copy(pairing = entry.copy(phase = PairingPhase.STARTING, channel = channel, offers = emptyList(), feedback = null), notice = null) }
        pending.job = scope.launch {
            try {
                val candidate = open(pending)
                if (attempt !== pending) {
                    closeOffThread(candidate)
                    return@launch
                }
                pending.candidate = candidate
                mutate { it.copy(pairing = entry.copy(phase = PairingPhase.CONFIRMING, channel = channel,
                    verification = candidate.nearby?.verificationCode, feedback = null)) }
            } catch (error: CancellationException) {
                throw error
            } catch (error: PairingException) {
                if (attempt === pending) cancelPairing(error.failure.message, keepEntry = true)
            } catch (_: Exception) {
                if (attempt === pending) cancelPairing("无法建立连接。请检查所选渠道后重试。", keepEntry = true)
            }
        }
    }

    private fun waiting(pending: Attempt, code: String?, expiry: java.time.Instant, id: String? = null) {
        if (attempt !== pending || state.value.pairing?.phase != PairingPhase.STARTING) return
        mutate { state -> state.copy(pairing = state.pairing?.copy(
            phase = PairingPhase.WAITING, code = code, expiresAt = expiry, nearbyId = id,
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
                if (attempt === pending) cancelPairing(error.failure.message, keepEntry = true)
            } catch (_: Exception) {
                if (attempt === pending) cancelPairing("配对已中断。请重新配对。", keepEntry = true)
            }
        }
    }

    private fun attach(candidate: Candidate, entry: PairingState) {
        val id = entry.replacement ?: nextId++
        val session = BackupSession(
            connection = candidate.connection, scope = scope, library = writableLibrary,
            onOffer = { count -> askToReceive(id, candidate, count) },
            onReceive = { progress, finished ->
                scope.launch {
                    val peer = peers[id]?.takeIf { it.candidate === candidate } ?: return@launch
                    updateDevice(id) { it.copy(receiving = !finished, received = progress,
                        status = if (finished) "接收完成" else "正在接收照片") }
                    if (finished) {
                        peer.releaseReceive()
                        loadedLibrary = null
                        if (state.value.page == Page.LIBRARY) refreshLibrary()
                    }
                }
            },
            onDisconnected = { scope.launch { if (peers[id]?.candidate === candidate) disconnect(id) } },
        )
        peers[id] = Peer(id, entry.channel, candidate, session)
        mutate { state ->
            val previous = state.devices.firstOrNull { it.id == id }
            val device = DeviceState(id, entry.channel, sent = previous?.sent, received = previous?.received,
                canRetry = previous?.canRetry == true)
            val devices = if (previous == null) state.devices + device else state.devices.map { if (it.id == id) device else it }
            state.copy(pairing = null, devices = devices, notice = null)
        }
        session.start()
    }

    fun cancelPairing(message: String? = null, keepEntry: Boolean = false) {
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

    fun setSelection(paths: List<Path>) {
        if (paths.isEmpty() || !state.value.canChoose) return
        selection = paths.distinct()
        mutate { it.copy(selectedCount = selection.size, devices = it.devices.map { device -> device.copy(sent = null, canRetry = false) }) }
    }

    fun toggleDevice(id: Int) = updateDevice(id) { if (it.connected) it.copy(selected = !it.selected) else it }

    fun send() {
        val current = state.value
        if (current.canSend) sendTo(current.sendTargets)
    }

    fun retry(id: Int) {
        val current = state.value
        if (current.devices.any { it.id == id && current.canRetry(it) }) sendTo(listOf(id))
    }

    private fun sendTo(ids: List<Int>) {
        val chosen = selection
        val targets = ids.mapNotNull(peers::get)
        if (chosen.isEmpty() || targets.isEmpty()) return
        targets.forEach { peer -> updateDevice(peer.id) {
            it.copy(sending = true, status = "等待发送", canRetry = false, sent = BatchProgress(chosen.size))
        } }
        scope.launch {
            val batchContext = coroutineContext
            val prepare = { index: Int, check: () -> Unit -> snapshotLibrary.prepare(chosen[index], check) }
            val snapshots = if (targets.size > 1) SharedPhotoSnapshots(chosen.size, targets.size) {
                prepare(it, batchContext::ensureActive)
            } else null
            try {
                supervisorScope {
                    for (peer in targets) {
                        val reader = snapshots?.reader()
                        peer.sending = launch(start = CoroutineStart.UNDISPATCHED) {
                            try {
                                sendToPeer(peer, chosen.size, reader?.let { it::acquire } ?: prepare)
                            } finally {
                                if (reader != null) closeOffThread(reader)
                            }
                        }
                    }
                }
            } finally {
                if (snapshots != null) closeOffThread(snapshots)
            }
        }
    }

    private suspend fun sendToPeer(peer: Peer, count: Int, prepare: (Int, () -> Unit) -> PreparedPhoto) {
        val lease = transferSlots.reserve(peer.channel)
        try {
            if (peers[peer.id] !== peer) return
            updateDevice(peer.id) { it.copy(status = "等待接收端确认") }
            val result = peer.session.send(count, prepare) { progress ->
                scope.launch {
                    if (peers[peer.id] === peer) updateDevice(peer.id) {
                        if (it.sending) it.copy(sent = progress, status = "正在发送照片") else it
                    }
                }
            }
            if (peers[peer.id] !== peer) return
            updateDevice(peer.id) {
                when (result) {
                    is SendResult.Completed -> it.copy(sending = false, sent = result.progress,
                        status = if (result.progress.failed > 0) "部分照片未备份" else "发送完成",
                        canRetry = result.progress.failed > 0)
                    SendResult.Declined -> it.copy(sending = false, status = "对方拒绝接收", canRetry = true)
                    SendResult.Busy -> it.copy(sending = false, status = "对方正在处理其他批次", canRetry = true)
                }
            }
        } catch (error: CancellationException) {
            if (peers[peer.id] === peer) disconnect(peer.id)
            throw error
        } catch (_: Exception) {
            if (peers[peer.id] === peer) disconnect(peer.id)
        } finally {
            lease.close()
        }
    }

    private suspend fun askToReceive(id: Int, candidate: Candidate, count: Int): ReceiveDecision =
        withContext(Dispatchers.Main) {
            val peer = peers[id]?.takeIf { it.candidate === candidate } ?: return@withContext ReceiveDecision.DECLINE
            if (consent != null || state.value.savingFolder) return@withContext ReceiveDecision.BUSY
            peer.receiveLease = transferSlots.tryReserve(peer.channel) ?: return@withContext ReceiveDecision.BUSY
            val request = Consent(Incoming(id, count))
            consent = request
            mutate { it.copy(incoming = request.incoming) }
            var accepted = false
            try {
                accepted = request.decision.await()
                if (accepted) ReceiveDecision.ACCEPT else ReceiveDecision.DECLINE
            } finally {
                if (!accepted) peer.releaseReceive()
                if (consent === request) {
                    consent = null
                    mutate { it.copy(incoming = null) }
                }
            }
        }

    fun decide(accept: Boolean) {
        val request = consent ?: return
        if (accept && (activeLibrary == null || state.value.savingFolder)) return
        val incoming = request.incoming
        consent = null
        mutate { it.copy(incoming = null) }
        updateDevice(incoming.id) { it.copy(receiving = accept, status = if (accept) "正在接收照片" else "已拒绝本批",
            received = if (accept) BatchProgress(incoming.count) else it.received) }
        request.decision.complete(accept)
    }

    fun disconnect(id: Int) {
        val peer = peers.remove(id) ?: return
        peer.sending?.cancel()
        if (consent?.incoming?.id == id) decide(false)
        updateDevice(id) { it.copy(connected = false, sending = false, receiving = false, selected = false,
            status = if (it.sending || it.receiving) "传输已中断" else "连接已断开", canRetry = it.sending || it.canRetry,
            sent = it.sent?.copy(stage = null, bytes = 0, byteCount = 0),
            received = it.received?.copy(stage = null, bytes = 0, byteCount = 0)) }
        if (peers.isEmpty() && state.value.pairing == null) mutate { it.copy(pairing = PairingState()) }
        scope.launch {
            try {
                withContext(NonCancellable + Dispatchers.IO) {
                    try { peer.session.closeAndWait() } finally { runCatching { peer.candidate.close() } }
                }
            } finally {
                peer.releaseReceive()
                loadedLibrary = null
                if (state.value.page == Page.LIBRARY) refreshLibrary()
            }
        }
    }

    fun remove(id: Int) {
        if (id in peers || state.value.pairing?.replacement == id) return
        mutate { state -> state.copy(devices = state.devices.filterNot { it.id == id }) }
    }

    fun saveTailnet(address: String) {
        if (state.value.savingTailnet) return
        mutate { it.copy(savingTailnet = true, tailnetFeedback = null) }
        scope.launch {
            val saved = persisted { settingsStore.saveTailnet(address); settingsStore.load() }
            if (saved != null) mutate { it.copy(settings = it.settings.copy(tailnetAddress = saved.tailnetAddress)) }
            mutate { it.copy(savingTailnet = false, tailnetFeedback = if (saved != null) "已保存 Tailscale" else "无法保存，请检查 Tailscale 地址。") }
        }
    }

    fun saveRelay(host: String, port: String, key: String) {
        if (state.value.savingRelay) return
        mutate { it.copy(savingRelay = true, relayFeedback = null) }
        scope.launch {
            val saved = persisted {
                settingsStore.saveRelay(host, port.toInt(), key)
                settingsStore.load()
            }
            if (saved != null) mutate { it.copy(settings = it.settings.copy(
                relayHost = saved.relayHost, relayPort = saved.relayPort, relayKey = saved.relayKey,
            )) }
            mutate { it.copy(savingRelay = false,
                relayFeedback = if (saved != null) "已保存公网中继" else "无法保存，请检查地址、端口和访问密钥。") }
        }
    }

    fun saveFolder(folder: Path) {
        if (state.value.savingFolder || state.value.devices.any { it.receiving }) return
        mutate { it.copy(savingFolder = true, folderFeedback = null) }
        scope.launch {
            val saved = persisted {
                val root = folder.resolve("Memolight")
                java.nio.file.Files.createDirectories(root)
                check(java.nio.file.Files.isWritable(root))
                DesktopLibrary(root, cache).validate()
                settingsStore.saveFolder(root)
                settingsStore.load()
            }
            if (saved != null) useSettings(state.value.settings.copy(folder = saved.folder))
            val feedback = if (saved != null) "已保存接收位置" else "无法使用这个文件夹，请选择可写的位置。"
            mutate { it.copy(savingFolder = false, folderFeedback = feedback) }
            if (saved != null && state.value.page == Page.LIBRARY) refreshLibrary()
        }
    }

    fun refreshLibrary() {
        libraryRefresh?.cancel()
        val library = activeLibrary
        if (library == null) {
            mutate { it.copy(photos = emptyList(), libraryLoading = false, libraryFeedback = null) }
            return
        }
        mutate { it.copy(libraryLoading = true, libraryFeedback = null) }
        libraryRefresh = scope.launch {
            try {
                val photos = withContext(Dispatchers.IO) { library.list() }
                if (library === activeLibrary) {
                    loadedLibrary = library
                    mutate { it.copy(photos = photos, libraryLoading = false) }
                }
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                if (library === activeLibrary) mutate { it.copy(libraryLoading = false, libraryFeedback = "无法读取备份库。") }
            }
        }
    }

    fun useNfc(write: Boolean) {
        if (state.value.nfcBusy) return
        mutate { it.copy(nfcBusy = true, notice = "请把光影拾记标签靠近 NFC 读卡器。") }
        scope.launch {
            try {
                val result = if (write) nfc.write() else nfc.read()
                show(result.message)
                if (!write && result == NfcResult.MARKER && nearby.available) findNearby()
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                show("无法读取 NFC 设备。")
            } finally {
                mutate { it.copy(nfcBusy = false) }
            }
        }
    }

    suspend fun shutdown() {
        val current = attempt
        val active = peers.values.toList()
        attempt = null
        peers.clear()
        current?.job?.cancel()
        consent?.decision?.complete(false)
        libraryRefresh?.cancel()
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

    private fun useSettings(saved: SavedSettings) {
        if (saved.folder != state.value.settings.folder) {
            activeLibrary = saved.folder?.let { DesktopLibrary(it, cache) }
            loadedLibrary = null
            libraryRefresh?.cancel()
            mutate { it.copy(photos = emptyList(), libraryLoading = false, libraryFeedback = null) }
        }
        mutate { it.copy(settings = saved) }
    }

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

    companion object {
        private const val MAX_DEVICES = 8
    }
}

internal fun PairingChannel.requiresSettings(saved: SavedSettings): Boolean = when (this) {
    PairingChannel.TAILSCALE -> saved.tailnetAddress.isBlank()
    PairingChannel.RELAY -> saved.relayHost.isBlank() || saved.relayKey.isBlank()
    else -> false
}

private val PairingFailure.message: String
    get() = when (this) {
        PairingFailure.INVALID_CODE -> "配对码无效，请重新复制完整配对码。"
        PairingFailure.EXPIRED -> "配对码已过期，请重新生成。"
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
