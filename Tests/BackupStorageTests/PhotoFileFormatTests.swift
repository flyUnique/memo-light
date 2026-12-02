import BackupCore
@testable import BackupStorage
import Foundation
import Testing

struct PhotoFileFormatTests {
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
