package com.memolight.protocol

import java.io.Closeable
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.MessageDigest
import java.util.UUID
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory

internal const val PAIRING_TIMEOUT_MS = 15_000
internal val IPV4_LOOPBACK: InetAddress = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))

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
        val tls = openRelay(route, factory, resources)
        invitation.checkExpiry()
        join(tls, invitation.id, route.ticket)
        return bridge(tls, resources)
    }

    fun host(
        room: UUID,
        route: Destination.Relay,
        accessKey: String,
        factory: SSLSocketFactory,
        resources: ConnectionResources,
    ): SSLSocket {
        if (!Regex("[0-9a-fA-F]{64}").matches(accessKey)) throw PairingException(PairingFailure.RELAY)
        val tls = openRelay(route, factory, resources)
        val digest = MessageDigest.getInstance("SHA-256").digest(route.ticket).hex()
        send(tls, "MLR1 HOST $room $digest $accessKey\n")
        if (tls.inputStream.read() != 'R'.code) throw PairingException(PairingFailure.RELAY)
        return tls
    }

    fun accept(tls: SSLSocket, resources: ConnectionResources): Socket {
        tls.soTimeout = 0 // The invitation owner closes this socket on expiry or cancellation.
        if (tls.inputStream.read() != 'M'.code) throw PairingException(PairingFailure.RELAY)
        return bridge(tls, resources)
    }

    private fun openRelay(
        route: Destination.Relay,
        factory: SSLSocketFactory,
        resources: ConnectionResources,
    ): SSLSocket {
        val remote = resources.connect(InetSocketAddress(route.host, route.port))
        val tls = resources.own(factory.createSocket(remote, route.host, route.port, true) as SSLSocket)
        tls.soTimeout = PAIRING_TIMEOUT_MS
        tls.sslParameters = tls.sslParameters.apply {
            endpointIdentificationAlgorithm = "HTTPS"
            protocols = tls.supportedProtocols.filter { it == "TLSv1.3" || it == "TLSv1.2" }.toTypedArray()
        }
        tls.startHandshake()
        return tls
    }

    private fun bridge(tls: SSLSocket, resources: ConnectionResources): Socket {
        tls.soTimeout = 0
        return resources.bridge(tls.inputStream, tls.outputStream)
    }

    private fun join(socket: SSLSocket, room: UUID, ticket: ByteArray) {
        send(socket, "MLR1 JOIN $room ${ticket.hex()}\n")
        when (socket.inputStream.read()) {
            'M'.code -> Unit
            'X'.code -> throw PairingException(PairingFailure.INVALID_CODE)
            else -> throw PairingException(PairingFailure.RELAY)
        }
    }

    private fun send(socket: SSLSocket, request: String) {
        socket.outputStream.write(request.encodeToByteArray())
        socket.outputStream.flush()
    }

    private fun ByteArray.hex(): String = joinToString("") { "%02x".format(it.toInt() and 0xff) }
}

/** Gives platform TLS a loopback socket while sending only its encrypted records to the transport. */
internal fun ConnectionResources.bridge(
    input: InputStream,
    output: OutputStream,
    writeSize: Int = PHOTO_CHUNK_SIZE,
): Socket {
    return own(ServerSocket()).use { listener ->
        listener.bind(InetSocketAddress(IPV4_LOOPBACK, 0))
        val client = connect(InetSocketAddress(IPV4_LOOPBACK, listener.localPort))
        val bridge = own(acceptPeer(listener, client))
        val writeChunk = writeSize.takeIf { it in 1..PHOTO_CHUNK_SIZE } ?: PHOTO_CHUNK_SIZE
        pump(bridge.inputStream, output, writeChunk)
        pump(input, bridge.outputStream, PHOTO_CHUNK_SIZE)
        client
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

private fun ConnectionResources.pump(from: InputStream, to: OutputStream, chunkSize: Int) {
    Thread({
        try {
            from.copyTo(to, chunkSize)
        } catch (_: IOException) {
            // Closing the other end releases the opposite copy and the device session.
        } finally {
            close()
        }
    }, "Memolight transport").apply {
        isDaemon = true
        start()
    }
}

internal fun ConnectionResources.connect(endpoint: InetSocketAddress, source: InetAddress? = null): Socket =
    own(Socket(Proxy.NO_PROXY)).apply {
        tcpNoDelay = true
        if (source != null) bind(InetSocketAddress(source, 0))
        connect(endpoint, PAIRING_TIMEOUT_MS)
    }
