#ifndef MEMOLIGHT_TLS_SERVER_H
#define MEMOLIGHT_TLS_SERVER_H

#include <array>
#include <cstddef>
#include <memory>
#include <string_view>
#include <vector>

#include <openssl/bio.h>
#include <openssl/ssl.h>

namespace memolight {

class TlsServer final {
public:
    static constexpr std::size_t kMaxChunkBytes = 64 * 1024;
    static constexpr std::size_t kMaxBufferedBytes = 256 * 1024;
    static constexpr std::size_t kMaxPemBytes = 16 * 1024;
    static constexpr std::size_t kEncodedFingerprintBytes = 44;

    TlsServer(std::string_view certificatePem, std::string_view privateKeyPem);
    explicit TlsServer(std::string_view expectedFingerprint);
    TlsServer(TlsServer&&) = delete;
    TlsServer& operator=(TlsServer&&) = delete;

    bool Handshake();
    void Feed(const unsigned char* data, std::size_t size);
    std::vector<unsigned char> Read();
    std::size_t Write(const unsigned char* data, std::size_t size);
    std::vector<unsigned char> TakeOutput();
    bool IsClosed() const noexcept;
    void Close() noexcept;

private:
    void Open(SSL_CTX* context);
    bool FinishedIo(int result);
    [[noreturn]] void Fail(const char* message);

    std::unique_ptr<SSL, decltype(&SSL_free)> tls_{nullptr, SSL_free};
    std::unique_ptr<BIO, decltype(&BIO_free)> transport_{nullptr, BIO_free};
    std::array<unsigned char, 32> fingerprint_{};
    bool peerClosed_ = false;
};

} // namespace memolight

#endif
