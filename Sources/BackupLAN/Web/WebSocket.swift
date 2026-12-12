import BackupCore
import Foundation

extension LANWire {
    // Each binary message from the page carries one complete v3 frame. A native send can batch frames.
    static func webPacket(_ payload: Data, opcode: UInt8 = 2) -> Data {
        var packet = Data(capacity: payload.count + 10)
        packet.append(0x80 | opcode)
        if payload.count < 126 {
            packet.append(UInt8(payload.count))
        } else if payload.count <= UInt16.max {
            packet.append(126)
            withUnsafeBytes(of: UInt16(payload.count).bigEndian) { packet.append(contentsOf: $0) }
        } else {
            packet.append(127)
            withUnsafeBytes(of: UInt64(payload.count).bigEndian) { packet.append(contentsOf: $0) }
        }
        packet.append(payload)
        return packet
    }

    func receiveWebMessage(headerTimeout: Duration?) async throws -> Data {
        // Keep idle sessions alive. Bound the entire message once a peer starts sending a frame.
        if let headerTimeout {
            return try await before(headerTimeout) {
                while true {
                    let first = try await self.readNetwork(minimum: 1, maximum: 2)
                    if let message = try await self.readWebFragments(first: first) { return message }
                }
            }
        }
        while true {
            let first = try await readNetwork(minimum: 1, maximum: 2)
            if let message = try await before(Self.timeout, operation: { try await self.readWebFragments(first: first) }) {
                return message
            }
        }
    }

    private func readWebFragments(first: Data) async throws -> Data? {
        var message = Data()
        var prefix = first
        var fragments = 0
        while true {
            let header = prefix[prefix.startIndex]
            let final = header & 0x80 != 0
            let opcode = header & 0x0f
            let size = prefix.count == 2 ? prefix[prefix.startIndex + 1] : try await readExactly(1)[0]
            guard header & 0x70 == 0, size & 0x80 != 0 else { throw LANError.invalidMessage }
            let control = opcode >= 8
            if control {
                guard final, size & 0x7f <= 125 else { throw LANError.invalidMessage }
            } else {
                guard opcode == (fragments == 0 ? 2 : 0), fragments < 128 else { throw LANError.invalidMessage }
                fragments += 1
            }
            var length = UInt64(size & 0x7f)
            if length >= 126 {
                let width = length == 126 ? 2 : 8
                length = try await readExactly(width).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                guard length >= (width == 2 ? 126 : 65536) else { throw LANError.invalidMessage }
            }
            guard control || length <= UInt64(photoChunkSize + 5 - message.count) else { throw LANError.invalidMessage }
            // Read the mask and the bounded body together after validating the declared length.
            var payload = try await readExactly(4 + Int(length))
            Self.unmask(&payload)
            switch opcode {
            case 0, 2:
                if fragments == 1 && final { return payload }
                message.append(payload)
                if final { return message }
            case 8:
                guard payload.count != 1 else { throw LANError.invalidMessage }
                try? await sendRaw(Self.webPacket(Data(), opcode: 8))
                throw BackupError.disconnected
            case 9: try await sendRaw(Self.webPacket(payload, opcode: 10))
            case 10: break
            default: throw LANError.invalidMessage
            }
            if fragments == 0 { return nil }
            prefix = try await readExactly(2)
        }
    }

    /// The first four bytes hold the repeating mask. The payload can start at any alignment.
    static func unmask(_ packet: inout Data) {
        packet.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            let key = UInt64(bytes.loadUnaligned(as: UInt32.self))
            let repeated = key | (key << 32)
            var offset = 4
            while offset + 8 <= bytes.count {
                let word = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                bytes.storeBytes(of: word ^ repeated, toByteOffset: offset, as: UInt64.self)
                offset += 8
            }
            for index in offset..<bytes.count { bytes[index] ^= bytes[index & 3] }
        }
        packet.removeFirst(4)
    }
}
