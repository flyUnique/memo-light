import BackupCore
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PhotoFileFormat: String {
    case jpeg = "jpg"
    case heic
    case png

    static func identify(_ file: URL) throws -> Self {
        guard let image = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetCount(image) == 1,
              let type = CGImageSourceGetType(image) as String?,
              CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete else {
            throw BackupError.unsupportedFormat
        }
        switch type {
        case UTType.jpeg.identifier:
            try checkJPEGEnding(file)
            return .jpeg
        case UTType.heic.identifier:
            try checkHEICBoxLengths(file)
            return .heic
        case UTType.png.identifier:
            try checkPNGEnding(file)
            return .png
        default: throw BackupError.unsupportedFormat
        }
    }

    private static func checkJPEGEnding(_ file: URL) throws {
        // ImageIO can report a complete JPEG after reading its header. Only an EOI
        // in the main codestream counts; APP segments may contain entire thumbnails.
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var buffer = Data()
        var sawScan = false
        while let chunk = try handle.readBlock(upToCount: photoChunkSize), !chunk.isEmpty {
            try Task.checkCancellation()
            if buffer.isEmpty {
                buffer = chunk
            } else {
                buffer.append(chunk)
            }
            var cursor = buffer.startIndex
            markers: while cursor < buffer.endIndex {
                guard let start = jpegMarker(in: buffer, from: cursor) else {
                    cursor = buffer.endIndex
                    break
                }
                cursor = start
                guard start + 1 < buffer.endIndex else { break }
                let code = buffer[start + 1]
                switch code {
                case 0xd9:
                    guard sawScan else { throw BackupError.unsupportedFormat }
                    return
                case 0xff: cursor += 1 // Fill before a marker.
                case 0x00, 0x01, 0xd0...0xd8: cursor += 2 // Stuffed byte or standalone marker.
                default:
                    guard start + 3 < buffer.endIndex else { break markers }
                    let length = Int(buffer[start + 2]) * 256 + Int(buffer[start + 3])
                    guard length >= 2 else { throw BackupError.unsupportedFormat }
                    let end = start + 2 + length
                    guard end <= buffer.endIndex else { break markers }
                    if code == 0xda { sawScan = true }
                    cursor = end
                }
            }
            // A partial segment spans at most its 16-bit length plus the marker.
            buffer = Data(buffer[cursor...])
        }
        throw BackupError.unsupportedFormat
    }

    // Entropy-coded data contains many escaped 0xff bytes. Search each span as raw
    // bytes and keep marker offsets in the original Data for the bounds-checked parser.
    private static func jpegMarker(in bytes: Data, from cursor: Int) -> Int? {
        bytes.withUnsafeBytes { raw -> Int? in
            guard let base = raw.baseAddress,
                  let match = memchr(base + (cursor - bytes.startIndex), 0xff, bytes.endIndex - cursor) else {
                return nil
            }
            return bytes.startIndex + base.distance(to: match)
        }
    }

    private static func checkPNGEnding(_ file: URL) throws {
        // ImageIO may report a complete image after reading only part of the PNG.
        let endMarker = Data([0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82])
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        guard length >= endMarker.count else { throw BackupError.unsupportedFormat }
        try handle.seek(toOffset: length - UInt64(endMarker.count))
        guard try handle.read(upToCount: endMarker.count) == endMarker else { throw BackupError.unsupportedFormat }
    }

    private static func checkHEICBoxLengths(_ file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        var offset: UInt64 = 0
        while offset < length {
            try Task.checkCancellation()
            try handle.seek(toOffset: offset)
            guard let header = try handle.readBlock(upToCount: 8), header.count == 8 else {
                throw BackupError.unsupportedFormat
            }
            var size = header.prefix(4).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            var headerLength: UInt64 = 8
            // ISO BMFF boxes can extend to EOF or carry an explicit 64-bit size.
            if size == 0 { return }
            if size == 1 {
                guard let extended = try handle.readBlock(upToCount: 8), extended.count == 8 else {
                    throw BackupError.unsupportedFormat
                }
                size = extended.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                headerLength = 16
            }
            guard size >= headerLength, size <= length - offset else { throw BackupError.unsupportedFormat }
            offset += size
        }
    }
}
