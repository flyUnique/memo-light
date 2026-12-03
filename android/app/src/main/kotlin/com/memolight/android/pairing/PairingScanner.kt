package com.memolight.android.pairing

import android.util.Size
import androidx.camera.core.CameraInfoUnavailableException
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun PairingScanner(onResult: (String) -> Unit, onClose: () -> Unit, onManual: () -> Unit) {
    val context = LocalContext.current
    val lifecycle = LocalLifecycleOwner.current
    val submit by rememberUpdatedState(onResult)
    val view = remember(context) {
        PreviewView(context).apply {
            implementationMode = PreviewView.ImplementationMode.COMPATIBLE
            scaleType = PreviewView.ScaleType.FIT_CENTER
        }
    }
    var unavailable by remember { mutableStateOf(false) }

    DisposableEffect(context, lifecycle, view) {
        val disposed = AtomicBoolean()
        val delivered = AtomicBoolean()
        val executor = ContextCompat.getMainExecutor(context)
        val worker = Executors.newSingleThreadExecutor()
        val preview = Preview.Builder().build()
        val analysis = ImageAnalysis.Builder()
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            .setResolutionSelector(
                ResolutionSelector.Builder()
                    .setResolutionStrategy(
                        ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER),
                    )
                    .build(),
            )
            .build()
        val decoder = PairingQrDecoder()
        val future = ProcessCameraProvider.getInstance(context)
        var provider: ProcessCameraProvider? = null
        future.addListener({
            if (!disposed.get()) {
                try {
                    val camera = future.get()
                    provider = camera
                    val selector = if (camera.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) {
                        CameraSelector.DEFAULT_BACK_CAMERA
                    } else CameraSelector.DEFAULT_FRONT_CAMERA
                    preview.setSurfaceProvider(view.surfaceProvider)
                    analysis.setAnalyzer(worker) { frame ->
                        val code = try {
                            val plane = frame.planes.firstOrNull()
                            if (disposed.get() || delivered.get() || plane == null || plane.pixelStride != 1) null
                            else decoder.read(plane.buffer, frame.width, frame.height, plane.rowStride)
                        } finally {
                            frame.close()
                        }
                        if (code != null && delivered.compareAndSet(false, true)) {
                            executor.execute { if (!disposed.get()) submit(code) }
                        }
                    }
                    camera.bindToLifecycle(lifecycle, selector, preview, analysis)
                } catch (_: CameraInfoUnavailableException) { unavailable = true }
                catch (_: ExecutionException) { unavailable = true }
                catch (_: IllegalArgumentException) { unavailable = true }
                catch (_: IllegalStateException) { unavailable = true }
                catch (_: SecurityException) { unavailable = true }
            }
        }, executor)
        onDispose {
            disposed.set(true)
            analysis.clearAnalyzer()
            provider?.unbind(preview, analysis)
            worker.shutdown()
        }
    }

    Dialog(onDismissRequest = onClose) {
        Surface(Modifier.widthIn(max = 420.dp), shape = MaterialTheme.shapes.large) {
            BoxWithConstraints {
                val previewSide = minOf(maxWidth - 40.dp, maxHeight * 0.4f, 320.dp).coerceAtLeast(0.dp)
                Column(
                    Modifier.verticalScroll(rememberScrollState()).padding(20.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Text("扫描配对码", style = MaterialTheme.typography.titleLarge)
                    if (unavailable) {
                        Text("相机当前不可用。可以粘贴对方设备的配对码继续连接。")
                    } else {
                        Text("将对方设备上的二维码放进取景框。")
                        AndroidView(
                            factory = { view },
                            modifier = Modifier.align(Alignment.CenterHorizontally).size(previewSide).clip(RoundedCornerShape(12.dp)),
                        )
                    }
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        TextButton(onClick = onManual) { Text("使用配对码连接") }
                        TextButton(onClick = onClose) { Text("取消") }
                    }
                }
            }
        }
    }
}
