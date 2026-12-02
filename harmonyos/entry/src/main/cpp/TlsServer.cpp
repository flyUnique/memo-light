#include "TlsServer.h"

#include <algorithm>
#include <stdexcept>

#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>

namespace memolight {
namespace {

constexpr std::size_t kTlsPlaintextRecord = 16 * 1024;
using BioPtr = std::unique_ptr<BIO, decltype(&BIO_free)>;
using ContextPtr = std::unique_ptr<SSL_CTX, decltype(&SSL_CTX_free)>;
using Fingerprint = std::array<unsigned char, 32>;

BioPtr PemInput(std::string_view pem)
{
    if (pem.empty() || pem.size() > TlsServer::kMaxPemBytes) {
        throw std::runtime_error("Invalid TLS identity");
    }
    BioPtr input(BIO_new_mem_buf(pem.data(), static_cast<int>(pem.size())), BIO_free);
    if (!input) {
        throw std::runtime_error("Unable to prepare TLS identity");
    }
    return input;
}

ContextPtr MakeContext(const SSL_METHOD* method)
{
    ContextPtr context(SSL_CTX_new(method), SSL_CTX_free);
    if (!context || SSL_CTX_set_min_proto_version(context.get(), TLS1_3_VERSION) != 1 ||
        SSL_CTX_set_max_proto_version(context.get(), TLS1_3_VERSION) != 1 ||
        SSL_CTX_set_max_early_data(context.get(), 0) != 1) {
        ERR_clear_error();
        throw std::runtime_error("Unable to configure TLS 1.3");
    }
    return context;
}

ContextPtr MakeServerContext(std::string_view certificatePem, std::string_view privateKeyPem)
{
    ERR_clear_error();
    const auto certInput = PemInput(certificatePem);
    const auto keyInput = PemInput(privateKeyPem);
    std::unique_ptr<X509, decltype(&X509_free)> cert(
        PEM_read_bio_X509(certInput.get(), nullptr, nullptr, nullptr), X509_free);
    // The installation key is unencrypted. Reject an encrypted PEM without invoking a password prompt.
    std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> key(
        PEM_read_bio_PrivateKey(keyInput.get(), nullptr,
            [](char*, int, int, void*) { return 0; }, nullptr), EVP_PKEY_free);
    auto context = MakeContext(TLS_server_method());
    if (!cert || !key || SSL_CTX_use_certificate(context.get(), cert.get()) != 1 ||
        SSL_CTX_use_PrivateKey(context.get(), key.get()) != 1 || SSL_CTX_check_private_key(context.get()) != 1) {
        ERR_clear_error();
        throw std::runtime_error("Invalid TLS identity");
    }
    if (SSL_CTX_set_num_tickets(context.get(), 0) != 1) {
        ERR_clear_error();
        throw std::runtime_error("Unable to configure TLS 1.3");
    }
    return context;
}

Fingerprint DecodeFingerprint(std::string_view encoded)
{
    if (encoded.size() != TlsServer::kEncodedFingerprintBytes || encoded.back() != '=') {
        throw std::runtime_error("Invalid certificate fingerprint");
    }
    std::array<unsigned char, 33> decoded{};
    const int size = EVP_DecodeBlock(decoded.data(), reinterpret_cast<const unsigned char*>(encoded.data()),
        static_cast<int>(encoded.size()));
    if (size != static_cast<int>(decoded.size())) {
        throw std::runtime_error("Invalid certificate fingerprint");
    }
    Fingerprint fingerprint{};
    std::copy_n(decoded.begin(), fingerprint.size(), fingerprint.begin());
    // Round trip rejects nonzero padding bits, whitespace, and alternate alphabets.
    std::array<unsigned char, TlsServer::kEncodedFingerprintBytes + 1> canonical{};
    if (EVP_EncodeBlock(canonical.data(), fingerprint.data(), static_cast<int>(fingerprint.size())) !=
        static_cast<int>(encoded.size()) ||
        encoded != std::string_view(reinterpret_cast<const char*>(canonical.data()), encoded.size())) {
        throw std::runtime_error("Invalid certificate fingerprint");
    }
    return fingerprint;
}

int VerifyPinnedLeaf(X509_STORE_CTX* store, void* opaque)
{
    const auto& expected = *static_cast<const Fingerprint*>(opaque);
    auto* leaf = X509_STORE_CTX_get0_cert(store);
    Fingerprint actual{};
    unsigned int length = 0;
    const bool verified = leaf && X509_digest(leaf, EVP_sha256(), actual.data(), &length) == 1 &&
        length == expected.size() && CRYPTO_memcmp(actual.data(), expected.data(), expected.size()) == 0;
    X509_STORE_CTX_set_error(store, verified ? X509_V_OK : X509_V_ERR_APPLICATION_VERIFICATION);
    return verified ? 1 : 0;
}

} // namespace

TlsServer::TlsServer(std::string_view certificatePem, std::string_view privateKeyPem)
{
    const auto context = MakeServerContext(certificatePem, privateKeyPem);
    Open(context.get());
    SSL_set_accept_state(tls_.get());
}

TlsServer::TlsServer(std::string_view expectedFingerprint) : fingerprint_(DecodeFingerprint(expectedFingerprint))
{
    ERR_clear_error();
    const auto context = MakeContext(TLS_client_method());
    // The invitation leaf pin is the trust anchor for this socket. TLS still verifies proof of key ownership.
    SSL_CTX_set_verify(context.get(), SSL_VERIFY_PEER, nullptr);
    SSL_CTX_set_cert_verify_callback(context.get(), VerifyPinnedLeaf, &fingerprint_);
    Open(context.get());
    SSL_set_connect_state(tls_.get());
}

void TlsServer::Open(SSL_CTX* context)
{
    tls_.reset(SSL_new(context));
    if (!tls_) {
        throw std::runtime_error("Unable to open TLS server");
    }

    BIO* tlsBio = nullptr;
    BIO* transportBio = nullptr;
    const int status = BIO_new_bio_pair(&tlsBio, kMaxBufferedBytes, &transportBio, kMaxBufferedBytes);
    BioPtr tlsSide(tlsBio, BIO_free);
    transport_.reset(transportBio);
    if (status != 1) {
        throw std::runtime_error("Unable to open TLS buffers");
    }
    // SSL takes ownership of the shared read and write BIO. The transport owns its other half.
    auto* attached = tlsSide.release();
    SSL_set_bio(tls_.get(), attached, attached);
    SSL_set_mode(tls_.get(), SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
}

bool TlsServer::Handshake()
{
    if (IsClosed()) {
        return false;
    }
    if (SSL_is_init_finished(tls_.get())) {
        return true;
    }
    ERR_clear_error();
    return FinishedIo(SSL_do_handshake(tls_.get()));
}

void TlsServer::Feed(const unsigned char* data, std::size_t size)
{
    if (IsClosed()) {
        throw std::runtime_error("TLS connection is closed");
    }
    if (size == 0) {
        return;
    }
    if (size > kMaxChunkBytes || !data) {
        throw std::runtime_error("Invalid TLS ciphertext size");
    }
    if (size > BIO_ctrl_get_write_guarantee(transport_.get()) ||
        BIO_write(transport_.get(), data, static_cast<int>(size)) != static_cast<int>(size)) {
        Fail("TLS input exceeded its buffer");
    }
}

std::vector<unsigned char> TlsServer::Read()
{
    if (IsClosed()) {
        return {};
    }
    if (!SSL_is_init_finished(tls_.get())) {
        throw std::runtime_error("TLS handshake is incomplete");
    }
    std::vector<unsigned char> bytes(kTlsPlaintextRecord);
    std::size_t count = 0;
    ERR_clear_error();
    if (!FinishedIo(SSL_read_ex(tls_.get(), bytes.data(), bytes.size(), &count))) {
        return {};
    }
    bytes.resize(count);
    return bytes;
}

std::size_t TlsServer::Write(const unsigned char* data, std::size_t size)
{
    if (IsClosed() || !SSL_is_init_finished(tls_.get())) {
        throw std::runtime_error("TLS connection is not open");
    }
    if (size == 0) {
        return 0;
    }
    if (size > kMaxChunkBytes || !data) {
        throw std::runtime_error("Invalid TLS plaintext size");
    }
    std::size_t count = 0;
    ERR_clear_error();
    return FinishedIo(SSL_write_ex(tls_.get(), data, size, &count)) ? count : 0;
}

std::vector<unsigned char> TlsServer::TakeOutput()
{
    if (!transport_) {
        return {};
    }
    const auto pending = std::min(BIO_ctrl_pending(transport_.get()), kMaxChunkBytes);
    if (pending == 0) {
        return {};
    }
    std::vector<unsigned char> bytes(pending);
    const int count = BIO_read(transport_.get(), bytes.data(), static_cast<int>(bytes.size()));
    if (count <= 0) {
        Fail("Unable to drain TLS output");
    }
    bytes.resize(static_cast<std::size_t>(count));
    return bytes;
}

bool TlsServer::IsClosed() const noexcept
{
    return !tls_ || peerClosed_;
}

void TlsServer::Close() noexcept
{
    tls_.reset();
    transport_.reset();
}

bool TlsServer::FinishedIo(int result)
{
    if (result == 1) {
        return true;
    }
    switch (SSL_get_error(tls_.get(), result)) {
        case SSL_ERROR_WANT_READ:
        case SSL_ERROR_WANT_WRITE:
            return false;
        case SSL_ERROR_ZERO_RETURN:
            peerClosed_ = true;
            return false;
        default:
            Fail("TLS 1.3 connection failed");
    }
}

[[noreturn]] void TlsServer::Fail(const char* message)
{
    Close();
    ERR_clear_error();
    throw std::runtime_error(message);
}

} // namespace memolight
