package com.memolight.android.ui

import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.viewinterop.AndroidView

private const val GUIDE_URL = "file:///android_asset/UserGuide/user-guide.html"

@Composable
internal fun GuidePage() {
    AndroidView(
        modifier = Modifier.fillMaxSize().clipToBounds(),
        factory = { context ->
            WebView(context).apply {
                contentDescription = "图文使用指南"
                settings.allowFileAccess = false
                settings.allowContentAccess = false
                settings.javaScriptEnabled = false
                webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                        request.url.toString().substringBefore('#') != GUIDE_URL
                }
                loadUrl(GUIDE_URL)
            }
        },
        onRelease = { it.destroy() },
    )
}
