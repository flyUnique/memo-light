package com.memolight.desktop.pairing

import com.memolight.protocol.LanLink
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import com.memolight.protocol.WebUpgrade
import java.io.BufferedInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Base64
import javax.net.ssl.SSLSocket

private const val HEADER_LIMIT = 8192
private const val WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

internal class WebAddress(val ip: Inet4Address, prefix: Int) {
    init {
        require(prefix in 1..32 && (ip.isSiteLocalAddress || ip.isLoopbackAddress))
    }

    private val mask = -1 shl (32 - prefix)
    private val network = ByteBuffer.wrap(ip.address).int and mask

    fun contains(peer: InetAddress): Boolean = peer is Inet4Address &&
        (if (ip.isLoopbackAddress) peer.isLoopbackAddress else peer.isSiteLocalAddress) &&
        ByteBuffer.wrap(peer.address).int and mask == network
}

private val tunnel = Regex(
    "vpn|tailscale|wireguard|wintun|hyper-v|virtual|vmware|docker|zerotier|hamachi|^(utun|tun|tap|wg|br-|veth|virbr|vbox|bridge)",
    RegexOption.IGNORE_CASE,
)

private fun NetworkInterface.isLanAdapter(): Boolean =
    isUp && !isVirtual && !isLoopback && !isPointToPoint && hardwareAddress != null &&
        !tunnel.containsMatchIn(name) && !tunnel.containsMatchIn(displayName.orEmpty())

private val otherTransport = Regex("bluetooth|cellular|mobile broadband|wwan|^(ww|rmnet|pdp_ip)", RegexOption.IGNORE_CASE)
private val lanName = Regex("eth[0-9]+|en[0-9opsx][a-z0-9]*|wl[a-z0-9]+|(?:ethernet|wi-fi)(?: [0-9]+)?", RegexOption.IGNORE_CASE)
private val lanDescription = Regex("ethernet|wi-fi|wireless lan|802[.]11", RegexOption.IGNORE_CASE)

internal fun supportsLanHint(name: String, display: String): Boolean =
    !tunnel.containsMatchIn(name) && !tunnel.containsMatchIn(display) &&
        !otherTransport.containsMatchIn(name) && !otherTransport.containsMatchIn(display) &&
        (lanName.matches(name) || lanDescription.containsMatchIn(display))

internal fun localLanLink(): LanLink? {
    try {
        // Ask the OS to select its default IPv4 source without sending any datagrams (TEST-NET-1).
        val source = DatagramSocket().use { socket ->
            socket.connect(InetAddress.getByAddress(byteArrayOf(192.toByte(), 0, 2, 1)), 9)
            socket.localAddress
        }
        val adapter = NetworkInterface.getByInetAddress(source) ?: return null
        if (!adapter.isLanAdapter() || !supportsLanHint(adapter.name, adapter.displayName.orEmpty())) return null
        val entry = adapter.interfaceAddresses.firstOrNull { it.address == source } ?: return null
        return LanLink.from(source, entry.networkPrefixLength.toInt())
    } catch (_: IOException) {
        return null
    } catch (_: SecurityException) {
        return null
    }
}

internal fun localWebAddress(): WebAddress {
    val interfaces = NetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
    for (adapter in interfaces) {
        try {
            if (!adapter.isLanAdapter()) continue
            for (entry in adapter.interfaceAddresses) {
                val ip = entry.address as? Inet4Address ?: continue
                val prefix = entry.networkPrefixLength.toInt()
                if (ip.isSiteLocalAddress && prefix in 1..31) return WebAddress(ip, prefix)
            }
        } catch (_: IOException) {
            // An adapter can be removed during enumeration.
        }
    }
    throw PairingException(PairingFailure.NETWORK)
}

/** Exactly one bundled page and one same-origin WebSocket upgrade. No access to the filesystem. */
internal class DesktopWeb(private val address: WebAddress) : WebUpgrade {
    override fun handle(socket: SSLSocket): Pair<InputStream, OutputStream>? {
        if (!address.contains(socket.inetAddress)) throw IOException("Not a local peer")
        val input = BufferedInputStream(socket.inputStream, HEADER_LIMIT)
        val output = socket.outputStream
        val authority = "${address.ip.hostAddress}:${socket.localPort}"
        val lines = readHeader(input).split("\r\n")
        val fields = mutableMapOf<String, String>()
        for (line in lines.drop(1)) {
            val name = line.substringBefore(':').lowercase()
            if (':' !in line || !headerName.matches(name) || fields.put(name, line.substringAfter(':').trim()) != null) {
                return reject(output)
            }
        }
        if (fields["host"] != authority || "transfer-encoding" in fields ||
            fields["content-length"]?.let { it != "0" } == true) return reject(output)
        when (lines.first()) {
            "GET / HTTP/1.1" -> {
                output.write(("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: text/html; charset=utf-8\r\n" +
                    "Content-Length: ${page.size}\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n" +
                    "X-Content-Type-Options: nosniff\r\nContent-Security-Policy: default-src 'none'; " +
                    "script-src 'sha256-$scriptHash'; style-src 'unsafe-inline'; img-src blob:; worker-src blob:; " +
                    "connect-src 'self' wss://$authority; base-uri 'none'; frame-ancestors 'none'; form-action 'none'\r\n\r\n")
                    .encodeToByteArray())
                output.write(page)
                output.flush()
                return null
            }
            "GET /session HTTP/1.1" -> Unit
            else -> return reject(output)
        }
        val key = fields["sec-websocket-key"] ?: return reject(output)
        if (fields["origin"] != "https://$authority" || fields["sec-websocket-version"] != "13" ||
            !fields["upgrade"].equals("websocket", ignoreCase = true) ||
            fields["connection"]?.split(',')?.none { it.trim().equals("upgrade", ignoreCase = true) } != false ||
            !validKey(key)) return reject(output)

        val accept = hash("SHA-1", key + WS_GUID)
        output.write(("HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" +
            "Sec-WebSocket-Accept: $accept\r\n\r\n").encodeToByteArray())
        output.flush()
        val writer = WebSocketOutput(output.buffered())
        val reader = WebSocketInput(input, writer) { socket.soTimeout = 30_000 }
        return reader to writer
    }

    private fun readHeader(input: InputStream): String {
        val header = ByteArray(HEADER_LIMIT)
        var suffix = 0
        for (i in header.indices) {
            val next = input.read()
            if (next !in 32..126 && next != 9 && next != 10 && next != 13) break
            header[i] = next.toByte()
            suffix = (suffix shl 8) or next
            if (suffix == 0x0d0a0d0a) return header.decodeToString(0, i - 3)
        }
        throw IOException("Invalid HTTP request")
    }

    private fun validKey(key: String): Boolean = try {
        val bytes = Base64.getDecoder().decode(key)
        bytes.size == 16 && Base64.getEncoder().encodeToString(bytes) == key
    } catch (_: IllegalArgumentException) {
        false
    }

    private fun reject(output: OutputStream): Nothing? {
        output.write("HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".encodeToByteArray())
        output.flush()
        return null
    }

    private companion object {
        val headerName = Regex("[a-z0-9-]+")
        // Only these immutable application resources are shared. Each invitation has a separate origin.
        val page by lazy {
            checkNotNull(DesktopWeb::class.java.getResourceAsStream("/Web/index.html")).use { it.readBytes() }
        }
        val scriptHash by lazy {
            val script = page.decodeToString().replace("\r\n", "\n").substringAfter("<script>").substringBefore("</script>")
            hash("SHA-256", script)
        }

        fun hash(algorithm: String, text: String): String =
            Base64.getEncoder().encodeToString(MessageDigest.getInstance(algorithm).digest(text.encodeToByteArray()))
    }
}
