import Foundation
import zlib

/// A recognized static PNG must end exactly at the first IEND. Validate the original bytes
/// without trusting ImageIO to read every chunk or using a declared length for allocation.
package func validatePNGIfPresent(at file: URL) throws -> Bool {
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    guard try input.read(upToCount: 8) == Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) else { return false }

    func word(_ data: Data, at index: Int = 0) -> UInt32 {
        data[index..<(index + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
    }
    func read(_ count: Int) throws -> Data {
        guard let data = try autoreleasepool(invoking: { try input.read(upToCount: count) }),
              data.count == count else { throw BackupError.unsupportedFormat }
        return data
    }
    func checksum(_ data: Data, after previous: uLong = 0) -> uLong {
        data.withUnsafeBytes { crc32(previous, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)) }
    }

    var first = true, hasData = false
    while true {
        try Task.checkCancellation()
        let header = try read(8)
        let length = Int(word(header)), type = word(header, at: 4)
        guard length <= 0x7fffffff, first == (type == 0x49484452), // IHDR
              type != 0x6163544c else { throw BackupError.unsupportedFormat } // acTL
        var crc = checksum(header.suffix(4))
        if first {
            guard length == 13 else { throw BackupError.unsupportedFormat }
            let fields = try read(13)
            let depths: [UInt8]
            switch fields[9] {
            case 0: depths = [1, 2, 4, 8, 16]
            case 2, 4, 6: depths = [8, 16]
            case 3: depths = [1, 2, 4, 8]
            default: throw BackupError.unsupportedFormat
            }
            guard (1...0x7fffffff).contains(word(fields)), (1...0x7fffffff).contains(word(fields, at: 4)),
                  depths.contains(fields[8]), fields[10] == 0, fields[11] == 0,
                  fields[12] <= 1 else { throw BackupError.unsupportedFormat }
            crc = checksum(fields, after: crc)
            first = false
        } else {
            if type == 0x49454e44 && (length != 0 || !hasData) { throw BackupError.unsupportedFormat } // IEND
            if type == 0x49444154 && length > 0 { hasData = true } // IDAT
            var remaining = length
            while remaining > 0 {
                try Task.checkCancellation()
                let block = try read(min(remaining, photoChunkSize))
                crc = checksum(block, after: crc)
                remaining -= block.count
            }
        }
        guard try word(read(4)) == crc else { throw BackupError.unsupportedFormat }
        if type == 0x49454e44 {
            guard try input.read(upToCount: 1) == nil else { throw BackupError.unsupportedFormat }
            return true
        }
    }
}
