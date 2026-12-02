package com.memolight.android.backup

import android.app.Application
import android.net.Uri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.memolight.android.pairing.MacDiscovery
import com.memolight.protocol.BackupSession
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.LanConnection
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import com.memolight.protocol.SendResult
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal enum class ConnectionPhase { DISCONNECTED, CONNECTING, CONFIRM, APPROVING, READY }

internal data class BackupUiState(
    val connection: ConnectionPhase = ConnectionPhase.DISCONNECTED,
    val channel: PairingChannel? = null,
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
    val message: String? = null,
    val libraryMessage: String? = null,
) {
    val canStart: Boolean
        get() = connection == ConnectionPhase.READY && !sending && !receiving && incomingCount == null
}

internal class BackupViewModel(private val application: Application) : AndroidViewModel(application) {
    private val discovery = MacDiscovery(application)
    private val files = PhotoFiles(application.filesDir.resolve("Memolight"), application.cacheDir)
    private val mutableState = MutableStateFlow(BackupUiState())
    val state = mutableState.asStateFlow()
    private var selection: List<Uri> = emptyList()
    private var connection: LanConnection? = null
    private var session: BackupSession? = null
    private var active: Job? = null
    private var consent: CompletableDeferred<Boolean>? = null
    private var refresh: Job? = null

    init { refreshLibrary() }

    fun connect(code: String) {
        if (connection != null) return
        val invitation = try { LanInvitation.parse(code) } catch (error: PairingException) {
            show(error.failure.message)
            return
        }
        val joining = LanConnection()
        connection = joining
        mutableState.update { it.copy(connection = ConnectionPhase.CONNECTING, channel = invitation.channel, message = null) }
        active = viewModelScope.launch {
            try {
                val address = if (invitation.channel == PairingChannel.LAN) discovery.find(invitation) else null
                withContext(Dispatchers.IO) { joining.join(invitation, address) }
                if (joining === connection) mutableState.update { it.copy(connection = ConnectionPhase.CONFIRM) }
            } catch (error: PairingException) {
                if (joining === connection) disconnect(error.failure.message)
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
                                if (finished) refreshLibrary()
                            }
                        }
                    },
                    onDisconnected = {
                        viewModelScope.launch {
                            if (current === connection) disconnect("连接已结束。请重新配对后重试。")
                        }
                    },
                ).also {
                    mutableState.update { state -> state.copy(connection = ConnectionPhase.READY) }
                    it.start()
                }
            } catch (error: PairingException) {
                if (current === connection) disconnect(error.failure.message)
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
                libraryMessage = it.libraryMessage,
                retrying = it.retrying || it.sending,
                interruptedProgress = if (interrupted) (it.outgoingProgress ?: it.incomingProgress) else it.interruptedProgress,
                message = message ?: if (interrupted) "已断开连接。重新配对后可以重试这一批。" else null,
            )
        }
        viewModelScope.launch(Dispatchers.IO) {
            established?.close()
            closing?.close()
        }
        if (established != null) refreshLibrary()
    }

    fun refreshLibrary() {
        refresh?.cancel()
        refresh = viewModelScope.launch {
            val photos = withContext(Dispatchers.IO) { files.list() }
            mutableState.update { it.copy(photos = photos, loadingLibrary = false) }
        }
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
        // Closing the stream also unblocks the IO coroutine after the scope was cancelled.
        connection?.close()
        session?.close()
    }

    private val PairingFailure.message: String
        get() = when (this) {
            PairingFailure.INVALID_CODE -> "配对码无效，请从 Mac 复制完整配对码。"
            PairingFailure.EXPIRED -> "配对码已失效，请在 Mac 重新生成。"
            PairingFailure.IDENTITY -> "无法确认 Mac 的身份，请核对当前设备并重新配对。"
            PairingFailure.VERSION -> "设备的备份协议版本不同，请更新应用。"
            PairingFailure.NETWORK -> "无法连接 Mac。请确认两台设备在同一局域网，并检查本地网络权限。"
            PairingFailure.TAILSCALE -> "无法通过 Tailscale 连接 Mac。请检查两端网络和访问权限。"
            PairingFailure.RELAY -> "无法连接公网中继。请检查网络，或请管理员检查中继服务和证书。"
        }
}
