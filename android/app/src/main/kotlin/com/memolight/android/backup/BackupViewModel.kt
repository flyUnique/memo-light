package com.memolight.android.backup

import android.app.Application
import android.net.Uri
import android.os.Build
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.memolight.android.pairing.AndroidInvitationHost
import com.memolight.android.pairing.BluetoothDiscovery
import com.memolight.android.pairing.DeviceDiscovery
import com.memolight.android.pairing.HostRequest
import com.memolight.android.pairing.LocalHotspot
import com.memolight.android.pairing.NearbyDevice
import com.memolight.android.pairing.PairingHostSettings
import com.memolight.android.pairing.PairingHostSettingsStore
import com.memolight.android.pairing.PublishedInvitation
import com.memolight.android.pairing.RelaySettingsDraft
import com.memolight.android.pairing.TailnetSettingsDraft
import com.memolight.protocol.OutgoingTransfer
import com.memolight.protocol.TransferSlots
import com.memolight.protocol.BATCH_REVIEW_TIMEOUT_MS
import com.memolight.protocol.BackupSession
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.HostedPairing
import com.memolight.protocol.LanConnection
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import com.memolight.protocol.ReceiveDecision
import com.memolight.protocol.SendResult
import java.io.Closeable
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.ProviderException
import java.time.Instant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

internal const val MAX_PAIRED_DEVICES = 8

internal enum class ConnectionPhase { DISCONNECTED, DISCOVERING, STARTING_INVITATION, WAITING_FOR_DEVICE, CONNECTING, CONFIRM, APPROVING, READY }

internal enum class OutgoingPhase {
    QUEUED, WAITING, SENDING, COMPLETED, DECLINED, BUSY, INTERRUPTED;

    val running: Boolean get() = this == QUEUED || this == WAITING || this == SENDING
}

internal data class PairedDevice(
    val id: Int,
    val channel: PairingChannel,
    val connected: Boolean = true,
    val selected: Boolean = true,
    val outgoing: OutgoingPhase? = null,
    val outgoingProgress: BatchProgress? = null,
    val incomingProgress: BatchProgress? = null,
    val receiving: Boolean = false,
    val incomingInterrupted: Boolean = false,
    val incomingRejected: Boolean = false,
    val reviewExpired: Boolean = false,
    val displayId: String = id.toString(),
    val sentPhotos: SelectedPhotos? = null,
    val outgoingAttempt: Any? = null,
) {
    val needsRetry: Boolean get() = when (outgoing) {
        OutgoingPhase.DECLINED, OutgoingPhase.BUSY, OutgoingPhase.INTERRUPTED -> true
        OutgoingPhase.COMPLETED -> (outgoingProgress?.failed ?: 0) > 0
        else -> false
    }

    fun receiveDecision(count: Int, accepted: Boolean) = copy(
        receiving = accepted,
        incomingProgress = if (accepted) BatchProgress(count) else incomingProgress,
        incomingInterrupted = !accepted && incomingInterrupted,
        incomingRejected = !accepted,
    )

    fun reportOutgoingProgress(attempt: Any, progress: BatchProgress): PairedDevice {
        if (outgoingAttempt !== attempt) return this
        if (connected && (outgoing == OutgoingPhase.WAITING || outgoing == OutgoingPhase.SENDING)) {
            return copy(outgoing = OutgoingPhase.SENDING, outgoingProgress = progress)
        }
        if (!connected && outgoing == OutgoingPhase.INTERRUPTED && progress.stage == null &&
            progress.completed >= (outgoingProgress?.completed ?: 0)
        ) {
            return copy(outgoingProgress = progress)
        }
        return this
    }
}

internal class SendRequest(val selection: SelectedPhotos, val targets: List<PairedDevice>, val retry: Boolean)

internal class IncomingOffer(val peerId: Int, val count: Int, val startedNanos: Long = System.nanoTime()) {
    fun remainingSeconds(now: Long = System.nanoTime()): Long =
        ((BATCH_REVIEW_TIMEOUT_MS - (now - startedNanos) / 1_000_000L).coerceAtLeast(0L) + 999L) / 1_000L
}

internal class LibraryFeedback(val photo: LibraryPhoto, val message: String, val failed: Boolean = false)

internal data class BackupUiState(
    val connection: ConnectionPhase = ConnectionPhase.DISCONNECTED,
    val channel: PairingChannel? = null,
    val devices: List<PairedDevice> = emptyList(),
    val replacingDevice: Int? = null,
    val nearbyDevices: List<NearbyDevice> = emptyList(),
    val invitation: PublishedInvitation? = null,
    val searchingNearby: Boolean = false,
    val verificationCode: String? = null,
    val pendingDisplayId: String? = null,
    val selection: SelectedPhotos? = null,
    val selectionNotice: String? = null,
    val review: SendRequest? = null,
    val incoming: IncomingOffer? = null,
    val viewedOffer: IncomingOffer? = null,
    val expiredReviewId: Int? = null,
    val revealDeviceId: Int? = null,
    val photos: List<LibraryPhoto> = emptyList(),
    val loadingLibrary: Boolean = true,
    val libraryLoadFailed: Boolean = false,
    val message: String? = null,
    val libraryUnreadable: Int = 0,
    val libraryFeedback: LibraryFeedback? = null,
) {
    val canChooseTargets: Boolean get() = connection == ConnectionPhase.READY
    val canChoosePhotos: Boolean get() = canChooseTargets && devices.any(::isIdle)
    val receiving: Boolean get() = devices.any { it.receiving }
    val connectedCount: Int get() = devices.count { it.connected }
    val canAddDevice: Boolean
        get() = incoming == null && connectedCount < MAX_PAIRED_DEVICES &&
            (connection == ConnectionPhase.READY ||
                (connection == ConnectionPhase.DISCONNECTED && connectedCount == 0 && replacingDevice == null))
    val targets: List<PairedDevice> get() = devices.filter { it.connected && it.selected }
    val restoring: PairedDevice? get() = devices.find { it.id == replacingDevice }
    fun shortId(device: PairedDevice): String =
        if (devices.any { it.id != device.id && it.displayId == device.displayId }) "${device.displayId}（${device.id}）"
        else device.displayId

    fun viewing(offer: IncomingOffer): BackupUiState =
        if (incoming === offer && offer.remainingSeconds() > 0) copy(viewedOffer = offer) else this

    val sender: PairedDevice? get() = devices.find { it.id == incoming?.peerId }
    val expiredSender: PairedDevice? get() = devices.find { it.id == expiredReviewId && it.reviewExpired }
    val blockedReason: String? get() {
        if (!canChooseTargets) return "请先完成或取消本次配对。"
        val selected = targets
        if (selected.isEmpty()) return "请勾选要接收照片的设备。"
        val busy = selected.filterNot { isIdle(it) }
        if (busy.isEmpty()) return null
        return "设备 ${busy.joinToString("、", transform = ::shortId)} 正在处理另一批照片。请等设备空闲，或取消勾选后发送给其他设备。"
    }
    val canStart: Boolean get() = selection != null && blockedReason == null

    fun toggleRecipient(id: Int): BackupUiState = if (!canChooseTargets) this else copy(
        selectionNotice = null,
        devices = devices.map { if (it.id == id && it.connected) it.copy(selected = !it.selected) else it },
    )

    fun canRetry(id: Int): Boolean = devices.any {
        it.id == id && isIdle(it) && it.sentPhotos != null &&
            (it.needsRetry || (it.selected && it.outgoing == OutgoingPhase.COMPLETED))
    }

    fun accepts(request: SendRequest): Boolean {
        if (!request.retry) return canStart && selection === request.selection &&
            targets.map { it.id to it.displayId } == request.targets.map { it.id to it.displayId }
        val shown = request.targets.single()
        val retained = devices.find { it.id == shown.id } ?: return false
        return canRetry(shown.id) && retained.displayId == shown.displayId &&
            retained.sentPhotos === request.selection && retained.outgoingAttempt === shown.outgoingAttempt
    }

    fun canReviewIncoming(id: Int): Boolean = incoming == null && devices.any { it.id == id && isIdle(it) }

    private fun isIdle(device: PairedDevice): Boolean =
        device.connected && !device.receiving && device.outgoing?.running != true && incoming?.peerId != device.id

    val withdrawInvitationOnBackground: Boolean
        get() = when (connection) {
            ConnectionPhase.STARTING_INVITATION -> true
            ConnectionPhase.WAITING_FOR_DEVICE -> channel != PairingChannel.TAILSCALE && channel != PairingChannel.RELAY
            else -> false
        }
}

internal class BackupViewModel(private val application: Application) : AndroidViewModel(application) {
    private val discovery = DeviceDiscovery(application)
    private val hostSettingsStore = PairingHostSettingsStore(application)
    private val mutableHostSettings = MutableStateFlow<PairingHostSettings?>(null)
    val hostSettings = mutableHostSettings.asStateFlow()
    private val bluetooth = BluetoothDiscovery(application)
    private val hotspot = LocalHotspot(application)
    val hotspotState = hotspot.state
    private val files = PhotoFiles(application.filesDir.resolve("Memolight"), application.cacheDir)
    private val mutableState = MutableStateFlow(BackupUiState())
    val state = mutableState.asStateFlow()
    // Pairing drafts stay in memory across Activity recreation.
    var manualPairingCode by mutableStateOf("")
        private set
    var canRetryConnection by mutableStateOf(false)
        private set
    private var retryExpiry: Job? = null
    var tailnetDraft by mutableStateOf(TailnetSettingsDraft())
        private set
    var relayDraft by mutableStateOf(RelaySettingsDraft())
        private set
    var pendingHostPermission: HostRequest? = null
    private var pendingExport: LibraryPhoto? = null
    private class Peer(
        val id: Int,
        val channel: PairingChannel,
        val connection: LanConnection,
        val session: BackupSession,
        val bluetoothHost: AndroidInvitationHost?,
    ) {
        var incomingSlot: Closeable? = null
        val sender = PhotoSender()

        suspend fun close() = coroutineScope {
            launch { sender.closeRead() }
            session.closeAndWait()
            bluetoothHost?.close()
        }

        fun releaseIncoming() {
            incomingSlot?.close()
            incomingSlot = null
        }
    }

    private class Consent(val offer: IncomingOffer, val decision: CompletableDeferred<Boolean> = CompletableDeferred())

    private val peers = mutableMapOf<Int, Peer>()
    private var nextDeviceId = 1
    private val transferSlots = TransferSlots()
    private var connection: LanConnection? = null
    private var active: Job? = null
    private var hosting: AndroidInvitationHost? = null
    private var consent: Consent? = null
    private val library = LibraryObserver(files.libraryChanges) { force ->
        withContext(Dispatchers.IO) { files.list(force, currentCoroutineContext()::ensureActive) }
    }

    init {
        viewModelScope.launch(Dispatchers.IO) { files.reclaimIdleStaging() }
        viewModelScope.launch {
            val saved = withContext(Dispatchers.IO) { hostSettingsStore.load() }
            tailnetDraft = TailnetSettingsDraft(saved.tailnetAddress)
            relayDraft = RelaySettingsDraft(saved.relayHost, saved.relayPort.toString())
            mutableHostSettings.value = saved
        }
    }

    fun editPairingCode(code: String) {
        retryExpiry?.cancel()
        retryExpiry = null
        canRetryConnection = false
        manualPairingCode = code
    }

    fun clearPairingDrafts() {
        editPairingCode("")
        pendingHostPermission = null
    }

    fun clearPairingMessage() = mutableState.update { it.copy(message = null) }

    fun editTailnet(address: String) {
        if (!tailnetDraft.saving && address.length <= 64) tailnetDraft = TailnetSettingsDraft(address)
    }

    fun editRelay(host: String = relayDraft.host, port: String = relayDraft.port, key: String = relayDraft.accessKey) {
        if (!relayDraft.saving && host.length <= 253 && port.length <= 10 && key.length <= 256) {
            relayDraft = RelaySettingsDraft(host, port, key)
        }
    }

    fun discardTailnet() = editTailnet(hostSettings.value?.tailnetAddress.orEmpty())

    fun discardRelay() {
        val saved = hostSettings.value ?: return
        editRelay(saved.relayHost, saved.relayPort.toString(), "")
    }

    fun saveTailnet() {
        val draft = tailnetDraft
        if (draft.saving) return
        val address = draft.address.trim()
        if (!draft.valid) {
            tailnetDraft = draft.copy(message = "请输入本机的 Tailscale IPv4 或 IPv6 地址。")
            return
        }
        tailnetDraft = draft.copy(saving = true, message = null)
        viewModelScope.launch {
            tailnetDraft = if (persistSettings { hostSettingsStore.saveTailnet(address) }) {
                mutableHostSettings.update { it?.copy(tailnetAddress = address) }
                TailnetSettingsDraft(address, message = "已保存 Tailscale 设置。")
            } else draft.copy(message = "无法保存 Tailscale 设置，请重试。")
        }
    }

    fun saveRelay() {
        val draft = relayDraft
        val saved = hostSettings.value ?: return
        if (draft.saving) return
        val port = draft.portNumber
        val host = draft.normalizedHost ?: run {
            relayDraft = draft.copy(message = "请输入有效的中继服务器地址。")
            return
        }
        if (port == null) {
            relayDraft = draft.copy(message = "请输入 1 到 65535 之间的 TLS 端口。")
            return
        }
        if (draft.accessKey.isEmpty() && draft.hasSavedKey(saved)) {
            relayDraft = RelaySettingsDraft(saved.relayHost, saved.relayPort.toString(), message = "已保存公网中继设置。")
            return
        }
        if (!draft.keyValid) {
            relayDraft = draft.copy(message = "请输入此中继服务器的 64 位十六进制访问密钥。")
            return
        }
        relayDraft = draft.copy(saving = true, message = null)
        viewModelScope.launch {
            relayDraft = if (persistSettings { hostSettingsStore.saveRelay(host, port, draft.accessKey) }) {
                mutableHostSettings.update { it?.copy(relayHost = host, relayPort = port, relayKeySaved = true) }
                RelaySettingsDraft(host, port.toString(), message = "已保存公网中继设置。")
            } else draft.copy(message = "无法保存公网中继设置，请重试。")
        }
    }

    private suspend fun persistSettings(save: () -> Unit): Boolean = withContext(Dispatchers.IO) {
        try {
            save()
            true
        } catch (_: IOException) {
            false
        } catch (_: GeneralSecurityException) {
            false
        } catch (_: ProviderException) {
            false
        } catch (_: SecurityException) {
            false
        }
    }

    fun addDevice(replacing: Int? = null) {
        if (!state.value.canAddDevice) return
        if (replacing != null && state.value.devices.none { it.id == replacing && !it.connected }) return
        mutableState.update { it.copy(connection = ConnectionPhase.DISCONNECTED, replacingDevice = replacing, message = null) }
    }

    fun publishInvitation(request: HostRequest) {
        if (state.value.connection != ConnectionPhase.DISCONNECTED) return
        clearPairingDrafts()
        val invitation = AndroidInvitationHost(application, hostSettingsStore, request, ::hostBluetoothInterrupted)
        hosting = invitation
        mutableState.update {
            it.copy(connection = ConnectionPhase.STARTING_INVITATION, channel = request.channel, message = null)
        }
        active = viewModelScope.launch {
            var accepted: HostedPairing? = null
            try {
                val published = withContext(Dispatchers.IO) { invitation.start(viewModelScope) }
                ensureActive()
                mutableState.update { it.copy(connection = ConnectionPhase.WAITING_FOR_DEVICE, invitation = published) }
                withContext(Dispatchers.IO) { accepted = invitation.accept() }
                val pairing = checkNotNull(accepted)
                if (hosting !== invitation) return@launch
                connection = pairing.connection
                mutableState.update {
                    it.copy(connection = ConnectionPhase.CONFIRM, invitation = null,
                        pendingDisplayId = pairing.connection.displayId, verificationCode = pairing.verificationCode)
                }
            } catch (error: PairingException) {
                if (hosting === invitation) cancelPairing(invitationFailure(request.channel, error.failure))
            } catch (_: IOException) {
                if (hosting === invitation) cancelPairing(invitationFailure(request.channel))
            } catch (_: GeneralSecurityException) {
                if (hosting === invitation) cancelPairing("无法使用本机保存的设备身份或凭证。请检查设置后重试配对。")
            } catch (_: ProviderException) {
                if (hosting === invitation) cancelPairing("无法使用本机安全存储，请重试配对。")
            } catch (_: SecurityException) {
                if (hosting === invitation) cancelPairing(invitationFailure(request.channel))
            } finally {
                if (accepted == null || accepted?.connection !== connection) withContext(NonCancellable + Dispatchers.IO) {
                    accepted?.connection?.close()
                    invitation.close()
                }
            }
        }
    }

    private fun hostBluetoothInterrupted(invitation: AndroidInvitationHost) {
        viewModelScope.launch {
            if (hosting === invitation && pendingInvitation) cancelPairing("附近配对已停止。请检查蓝牙，再重新创建邀请。")
        }
    }

    private val pendingInvitation: Boolean
        get() = when (state.value.connection) {
            ConnectionPhase.STARTING_INVITATION, ConnectionPhase.WAITING_FOR_DEVICE -> true
            else -> false
        }

    fun stopHosting() {
        if (state.value.withdrawInvitationOnBackground) cancelPairing()
    }

    fun hostingPermissionDenied() = show("请允许使用附近设备，或通过局域网生成配对码。")

    private fun invitationFailure(channel: PairingChannel, reason: PairingFailure? = null): String = when {
        reason == PairingFailure.EXPIRED -> "这次邀请已失效，请重新创建配对邀请。"
        reason == PairingFailure.BLUETOOTH -> "无法开启附近配对。请打开蓝牙并检查权限，或通过局域网生成配对码。"
        else -> when (channel) {
            PairingChannel.LAN -> "无法发布局域网邀请，请检查本地网络后重试。"
            PairingChannel.TAILSCALE -> "无法监听此 Tailscale 地址。请确认 Tailscale 已连接并核对本机地址。"
            PairingChannel.RELAY -> "无法创建公网中继邀请，请检查中继地址、端口和访问密钥。"
            PairingChannel.BLUETOOTH -> "无法开启蓝牙配对，请打开蓝牙并检查附近设备权限。"
        }
    }

    fun startHotspot() {
        if (connection == null && hosting == null) hotspot.start()
    }

    fun stopHotspot() = hotspot.stop()

    fun findNearbyDevices() {
        val current = state.value
        if (current.connection !in setOf(ConnectionPhase.DISCONNECTED, ConnectionPhase.DISCOVERING) || current.searchingNearby) return
        clearPairingDrafts()
        active?.cancel()
        mutableState.update {
            it.copy(connection = ConnectionPhase.DISCOVERING, nearbyDevices = emptyList(), searchingNearby = true, message = null)
        }
        active = viewModelScope.launch {
            try {
                withTimeoutOrNull(15_000) {
                    bluetooth.search().collect { device ->
                        mutableState.update { it.copy(nearbyDevices = it.nearbyDevices + device) }
                    }
                }
                ensureActive()
                mutableState.update { it.copy(searchingNearby = false) }
            } catch (error: PairingException) {
                ensureActive()
                cancelPairing(error.failure.message)
            }
        }
    }

    fun nearbyPermissionDenied() = show(
        if (Build.VERSION.SDK_INT >= 31) "请允许查找附近设备，再重试。"
        else "请允许定位并开启系统定位，再查找附近设备。",
    )

    fun stopNearbySearch() {
        if (state.value.connection == ConnectionPhase.DISCOVERING) cancelPairing()
    }

    fun connectNearby(device: NearbyDevice) {
        if (state.value.connection != ConnectionPhase.DISCOVERING || device !in state.value.nearbyDevices) return
        beginPairing(device.channel, nearby = true) { joining ->
            bluetooth.join(device, joining, discovery::find)
        }
    }

    fun connect(code: String) {
        if (state.value.connection != ConnectionPhase.DISCONNECTED) return
        clearPairingDrafts()
        val invitation = try { LanInvitation.parseForJoin(code) } catch (error: PairingException) {
            show(error.failure.message)
            return
        }
        beginPairing(invitation.channel, retryCode = code, expiresAt = invitation.expiresAt) { joining ->
            if (invitation.channel == PairingChannel.LAN) discovery.join(joining, invitation)
            else withContext(Dispatchers.IO) { joining.join(invitation) }
            null
        }
    }

    private fun beginPairing(
        channel: PairingChannel,
        nearby: Boolean = false,
        retryCode: String? = null,
        expiresAt: Instant? = null,
        join: suspend (LanConnection) -> String?,
    ) {
        if (connection != null || hosting != null) return
        val previous = active
        previous?.cancel()
        val joining = LanConnection()
        connection = joining
        mutableState.update {
            it.copy(
                connection = ConnectionPhase.CONNECTING, channel = channel, nearbyDevices = emptyList(),
                searchingNearby = false, message = null,
            )
        }
        active = viewModelScope.launch {
            try {
                previous?.join()
                val code = join(joining)
                if (joining === connection) {
                    mutableState.update { it.copy(connection = ConnectionPhase.CONFIRM, pendingDisplayId = joining.displayId, verificationCode = code) }
                }
            } catch (error: PairingException) {
                if (joining === connection) {
                    val message = if (nearby && error.failure in setOf(PairingFailure.INVALID_CODE, PairingFailure.EXPIRED)) {
                        "这次邀请已失效。请在对方设备上重新开启附近配对，再试一次。"
                    } else error.failure.message
                    cancelPairing(message)
                    if (retryCode != null && expiresAt != null && error.failure.canRetryCode(expiresAt)) {
                        manualPairingCode = retryCode
                        canRetryConnection = true
                        retryExpiry = viewModelScope.launch {
                            delay((expiresAt.toEpochMilli() - System.currentTimeMillis()).coerceIn(0L, 120_000L) + 1)
                            clearPairingDrafts()
                            show(PairingFailure.EXPIRED.message)
                        }
                    }
                }
            }
        }
    }

    fun approve() {
        val current = connection ?: return
        val pairing = state.value
        if (pairing.connection != ConnectionPhase.CONFIRM) return
        val channel = pairing.channel ?: return
        mutableState.update { it.copy(connection = ConnectionPhase.APPROVING, message = null) }
        active = viewModelScope.launch {
            try {
                withContext(Dispatchers.IO) { current.approve() }
                if (current !== connection) return@launch
                val id = pairing.replacingDevice ?: nextDeviceId++
                val pairHost = hosting
                val retainedHost = pairHost?.takeIf { channel == PairingChannel.BLUETOOTH }
                val session = BackupSession(
                    connection = current,
                    scope = viewModelScope,
                    library = files,
                    onOffer = { count -> askToReceive(id, current, count) },
                    onReceive = { progress, finished ->
                        viewModelScope.launch {
                            val peer = peers[id]?.takeIf { it.connection === current } ?: return@launch
                            updatePeer(id) { it.copy(incomingProgress = progress, receiving = !finished) }
                            if (finished) peer.releaseIncoming()
                        }
                    },
                    onReviewTimeout = {
                        viewModelScope.launch {
                            if (peers[id]?.connection === current) disconnectPeer(id, reviewExpired = true)
                        }
                    },
                    onDisconnected = {
                        viewModelScope.launch {
                            if (peers[id]?.connection === current) disconnectPeer(id)
                        }
                    },
                )
                peers[id] = Peer(id, channel, current, session, retainedHost)
                connection = null
                hosting = null
                active = null
                clearPairingDrafts()
                mutableState.update { state ->
                    val devices = if (pairing.replacingDevice == null) state.devices + PairedDevice(id, channel, displayId = current.displayId)
                    else state.devices.map {
                        if (it.id == id) it.copy(channel = channel, connected = true, selected = true,
                            displayId = current.displayId, reviewExpired = false, outgoingAttempt = null) else it
                    }
                    state.copy(connection = ConnectionPhase.READY, channel = null, pendingDisplayId = null,
                        verificationCode = null, devices = devices, replacingDevice = null, selectionNotice = null)
                }
                session.start()
                if (pairHost != null && retainedHost == null) withContext(NonCancellable + Dispatchers.IO) { pairHost.close() }
            } catch (error: PairingException) {
                if (current === connection) {
                    cancelPairing(error.failure.message)
                }
            }
        }
    }

    private suspend fun askToReceive(
        id: Int, current: LanConnection, count: Int, startedNanos: Long = System.nanoTime(),
    ): ReceiveDecision =
        withContext(Dispatchers.Main) {
            val peer = peers[id]?.takeIf { it.connection === current } ?: return@withContext ReceiveDecision.DECLINE
            if (!state.value.canReviewIncoming(id)) return@withContext ReceiveDecision.BUSY
            peer.incomingSlot = transferSlots.tryReserve(peer.channel) ?: return@withContext ReceiveDecision.BUSY
            val request = Consent(IncomingOffer(id, count, startedNanos))
            consent = request
            mutableState.update { it.copy(incoming = request.offer, viewedOffer = null, review = null) }
            var accepted = false
            try {
                accepted = request.decision.await()
                if (accepted) ReceiveDecision.ACCEPT else ReceiveDecision.DECLINE
            } finally {
                if (!accepted) peer.releaseIncoming()
                if (consent === request) {
                    consent = null
                    mutableState.update { it.copy(incoming = null, viewedOffer = null) }
                }
            }
        }

    fun viewIncoming(offer: IncomingOffer): Boolean {
        mutableState.update { it.viewing(offer) }
        return state.value.viewedOffer === offer && state.value.incoming === offer
    }

    fun decide(offer: IncomingOffer, accepted: Boolean) {
        if (state.value.viewedOffer !== offer) return
        val current = consent?.takeIf { it.offer === offer && offer.remainingSeconds() > 0 } ?: return
        consent = null
        mutableState.update { state ->
            state.copy(incoming = null, viewedOffer = null, devices = state.devices.map { device ->
                if (device.id == offer.peerId) device.receiveDecision(offer.count, accepted) else device
            })
        }
        current.decision.complete(accepted)
    }

    fun select(uris: List<Uri>) {
        if (uris.isEmpty()) return
        val selected = uris.toList()
        mutableState.update { it.copy(selection = SelectedPhotos(selected.size, selected::get), selectionNotice = null, review = null) }
    }

    fun pickerUnavailable() = mutableState.update {
        it.copy(selectionNotice = "无法打开照片选择器。请检查系统相册后重试。")
    }

    fun toggleRecipient(id: Int) = mutableState.update { it.toggleRecipient(id) }

    fun send(shown: BackupUiState) {
        submit(SendRequest(shown.selection ?: return, shown.targets, retry = false))
    }

    fun retry(device: PairedDevice) {
        submit(SendRequest(device.sentPhotos ?: return, listOf(device), retry = true))
    }

    fun dismissReview() = mutableState.update { it.copy(review = null) }

    fun confirmReview(request: SendRequest) {
        if (state.value.review !== request) return
        dismissReview()
        submit(request, confirmed = true)
    }

    private fun submit(request: SendRequest, confirmed: Boolean = false) {
        val current = state.value
        val targets = request.targets.mapNotNull { peers[it.id] }
        if (!current.accepts(request) || targets.size != request.targets.size || targets.any { it.sender.current != null }) {
            mutableState.update { it.copy(selectionNotice = "未发送。请重新核对选片和接收设备。") }
            return
        }
        val selected = request.selection
        if (!confirmed && selected.requiresReview) {
            mutableState.update { it.copy(review = request) }
            return
        }
        selected.submitted = true
        val transfers = targets.associate { peer ->
            peer.id to peer.sender.enqueue()
        }
        mutableState.update { state ->
            state.copy(selectionNotice = null, devices = state.devices.map { device ->
                val transfer = transfers[device.id] ?: return@map device
                device.copy(
                    sentPhotos = selected,
                    outgoing = OutgoingPhase.QUEUED,
                    outgoingProgress = BatchProgress(selected.count),
                    outgoingAttempt = transfer,
                )
            })
        }
        targets.forEach { peer ->
            val transfer = transfers.getValue(peer.id)
            viewModelScope.launch(start = CoroutineStart.UNDISPATCHED) {
                transfer.run(transferSlots, peer.channel) {
                    sendToPeer(peer, transfer, selected)
                }
            }
        }
    }

    private suspend fun sendToPeer(peer: Peer, attempt: OutgoingTransfer, photos: SelectedPhotos) {
        if (!isCurrentAttempt(peer, attempt)) return
        val reading = peer.sender.startRead()
        try {
            updatePeer(peer.id) { it.copy(outgoing = OutgoingPhase.WAITING) }
            val result = peer.session.send(photos.count, { index, checkActive ->
                photos.snapshots.acquire(index, checkActive) { item, check ->
                    files.reclaimIdleStaging()
                    reading.prepare(application.contentResolver, photos.uriAt(item), application.cacheDir, check)
                }
            }) { progress ->
                viewModelScope.launch {
                    updatePeer(peer.id) { it.reportOutgoingProgress(attempt, progress) }
                }
            }
            if (!isCurrentAttempt(peer, attempt)) return
            peer.sender.complete(attempt)
            updatePeer(peer.id) {
                when (result) {
                    is SendResult.Completed -> it.copy(outgoing = OutgoingPhase.COMPLETED, outgoingProgress = result.progress)
                    SendResult.Declined -> it.copy(outgoing = OutgoingPhase.DECLINED)
                    SendResult.Busy -> it.copy(outgoing = OutgoingPhase.BUSY)
                }
            }
        } catch (error: CancellationException) {
            if (isCurrentAttempt(peer, attempt)) disconnectPeer(peer.id)
            throw error
        } catch (_: Exception) {
            if (isCurrentAttempt(peer, attempt)) disconnectPeer(peer.id)
        }
    }

    private fun isCurrentAttempt(peer: Peer, attempt: OutgoingTransfer): Boolean =
        peers[peer.id] === peer && peer.sender.current === attempt

    fun showExpiredDevice(id: Int) = mutableState.update {
        if (it.expiredSender?.id == id) it.copy(expiredReviewId = null, revealDeviceId = id) else it
    }

    fun didRevealDevice(id: Int) = mutableState.update {
        if (it.revealDeviceId == id) it.copy(revealDeviceId = null) else it
    }

    fun disconnectPeer(id: Int, reviewExpired: Boolean = false) {
        val peer = peers.remove(id) ?: return
        peer.sender.cancel()
        if (consent?.offer?.peerId == id) {
            consent?.decision?.complete(false)
            consent = null
            mutableState.update { it.copy(incoming = null, viewedOffer = null) }
        }
        val last = peers.isEmpty()
        mutableState.update { state ->
            val disconnected = state.devices.map { device ->
                if (device.id != id) device else device.copy(
                    connected = false,
                    selected = false,
                    reviewExpired = reviewExpired,
                    incomingRejected = !reviewExpired && device.incomingRejected,
                    outgoing = if (device.outgoing?.running == true) OutgoingPhase.INTERRUPTED else device.outgoing,
                    incomingInterrupted = device.incomingInterrupted || device.receiving,
                    receiving = false,
                )
            }
            state.copy(
                connection = if (last && state.connection == ConnectionPhase.READY) ConnectionPhase.DISCONNECTED else state.connection,
                devices = disconnected,
                review = state.review?.takeUnless { request -> request.targets.any { it.id == id } },
                expiredReviewId = if (reviewExpired) id else state.expiredReviewId,
                replacingDevice = if (last && state.connection == ConnectionPhase.READY) {
                    disconnected.singleOrNull { it.needsRetry || it.incomingInterrupted || it.reviewExpired }?.id
                } else state.replacingDevice,
            )
        }
        viewModelScope.launch {
            try {
                withContext(NonCancellable + Dispatchers.IO) {
                    peer.close()
                }
            } finally {
                peer.releaseIncoming()
            }
        }
    }

    fun cancelPairing(message: String? = null) {
        clearPairingDrafts()
        val closing = connection
        connection = null
        val closingHost = hosting
        hosting = null
        active?.cancel()
        active = null
        mutableState.update {
            it.copy(
                connection = if (peers.isEmpty() || message != null) ConnectionPhase.DISCONNECTED else ConnectionPhase.READY,
                channel = null,
                replacingDevice = it.replacingDevice.takeIf { message != null },
                nearbyDevices = emptyList(),
                invitation = null,
                searchingNearby = false,
                verificationCode = null,
                pendingDisplayId = null,
                message = message,
            )
        }
        viewModelScope.launch {
            withContext(NonCancellable + Dispatchers.IO) {
                closing?.close()
                closingHost?.close()
            }
        }
    }

    private fun updatePeer(id: Int, change: (PairedDevice) -> PairedDevice) {
        mutableState.update { state -> state.copy(devices = state.devices.map { if (it.id == id) change(it) else it }) }
    }

    suspend fun watchLibrary() = library.watch(
        receiving = state.map { it.receiving }.distinctUntilChanged(),
        loading = { mutableState.update { it.copy(loadingLibrary = true, libraryLoadFailed = false) } },
        present = { inventory ->
            mutableState.update { it.copy(photos = inventory.photos, libraryUnreadable = inventory.unreadable, loadingLibrary = false) }
        },
        failed = ::libraryReadFailed,
    )

    fun retryLibrary() = library.retry()

    private fun libraryReadFailed() {
        mutableState.update { it.copy(loadingLibrary = false, libraryLoadFailed = true) }
    }

    fun prepareExport(photo: LibraryPhoto) {
        pendingExport = photo
        mutableState.update { it.copy(libraryFeedback = null) }
    }

    fun finishExport(target: Uri?) {
        val photo = pendingExport
        pendingExport = null
        if (photo == null || target == null) return
        viewModelScope.launch {
            try {
                withContext(Dispatchers.IO) {
                    val output = application.contentResolver.openOutputStream(target) ?: throw IOException()
                    output.use { out -> photo.file.inputStream().use { it.copyTo(out) } }
                }
                showLibraryMessage(photo, "照片已导出。", failed = false)
            } catch (_: IOException) {
                showLibraryMessage(photo, "无法导出照片，请检查保存位置。")
            } catch (_: SecurityException) {
                showLibraryMessage(photo, "无法写入选定位置，请重新选择。")
            }
        }
    }

    fun exportUnavailable(photo: LibraryPhoto) {
        pendingExport = null
        showLibraryMessage(photo, "无法打开文件选择器。请检查系统文件应用或使用分享。")
    }

    fun previewUnavailable(photo: LibraryPhoto) = showLibraryMessage(photo, "无法预览该照片。可以导出后用其他应用打开。")

    fun shareUnavailable(photo: LibraryPhoto) = showLibraryMessage(photo, "无法打开系统分享。可以选择导出照片。")

    private fun show(message: String) = mutableState.update { it.copy(message = message) }

    fun clearLibraryFeedback(feedback: LibraryFeedback) = mutableState.update {
        if (it.libraryFeedback === feedback) it.copy(libraryFeedback = null) else it
    }

    private fun showLibraryMessage(photo: LibraryPhoto, message: String, failed: Boolean = true) =
        mutableState.update { it.copy(libraryFeedback = LibraryFeedback(photo, message, failed)) }

    override fun onCleared() {
        hotspot.stop()
        val closing = peers.values.toList()
        peers.clear()
        closing.forEach { it.sender.cancel() }
        // The ViewModel scope has already been cancelled. Finish blocking cleanup off the UI thread.
        CoroutineScope(Dispatchers.IO).launch {
            hosting?.close()
            connection?.close()
            closing.forEach { peer -> launch {
                try { peer.close() } finally { peer.releaseIncoming() }
            } }
        }
    }

    private val PairingFailure.message: String
        get() = when (this) {
            PairingFailure.INVALID_CODE -> "配对码无效，请从对方设备复制完整配对码。"
            PairingFailure.EXPIRED -> "配对码已失效，请在对方设备上重新生成。"
            PairingFailure.CLOCK_MISMATCH -> "无法核实邀请，请将两台设备的时间设为自动，再重新配对。"
            PairingFailure.IDENTITY -> "设备身份不符，请在对方设备上重新生成配对码。"
            PairingFailure.VERSION -> "设备的备份协议版本不同，请更新应用。"
            PairingFailure.NETWORK -> "无法连接对方设备。请确认两台设备在同一局域网，并检查本地网络权限。"
            PairingFailure.TAILSCALE -> "Tailscale 连接未完成。请检查两端网络和访问权限后重试。"
            PairingFailure.RELAY -> "公网中继连接未完成。请检查网络和中继服务后重试。"
            PairingFailure.BLUETOOTH -> "无法通过蓝牙连接对方设备。请检查两端的蓝牙、附近设备权限和本次邀请。"
        }
}

internal fun PairingFailure.canRetryCode(expiresAt: Instant, now: Instant = Instant.now()): Boolean =
    expiresAt > now && (this == PairingFailure.NETWORK || this == PairingFailure.TAILSCALE || this == PairingFailure.RELAY)
