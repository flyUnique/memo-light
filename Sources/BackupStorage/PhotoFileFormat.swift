import BackupCore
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
        case UTType.jpeg.identifier: return .jpeg
        case UTType.heic.identifier: return .heic
        case UTType.png.identifier:
            try checkPNGEnding(file)
            return .png
        default: throw BackupError.unsupportedFormat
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
}
