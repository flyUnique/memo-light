package com.memolight.android.backup

import android.app.Application
import android.net.Uri
import android.os.Build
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
import com.memolight.protocol.BackupSession
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.HostedPairing
import com.memolight.protocol.LanConnection
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import com.memolight.protocol.SendResult
import java.io.IOException
import java.security.GeneralSecurityException
import java.security.ProviderException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

internal enum class ConnectionPhase { DISCONNECTED, DISCOVERING, STARTING_INVITATION, WAITING_FOR_DEVICE, CONNECTING, CONFIRM, APPROVING, READY }

internal data class BackupUiState(
    val connection: ConnectionPhase = ConnectionPhase.DISCONNECTED,
    val channel: PairingChannel? = null,
    val nearbyDevices: List<NearbyDevice> = emptyList(),
    val invitation: PublishedInvitation? = null,
    val searchingNearby: Boolean = false,
    val verificationCode: String? = null,
    val selectionCount: Int = 0,
    val sending: Boolean = false,
    val receiving: Boolean = false,
    val retrying: Boolean = false,
    val incomingCount: Int? = null,
    val outgoingProgress: BatchProgress? = null,
    val incomingProgress: BatchProgress? = null,
    val interruptedProgress: BatchProgress? = null,
    val photos: List<LibraryPhoto> = emptyList(),
    val loadingLibrary: Boolean = true,
    val libraryLoadFailed: Boolean = false,
    val message: String? = null,
    val libraryMessage: String? = null,
) {
    val canStart: Boolean
        get() = connection == ConnectionPhase.READY && !sending && !receiving && incomingCount == null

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
    private var selection: List<Uri> = emptyList()
    private var connection: LanConnection? = null
    private var session: BackupSession? = null
    private var active: Job? = null
    private var hosting: AndroidInvitationHost? = null
    private var consent: CompletableDeferred<Boolean>? = null
    private val libraryRetries = MutableStateFlow(0L)
    private var loadedLibraryRevision: Long? = null

    init {
        viewModelScope.launch(Dispatchers.IO) { mutableHostSettings.value = hostSettingsStore.load() }
    }

    fun publishInvitation(request: HostRequest) {
        if (state.value.connection != ConnectionPhase.DISCONNECTED) return
        val invitation = AndroidInvitationHost(application, hostSettingsStore, request, ::hostBluetoothInterrupted)
        hosting = invitation
        mutableState.update {
            it.copy(connection = ConnectionPhase.STARTING_INVITATION, channel = request.channel, message = null)
        }
        active = viewModelScope.launch {
            var accepted: HostedPairing? = null
            try {
                val published = withContext(Dispatchers.IO) {
                    invitation.start(viewModelScope).also { mutableHostSettings.value = hostSettingsStore.load() }
                }
                ensureActive()
                mutableState.update { it.copy(connection = ConnectionPhase.WAITING_FOR_DEVICE, invitation = published) }
                withContext(Dispatchers.IO) { accepted = invitation.accept() }
                val pairing = checkNotNull(accepted)
                if (hosting !== invitation) return@launch
                connection = pairing.connection
                mutableState.update {
                    it.copy(connection = ConnectionPhase.CONFIRM, invitation = null, verificationCode = pairing.verificationCode)
                }
            } catch (error: PairingException) {
                if (hosting === invitation) disconnect(invitationFailure(request.channel, error.failure))
            } catch (_: IOException) {
                if (hosting === invitation) disconnect(invitationFailure(request.channel))
            } catch (_: GeneralSecurityException) {
                if (hosting === invitation) disconnect("无法使用本机保存的设备身份或凭证。请重新输入中继访问密钥，或重试配对。")
            } catch (_: ProviderException) {
                if (hosting === invitation) disconnect("无法使用本机安全存储，请重试配对。")
            } catch (_: SecurityException) {
                if (hosting === invitation) disconnect(invitationFailure(request.channel))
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
            if (hosting === invitation && pendingInvitation) disconnect("附近配对已停止。请检查蓝牙，再重新创建邀请。")
        }
    }

    private val pendingInvitation: Boolean
        get() = when (state.value.connection) {
            ConnectionPhase.STARTING_INVITATION, ConnectionPhase.WAITING_FOR_DEVICE -> true
            else -> false
        }

    fun stopHosting() {
        if (state.value.withdrawInvitationOnBackground) disconnect()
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
        if (connection != null || hosting != null || state.value.searchingNearby) return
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
                disconnect(error.failure.message)
            }
        }
    }

    fun nearbyPermissionDenied() = show(
        if (Build.VERSION.SDK_INT >= 31) "请允许查找附近设备，再重试。"
        else "请允许定位并开启系统定位，再查找附近设备。",
    )

    fun stopNearbySearch() {
        if (state.value.connection == ConnectionPhase.DISCOVERING) disconnect()
    }

    fun connectNearby(device: NearbyDevice) {
        if (state.value.connection != ConnectionPhase.DISCOVERING || device !in state.value.nearbyDevices) return
        beginPairing(device.channel, nearby = true) { joining ->
            bluetooth.join(device, joining, discovery::find)
        }
    }

    fun connect(code: String) {
        if (connection != null || hosting != null) return
        val invitation = try { LanInvitation.parse(code) } catch (error: PairingException) {
            show(error.failure.message)
            return
        }
        beginPairing(invitation.channel) { joining ->
            val address = if (invitation.channel == PairingChannel.LAN) discovery.find(invitation) else null
            withContext(Dispatchers.IO) { joining.join(invitation, address) }
            null
        }
    }

    private fun beginPairing(
        channel: PairingChannel,
        nearby: Boolean = false,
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
                    mutableState.update { it.copy(connection = ConnectionPhase.CONFIRM, verificationCode = code) }
                }
            } catch (error: PairingException) {
                if (joining === connection) {
                    val message = if (nearby && error.failure in setOf(PairingFailure.INVALID_CODE, PairingFailure.EXPIRED)) {
                        "这次邀请已失效。请在对方设备上重新开启附近配对，再试一次。"
                    } else error.failure.message
                    disconnect(message)
                }
            }
        }
    }

    fun approve() {
        val current = connection ?: return
        if (mutableState.value.connection != ConnectionPhase.CONFIRM) return
        mutableState.update { it.copy(connection = ConnectionPhase.APPROVING, message = null) }
        active = viewModelScope.launch {
            try {
                withContext(Dispatchers.IO) { current.approve() }
                if (current !== connection) return@launch
                session = BackupSession(
                    connection = current,
                    scope = viewModelScope,
                    library = files,
                    onOffer = { count -> askToReceive(current, count) },
                    onReceive = { update, finished ->
                        viewModelScope.launch {
                            if (current === connection) {
                                mutableState.update { it.copy(incomingProgress = update, receiving = !finished) }
                            }
                        }
                    },
                    onDisconnected = {
                        viewModelScope.launch {
                            if (current === connection) disconnect("连接已结束。请重新配对后重试。")
                        }
                    },
                ).also {
                    mutableState.update { state -> state.copy(connection = ConnectionPhase.READY, verificationCode = null) }
                    it.start()
                }
            } catch (error: PairingException) {
                if (current === connection) {
                    val failure = if (error.failure == PairingFailure.NETWORK && state.value.channel == PairingChannel.BLUETOOTH) {
                        PairingFailure.BLUETOOTH
                    } else error.failure
                    disconnect(failure.message)
                }
            }
        }
    }

    private suspend fun askToReceive(current: LanConnection, count: Int): Boolean = withContext(Dispatchers.Main) {
        if (current !== connection || consent != null) return@withContext false
        val decision = CompletableDeferred<Boolean>()
        consent = decision
        mutableState.update { it.copy(incomingCount = count, incomingProgress = null, outgoingProgress = null, interruptedProgress = null, message = null) }
        try {
            decision.await()
        } finally {
            if (consent === decision) {
                consent = null
                mutableState.update { it.copy(incomingCount = null) }
            }
        }
    }

    fun decide(accepted: Boolean) {
        val current = consent ?: return
        consent = null
        mutableState.update {
            it.copy(incomingCount = null, receiving = accepted, message = if (accepted) null else "已拒绝本批照片。设备仍已配对。")
        }
        current.complete(accepted)
    }

    fun select(uris: List<Uri>) {
        if (mutableState.value.sending || uris.isEmpty()) return
        selection = uris.toList()
        mutableState.update { it.copy(selectionCount = selection.size, outgoingProgress = null, retrying = false, message = null) }
    }

    fun send() {
        val current = connection ?: return
        val sender = session ?: return
        val selected = selection
        if (!mutableState.value.canStart || selected.isEmpty()) return
        mutableState.update { it.copy(sending = true, incomingProgress = null, outgoingProgress = null, interruptedProgress = null, message = null) }
        active = viewModelScope.launch {
            try {
                val result = sender.send(
                    selected.size,
                    prepare = { index, checkActive -> files.prepare(application.contentResolver, selected[index], checkActive) },
                    onProgress = { progress ->
                        viewModelScope.launch {
                            if (current === connection) mutableState.update { it.copy(outgoingProgress = progress) }
                        }
                    },
                )
                if (current !== connection) return@launch
                mutableState.update {
                    if (it.incomingCount != null || it.receiving) return@update it.copy(sending = false)
                    when (result) {
                        is SendResult.Completed -> it.copy(sending = false, outgoingProgress = result.progress)
                        SendResult.Declined -> it.copy(sending = false, retrying = true, message = "接收端拒绝了本批。可以重发同一批。")
                        SendResult.Busy -> it.copy(sending = false, retrying = true, message = "对方正在发起备份，请稍后重试这一批。")
                    }
                }
            } catch (error: CancellationException) {
                throw error
            } catch (_: IOException) {
                if (current === connection) disconnect("连接已中断。重新配对后可以重发同一批。")
            }
        }
    }

    fun disconnect(message: String? = null) {
        val closing = connection
        connection = null
        val closingHost = hosting
        hosting = null
        val established = session
        session = null
        active?.cancel()
        active = null
        consent?.complete(false)
        consent = null
        mutableState.update {
            val interrupted = it.sending || it.receiving
            BackupUiState(
                selectionCount = selection.size,
                photos = it.photos,
                loadingLibrary = it.loadingLibrary,
                libraryLoadFailed = it.libraryLoadFailed,
                libraryMessage = it.libraryMessage,
                retrying = it.retrying || it.sending,
                interruptedProgress = if (interrupted) (it.outgoingProgress ?: it.incomingProgress) else it.interruptedProgress,
                message = message ?: if (interrupted) "已断开连接。重新配对后可以重试这一批。" else null,
            )
        }
        viewModelScope.launch(Dispatchers.IO) {
            established?.close()
            closing?.close()
            closingHost?.close()
        }
    }

    suspend fun watchLibrary() {
        combine(files.libraryChanges, state.map { it.receiving }.distinctUntilChanged(), libraryRetries, ::Triple)
            .collectLatest { (revision, receiving) ->
                // Keep the visible snapshot during a batch and reload once the receive ends.
                if (revision == loadedLibraryRevision || (receiving && loadedLibraryRevision != null)) return@collectLatest
                mutableState.update { it.copy(loadingLibrary = true, libraryLoadFailed = false) }
                try {
                    val photos = withContext(Dispatchers.IO) { files.list() }
                    if (revision != files.libraryChanges.value) return@collectLatest
                    loadedLibraryRevision = revision
                    mutableState.update { it.copy(photos = photos, loadingLibrary = false) }
                } catch (_: IOException) {
                    libraryReadFailed()
                } catch (_: SecurityException) {
                    libraryReadFailed()
                }
            }
    }

    fun retryLibrary() = libraryRetries.update { it + 1 }

    private fun libraryReadFailed() {
        mutableState.update { it.copy(loadingLibrary = false, libraryLoadFailed = true) }
    }

    fun export(photo: LibraryPhoto, target: Uri) {
        viewModelScope.launch {
            try {
                withContext(Dispatchers.IO) {
                    val output = application.contentResolver.openOutputStream(target) ?: throw IOException()
                    output.use { out -> photo.file.inputStream().use { it.copyTo(out) } }
                }
                showLibraryMessage("照片已导出。")
            } catch (_: IOException) {
                showLibraryMessage("无法导出照片，请检查保存位置。")
            } catch (_: SecurityException) {
                showLibraryMessage("无法写入选定位置，请重新选择。")
            }
        }
    }

    fun previewUnavailable() = showLibraryMessage("无法预览该照片。可以导出后用其他应用打开。")

    fun shareUnavailable() = showLibraryMessage("无法打开系统分享。可以选择导出照片。")

    private fun show(message: String) = mutableState.update { it.copy(message = message) }

    private fun showLibraryMessage(message: String) = mutableState.update { it.copy(libraryMessage = message) }

    override fun onCleared() {
        hotspot.stop()
        hosting?.close()
        // Closing the stream also unblocks the IO coroutine after the scope was cancelled.
        connection?.close()
        session?.close()
    }

    private val PairingFailure.message: String
        get() = when (this) {
            PairingFailure.INVALID_CODE -> "配对码无效，请从对方设备复制完整配对码。"
            PairingFailure.EXPIRED -> "配对码已失效，请在对方设备上重新生成。"
            PairingFailure.IDENTITY -> "无法确认对方设备的身份，请核对当前设备并重新配对。"
            PairingFailure.VERSION -> "设备的备份协议版本不同，请更新应用。"
            PairingFailure.NETWORK -> "无法连接对方设备。请确认两台设备在同一局域网，并检查本地网络权限。"
            PairingFailure.TAILSCALE -> "无法通过 Tailscale 连接对方设备。请检查两端网络和访问权限。"
            PairingFailure.RELAY -> "无法连接公网中继。请检查网络，或请管理员检查中继服务和证书。"
            PairingFailure.BLUETOOTH -> "无法通过蓝牙连接对方设备。请检查两端的蓝牙、附近设备权限和本次邀请。"
        }
}
