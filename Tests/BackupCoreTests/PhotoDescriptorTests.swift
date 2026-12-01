import BackupCore
import Testing

struct PhotoDescriptorTests {
    private let digest = String(repeating: "0123456789abcdef", count: 4)

    @Test
    func digestRequiresExactLengthAndLowercaseHex() {
        #expect(PhotoDescriptor.isDigest(digest))
        #expect(!PhotoDescriptor.isDigest(String(digest.dropLast())))
        #expect(!PhotoDescriptor.isDigest(digest + "0"))
        #expect(!PhotoDescriptor.isDigest(digest.uppercased()))
        #expect(!PhotoDescriptor.isDigest(digest.dropLast() + "g"))
    }

    @Test
    func descriptorChecksPositiveSizeAndDisplayNameUTF8Boundaries() {
        let boundary = String(repeating: "照", count: 341) + "a"
        #expect(PhotoDescriptor(digest: digest, byteCount: 1, displayName: boundary).isValid)
        #expect(!PhotoDescriptor(digest: digest, byteCount: 1, displayName: boundary + "b").isValid)
        #expect(!PhotoDescriptor(digest: digest, byteCount: 0, displayName: "image").isValid)
        #expect(!PhotoDescriptor(digest: digest, byteCount: -1, displayName: "image").isValid)
        #expect(!PhotoDescriptor(digest: digest, byteCount: 1, displayName: "").isValid)
        #expect(!PhotoDescriptor(digest: "invalid", byteCount: 1, displayName: "image").isValid)
    }
}
