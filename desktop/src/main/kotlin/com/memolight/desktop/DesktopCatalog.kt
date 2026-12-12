package com.memolight.desktop

import com.memolight.desktop.storage.DesktopLibrary
import com.memolight.desktop.storage.DesktopSettings
import java.nio.file.Path
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** The window owns one selected destination and at most one read of its catalog. */
internal class DesktopCatalog(
    private val scope: CoroutineScope,
    private val cache: Path,
    private val settings: DesktopSettings,
    private val state: MutableStateFlow<WorkspaceState>,
) {
    var active: DesktopLibrary? = null
        private set
    private var reader: Job? = null
    private var loadedRevision: Long? = null

    fun select(parent: Path) {
        val current = state.value
        if (!current.settingsLoaded || current.savingFolder || current.checkingFolder || current.devices.any { it.receiving }) return
        state.update { it.copy(savingFolder = true, folderFeedback = null) }
        scope.launch {
            val root = parent.toAbsolutePath().normalize().resolve("Memolight")
            val identity = try {
                withContext(Dispatchers.IO) {
                    val id = DesktopLibrary(root, cache).initialize()
                    settings.saveFolder(root, id)
                    id
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                state.update { it.copy(savingFolder = false, folderFeedback = "无法使用这个文件夹，请选择可写的位置。") }
                return@launch
            }
            close()
            active = DesktopLibrary(root, cache, identity)
            state.update { it.copy(
                settings = it.settings.copy(folder = root, folderIdentity = identity),
                savingFolder = false, folderUnavailable = false, folderFeedback = "已保存接收位置",
                photos = emptyList(), libraryLoading = false, libraryFeedback = null,
            ) }
            refreshIfChanged()
        }
    }

    fun refreshIfChanged() {
        val library = active ?: return
        if (state.value.page == Page.LIBRARY && library.revision != loadedRevision) open()
    }

    /** Even a cached list needs a cheap identity check on re-entry after a drive change. */
    fun open(force: Boolean = false) {
        val saved = state.value.settings
        val root = saved.folder ?: return
        if (reader?.isActive == true) return
        val existing = active
        val revision = existing?.revision ?: 0L
        val scan = state.value.page == Page.LIBRARY && (force || revision != loadedRevision)
        if (scan || existing == null) state.update { it.copy(libraryLoading = true) }
        reader = scope.launch {
            try {
                val identity = saved.folderIdentity ?: withContext(Dispatchers.IO) { bindLegacyFolder(root) }
                val library = existing ?: DesktopLibrary(root, cache, identity)
                val listing = withContext(Dispatchers.IO) {
                    if (scan) library.listing(coroutineContext::ensureActive)
                    else {
                        library.validate()
                        null
                    }
                }
                active = library
                if (listing != null) loadedRevision = revision
                state.update {
                    val feedback = when {
                        listing == null -> it.libraryFeedback?.takeUnless { hint -> hint == UNAVAILABLE }
                        listing.unreadable == 0 -> null
                        else -> "已显示 ${listing.photos.size} 张，另有 ${listing.unreadable} 条记录无法读取。"
                    }
                    it.copy(settings = it.settings.copy(folderIdentity = identity),
                        photos = listing?.photos ?: it.photos, libraryLoading = false, libraryFeedback = feedback,
                        folderUnavailable = false, folderFeedback = it.folderFeedback?.takeUnless { hint -> hint == UNAVAILABLE })
                }
                reader = null
                // A write or a first navigation to the library may have arrived during the read.
                if (listing == null || state.value.devices.none { it.receiving }) refreshIfChanged()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // An I/O error from a cancelled reader must not clear a newly selected destination.
                coroutineContext.ensureActive()
                reader = null
                unavailable()
            }
        }
    }

    private fun bindLegacyFolder(root: Path): String {
        val identity = DesktopLibrary(root, cache).validate()
        settings.bindLegacyFolder(root, identity)
        return identity
    }

    fun unavailable() {
        close()
        state.update { it.copy(photos = emptyList(), libraryLoading = false, libraryFeedback = UNAVAILABLE,
            folderUnavailable = true, folderFeedback = UNAVAILABLE) }
    }

    fun close() {
        reader?.cancel()
        reader = null
        active = null
        loadedRevision = null
    }

    private companion object {
        const val UNAVAILABLE = "请重新连接备份盘或选择接收位置。"
    }
}
