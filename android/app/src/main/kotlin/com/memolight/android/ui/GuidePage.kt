package com.memolight.android.ui

import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.viewinterop.AndroidView

private const val GUIDE_URL = "file:///android_asset/UserGuide/user-guide.html"

@Composable
internal fun GuidePage() {
    var scrollY by rememberSaveable { mutableIntStateOf(0) }
    AndroidView(
        modifier = Modifier.fillMaxSize().clipToBounds(),
        factory = { context ->
            WebView(context).apply {
                val initialScroll = scrollY
                var restored = false
                contentDescription = "图文使用指南"
                settings.allowFileAccess = false
                settings.allowContentAccess = false
                settings.javaScriptEnabled = false
                webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                        request.url.toString().substringBefore('#') != GUIDE_URL

                    override fun onPageFinished(view: WebView, url: String) {
                        if (restored || url != GUIDE_URL) return
                        view.postVisualStateCallback(0, object : WebView.VisualStateCallback() {
                            override fun onComplete(requestId: Long) {
                                if (restored) return
                                restored = true
                                view.scrollTo(0, initialScroll)
                                view.setOnScrollChangeListener { _, _, y, _, _ -> scrollY = y }
                            }
                        })
                    }
                }
                loadUrl(GUIDE_URL)
            }
        },
        onRelease = {
            it.setOnScrollChangeListener(null)
            it.destroy()
        },
    )
}
