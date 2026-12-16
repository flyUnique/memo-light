// One Wasm instance per connection. Only a pinned TLS session can read or write application frames.
#include <string.h>
#include "mbedtls/ssl.h"
#include "mbedtls/ctr_drbg.h"
#include "mbedtls/sha256.h"
#include "mbedtls/platform_util.h"
#include "psa/crypto.h"

#define EXPORT(name) __attribute__((export_name(#name)))
#define TRY(expr) do { int status = (expr); if (status != 0) return status; } while (0)

static mbedtls_ssl_context tls;
static mbedtls_ssl_config config;
static mbedtls_ctr_drbg_context rng;
static unsigned char buffer[16384], pin[32];
static int seeded, verified, ready;
EXPORT(io) unsigned char *io(void) { return buffer; }

__attribute__((import_module("transport"), import_name("read")))
extern int receive(unsigned char *data, size_t length);
__attribute__((import_module("transport"), import_name("write")))
extern int transmit(const unsigned char *data, size_t length);

static int input(void *ctx, unsigned char *data, size_t length) {
    int count = receive(data, length);
    return count == 0 ? MBEDTLS_ERR_SSL_WANT_READ : count;
}

static int output(void *ctx, const unsigned char *data, size_t length) {
    return transmit(data, length);
}

static int entropy(void *ctx, unsigned char *data, size_t length) {
    if (seeded || length != 48) return MBEDTLS_ERR_CTR_DRBG_ENTROPY_SOURCE_FAILED;
    memcpy(data, buffer, length);
    mbedtls_platform_zeroize(buffer, length);
    seeded = 1;
    return 0;
}

psa_status_t mbedtls_psa_external_get_random(mbedtls_psa_external_random_context_t *ctx,
                                             uint8_t *data, size_t size, size_t *count) {
    if (mbedtls_ctr_drbg_random(&rng, data, size)) return PSA_ERROR_INSUFFICIENT_ENTROPY;
    *count = size;
    return PSA_SUCCESS;
}

// The invitation authenticates the leaf DER directly. There are no external roots or DNS aliases.
static int no_roots(void *ctx, const mbedtls_x509_crt *crt, mbedtls_x509_crt **candidates) {
    *candidates = NULL;
    return 0;
}

static int verify(void *ctx, mbedtls_x509_crt *crt, int depth, uint32_t *flags) {
    unsigned char digest[32];
    if (depth != 0 || mbedtls_sha256(crt->raw.p, crt->raw.len, digest, 0) ||
        memcmp(digest, pin, sizeof(pin))) return MBEDTLS_ERR_X509_FATAL_ERROR;
    *flags &= ~MBEDTLS_X509_BADCERT_NOT_TRUSTED;
    verified = 1;
    return 0;
}

EXPORT(start) int start(void) {
    if (seeded) return -1;
    memcpy(pin, buffer + 48, 32);
    mbedtls_ctr_drbg_init(&rng);
    mbedtls_ctr_drbg_set_entropy_len(&rng, 48);
    TRY(mbedtls_ctr_drbg_seed(&rng, entropy, NULL, NULL, 0));
    TRY(psa_crypto_init());
    mbedtls_ssl_init(&tls);
    mbedtls_ssl_config_init(&config);
    TRY(mbedtls_ssl_config_defaults(&config, MBEDTLS_SSL_IS_CLIENT, MBEDTLS_SSL_TRANSPORT_STREAM,
                                    MBEDTLS_SSL_PRESET_DEFAULT));
    mbedtls_ssl_conf_rng(&config, mbedtls_ctr_drbg_random, &rng);
    mbedtls_ssl_conf_authmode(&config, MBEDTLS_SSL_VERIFY_REQUIRED);
    mbedtls_ssl_conf_ca_cb(&config, no_roots, NULL);
    mbedtls_ssl_conf_verify(&config, verify, NULL);
    TRY(mbedtls_ssl_setup(&tls, &config));
    mbedtls_ssl_set_bio(&tls, NULL, output, input, NULL);
    return mbedtls_ssl_set_hostname(&tls, NULL);
}

EXPORT(pump) int pump(void) {
    if (!ready) {
        int status = mbedtls_ssl_handshake(&tls);
        if (status == MBEDTLS_ERR_SSL_WANT_READ) return 0;
        if (status != 0) return status;
        if (!verified || mbedtls_ssl_get_verify_result(&tls) != 0) return -1;
        ready = 1;
        return 1; // handshake complete
    }
    int n = mbedtls_ssl_read(&tls, buffer, sizeof(buffer));
    return n == MBEDTLS_ERR_SSL_WANT_READ ? 0 : n > 0 ? n + 1 : -1;
}

EXPORT(send) int send_data(size_t n) {
    if (!ready || !n || n > sizeof(buffer)) return -1;
    return mbedtls_ssl_write(&tls, buffer, n);
}

EXPORT(random) int random_id(void) {
    return ready ? mbedtls_ctr_drbg_random(&rng, buffer, 16) : -1;
}
