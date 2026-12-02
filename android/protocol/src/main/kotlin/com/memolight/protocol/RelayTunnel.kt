package com.memolight.protocol

import java.io.Closeable
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.UUID
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

internal const val PAIRING_TIMEOUT_MS = 15_000

/** A single connection owns all its sockets, including sockets still connecting. */
internal class ConnectionResources : Closeable {
    private val sockets = mutableListOf<Closeable>()
    private var closed = false

    fun <T : Closeable> own(socket: T): T = synchronized(sockets) {
        if (closed) {
            socket.close()
            throw IOException("Connection closed")
        }
        sockets.add(socket)
        socket
    }

    override fun close() {
        val closing = synchronized(sockets) {
            if (closed) return
            closed = true
            sockets.toList().also { sockets.clear() }
        }
        for (socket in closing) {
            try { socket.close() } catch (_: IOException) { /* The active operation reports the failure. */ }
        }
    }
}

/** Bridges only device TLS records. The outer connection validates the relay's platform trust chain and hostname. */
internal object RelayTunnel {
    fun open(
        invitation: LanInvitation,
        route: Destination.Relay,
        factory: SSLSocketFactory,
        resources: ConnectionResources,
    ): Socket {
        val remote = resources.connect(InetSocketAddress(route.host, route.port))
        val tls = resources.own(factory.createSocket(remote, route.host, route.port, true) as SSLSocket)
        tls.soTimeout = PAIRING_TIMEOUT_MS
        tls.sslParameters = tls.sslParameters.apply {
            endpointIdentificationAlgorithm = "HTTPS"
            protocols = tls.supportedProtocols.filter { it == "TLSv1.3" || it == "TLSv1.2" }.toTypedArray()
        }
        tls.startHandshake()
        invitation.checkExpiry()
        join(tls, invitation.id, route.ticket)
        tls.soTimeout = 0

        val loopback = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))
        val peer = resources.own(ServerSocket()).use { listener ->
            listener.bind(InetSocketAddress(loopback, 0))
            val client = resources.connect(InetSocketAddress(loopback, listener.localPort))
            val bridge = resources.own(acceptPeer(listener, client))
            pump(bridge, tls, resources)
            pump(tls, bridge, resources)
            client
        }
        return peer
    }

    private fun join(socket: SSLSocket, room: UUID, ticket: ByteArray) {
        val hex = ticket.joinToString("") { "%02x".format(it.toInt() and 0xff) }
        socket.outputStream.write("MLR1 JOIN $room $hex\n".encodeToByteArray())
        socket.outputStream.flush()
        when (socket.inputStream.read()) {
            'M'.code -> Unit
            'X'.code -> throw PairingException(PairingFailure.INVALID_CODE)
            else -> throw PairingException(PairingFailure.RELAY)
        }
    }

    private fun acceptPeer(listener: ServerSocket, client: Socket): Socket {
        val end = System.nanoTime() + PAIRING_TIMEOUT_MS * 1_000_000L
        while (true) {
            val remaining = (end - System.nanoTime()) / 1_000_000L
            if (remaining <= 0) throw SocketTimeoutException()
            listener.soTimeout = remaining.toInt()
            val peer = listener.accept()
            if (peer.remoteSocketAddress == client.localSocketAddress) return peer
            peer.close()
        }
    }

    private fun pump(from: Socket, to: Socket, resources: ConnectionResources) {
        Thread({
            try {
                from.inputStream.copyTo(to.outputStream, PHOTO_CHUNK_SIZE)
            } catch (_: IOException) {
                // Closing the other end releases the opposite copy and the device session.
            } finally {
                resources.close()
            }
        }, "Memolight relay").apply {
            isDaemon = true
            start()
        }
    }
}

internal fun ConnectionResources.connect(endpoint: InetSocketAddress): Socket =
    own(Socket(Proxy.NO_PROXY)).apply {
        tcpNoDelay = true
        connect(endpoint, PAIRING_TIMEOUT_MS)
    }
