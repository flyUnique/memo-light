import BackupCore
@testable import BackupStorage
import Foundation
import Testing

struct PhotoFileFormatTests {
    @Test
    func endMarkerInsideAnAncillaryChunkDoesNotEndThePNG() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let png = RepositoryTests.png
        // Private raNd chunk with the full 12-byte IEND marker as data and its own CRC.
        let chunk = Data([0, 0, 0, 12]) + Data("raNd".utf8) + png.suffix(12) + Data([0x0b, 0xf1, 0xf9, 0x23])
        let original = png.prefix(33) + chunk + png.dropFirst(33)
        try original.write(to: file)
        #expect(try PhotoFileFormat.identify(file) == .png)
    }

    @Test(arguments: [1, 2, 3, 4])
    func jpegSegmentHeaderAtReadBoundary(bytesBeforeBoundary: Int) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }

        let jpeg = RepositoryTests.jpeg
        // Put the next APP marker, its code or its length on opposite sides of a read.
        let padding = Data(repeating: 0, count: photoChunkSize - bytesBeforeBoundary - 6)
        let size = padding.count + 2
        let first = Data([0xff, 0xef, UInt8(size >> 8), UInt8(truncatingIfNeeded: size)]) + padding
        let second = Data([0xff, 0xef, 0, 4, 0xff, 0xd9])
        let original = jpeg.prefix(2) + first + second + jpeg.dropFirst(2)
        try original.write(to: url)
        #expect(try PhotoFileFormat.identify(url) == .jpeg)

        // Neither an EOI inside the APP segment nor a stuffed 0xff in the scan ends the image.
        let truncated = original.dropLast(2) + Data([0xff, 0x00, 0xd9])
        try truncated.write(to: url)
        #expect(throws: BackupError.unsupportedFormat) { try PhotoFileFormat.identify(url) }
    }
}
