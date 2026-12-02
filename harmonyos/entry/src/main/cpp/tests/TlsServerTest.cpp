#include "../TlsServer.h"

#include <algorithm>
#include <array>
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <cassert>
#include <string>

#include <openssl/pem.h>

using memolight::TlsServer;

namespace {

struct Identity {
    std::string certPem;
    std::string keyPem;
};

std::string PemContents(BIO* output)
{
    char* bytes = nullptr;
    auto size = BIO_get_mem_data(output, &bytes);
    assert(size > 0);
    return {bytes, static_cast<std::size_t>(size)};
}

Identity MakeIdentity()
{
    std::unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> key(EVP_EC_gen("prime256v1"), EVP_PKEY_free);
    std::unique_ptr<X509, decltype(&X509_free)> cert(X509_new(), X509_free);
    assert(key && cert);
    assert(X509_set_version(cert.get(), 2) == 1);
    assert(ASN1_INTEGER_set(X509_get_serialNumber(cert.get()), 1) == 1);
    assert(X509_gmtime_adj(X509_getm_notBefore(cert.get()), -60));
    assert(X509_gmtime_adj(X509_getm_notAfter(cert.get()), 3600));
    assert(X509_set_pubkey(cert.get(), key.get()) == 1);
    auto name = std::unique_ptr<X509_NAME, decltype(&X509_NAME_free)>(X509_NAME_new(), X509_NAME_free);
    assert(name && X509_NAME_add_entry_by_txt(name.get(), "CN", MBSTRING_ASC,
        reinterpret_cast<const unsigned char*>("Memolight test"), -1, -1, 0) == 1);
    assert(X509_set_subject_name(cert.get(), name.get()) == 1);
    assert(X509_set_issuer_name(cert.get(), name.get()) == 1);
    assert(X509_sign(cert.get(), key.get(), EVP_sha256()) > 0);

    std::unique_ptr<BIO, decltype(&BIO_free)> certPem(BIO_new(BIO_s_mem()), BIO_free);
    std::unique_ptr<BIO, decltype(&BIO_free)> keyPem(BIO_new(BIO_s_mem()), BIO_free);
    assert(certPem && keyPem);
    assert(PEM_write_bio_X509(certPem.get(), cert.get()) == 1);
    assert(PEM_write_bio_PrivateKey(keyPem.get(), key.get(), nullptr, nullptr, 0, nullptr, nullptr) == 1);
    return {PemContents(certPem.get()), PemContents(keyPem.get())};
}

void FeedServer(BIO* clientOutput, TlsServer& server)
{
    std::array<unsigned char, 331> fragment{};
    while (BIO_ctrl_pending(clientOutput) > 0) {
        auto read = BIO_read(clientOutput, fragment.data(), fragment.size());
        assert(read > 0);
        server.Feed(fragment.data(), static_cast<std::size_t>(read));
    }
}

void FeedClient(TlsServer& server, BIO* clientInput)
{
    for (auto bytes = server.TakeOutput(); !bytes.empty(); bytes = server.TakeOutput()) {
        assert(bytes.size() <= TlsServer::kMaxChunkBytes);
        for (std::size_t offset = 0; offset < bytes.size();) {
            const auto count = std::min<std::size_t>(bytes.size() - offset, 127);
            assert(BIO_write(clientInput, bytes.data() + offset, static_cast<int>(count)) == static_cast<int>(count));
            offset += count;
        }
    }
}

template <typename Operation>
void ExpectFailure(Operation operation)
{
    bool threw = false;
    try {
        operation();
    } catch (const std::exception&) {
        threw = true;
    }
    assert(threw);
}

std::string Fingerprint(const Identity& identity)
{
    std::unique_ptr<BIO, decltype(&BIO_free)> input(
        BIO_new_mem_buf(identity.certPem.data(), static_cast<int>(identity.certPem.size())), BIO_free);
    std::unique_ptr<X509, decltype(&X509_free)> leaf(PEM_read_bio_X509(input.get(), nullptr, nullptr, nullptr), X509_free);
    std::array<unsigned char, 32> digest{};
    unsigned int size = 0;
    assert(leaf && X509_digest(leaf.get(), EVP_sha256(), digest.data(), &size) == 1 && size == digest.size());
    std::array<unsigned char, 45> encoded{};
    const int length = EVP_EncodeBlock(encoded.data(), digest.data(), static_cast<int>(digest.size()));
    assert(length == 44);
    return {reinterpret_cast<const char*>(encoded.data()), static_cast<std::size_t>(length)};
}

void Transfer(TlsServer& source, TlsServer& destination)
{
    for (auto bytes = source.TakeOutput(); !bytes.empty(); bytes = source.TakeOutput()) {
        destination.Feed(bytes.data(), bytes.size());
    }
}

bool Handshake(TlsServer& client, TlsServer& server)
{
    for (int turn = 0; turn < 20; ++turn) {
        const bool clientReady = client.Handshake();
        Transfer(client, server);
        const bool serverReady = server.Handshake();
        Transfer(server, client);
        if (clientReady && serverReady) {
            return true;
        }
    }
    return false;
}

} // namespace

int main()
{
    const auto identity = MakeIdentity();
    TlsServer server(identity.certPem, identity.keyPem);
    const auto wrong = MakeIdentity();
    ExpectFailure([&] { TlsServer invalid(identity.certPem, wrong.keyPem); });

    auto ctx = std::unique_ptr<SSL_CTX, decltype(&SSL_CTX_free)>(SSL_CTX_new(TLS_client_method()), SSL_CTX_free);
    assert(ctx && SSL_CTX_set_min_proto_version(ctx.get(), TLS1_3_VERSION) == 1);
    auto client = std::unique_ptr<SSL, decltype(&SSL_free)>(SSL_new(ctx.get()), SSL_free);
    auto* clientInput = BIO_new(BIO_s_mem());
    auto* clientOutput = BIO_new(BIO_s_mem());
    assert(client && clientInput && clientOutput);
    SSL_set_bio(client.get(), clientInput, clientOutput);
    SSL_set_connect_state(client.get());

    bool serverReady = false;
    for (int turn = 0; turn < 20 && (!SSL_is_init_finished(client.get()) || !serverReady); ++turn) {
        if (!SSL_is_init_finished(client.get())) {
            const int result = SSL_do_handshake(client.get());
            assert(result == 1 || SSL_get_error(client.get(), result) == SSL_ERROR_WANT_READ);
        }
        FeedServer(clientOutput, server);
        serverReady = server.Handshake();
        FeedClient(server, clientInput);
    }
    assert(serverReady && SSL_is_init_finished(client.get()));
    assert(SSL_version(client.get()) == TLS1_3_VERSION);

    const std::vector<unsigned char> plaintext(TlsServer::kMaxChunkBytes, 0xad);
    std::size_t clientSent = 0;
    assert(SSL_write_ex(client.get(), plaintext.data(), plaintext.size(), &clientSent) == 1);
    assert(clientSent == plaintext.size());
    FeedServer(clientOutput, server);
    std::vector<unsigned char> received;
    for (auto bytes = server.Read(); !bytes.empty(); bytes = server.Read()) {
        received.insert(received.end(), bytes.begin(), bytes.end());
    }
    assert(received == plaintext);

    std::size_t offset = 0;
    while (offset < plaintext.size()) {
        const auto written = server.Write(plaintext.data() + offset, plaintext.size() - offset);
        assert(written > 0);
        offset += written;
        FeedClient(server, clientInput);
    }
    std::vector<unsigned char> response(plaintext.size());
    offset = 0;
    while (offset < response.size()) {
        std::size_t count = 0;
        assert(SSL_read_ex(client.get(), response.data() + offset, response.size() - offset, &count) == 1);
        offset += count;
    }
    assert(response == plaintext);

    assert(SSL_shutdown(client.get()) == 0);
    FeedServer(clientOutput, server);
    assert(server.Read().empty() && server.IsClosed());
    server.Close();
    server.Close();
    assert(server.TakeOutput().empty());

    TlsServer bounded(identity.certPem, identity.keyPem);
    for (std::size_t i = 0; i < TlsServer::kMaxBufferedBytes / plaintext.size(); ++i) {
        bounded.Feed(plaintext.data(), plaintext.size());
    }
    ExpectFailure([&] { bounded.Feed(plaintext.data(), 1); });
    assert(bounded.IsClosed());

    TlsServer pinned(Fingerprint(identity));
    TlsServer selfSigned(identity.certPem, identity.keyPem);
    ExpectFailure([&] { pinned.Write(plaintext.data(), 1); });
    assert(Handshake(pinned, selfSigned));
    assert(pinned.Write(plaintext.data(), 1234) == 1234);
    Transfer(pinned, selfSigned);
    assert(selfSigned.Read() == std::vector<unsigned char>(1234, 0xad));

    TlsServer badPin(Fingerprint(wrong));
    TlsServer realHost(identity.certPem, identity.keyPem);
    ExpectFailure([&] { Handshake(badPin, realHost); });
    assert(badPin.IsClosed());
    assert(badPin.TakeOutput().empty());
    ExpectFailure([&] { badPin.Write(plaintext.data(), 1); });

    auto malformed = Fingerprint(identity);
    constexpr std::string_view alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    malformed[42] = alphabet[alphabet.find(malformed[42]) | 1];
    ExpectFailure([&] { TlsServer invalid(malformed); });
}
