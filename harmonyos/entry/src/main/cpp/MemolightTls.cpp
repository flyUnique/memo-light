#include "TlsServer.h"

#include <array>
#include <cstdint>
#include <cstring>
#include <iterator>

#include <napi/native_api.h>
#include <openssl/crypto.h>

namespace {

using memolight::TlsServer;
const napi_type_tag kServerType{0x3de11e08e3a14863, 0x95b746e82553dc1f};

napi_value Error(napi_env env)
{
    napi_throw_error(env, "memolight_tls", "Native TLS operation failed");
    return nullptr;
}

napi_value ArgumentError(napi_env env)
{
    napi_throw_type_error(env, "memolight_tls_arguments", "Invalid native TLS arguments");
    return nullptr;
}

struct Arguments {
    napi_value self = nullptr;
    std::array<napi_value, 2> values{};

    bool Read(napi_env env, napi_callback_info info, std::size_t required)
    {
        auto count = values.size();
        return napi_get_cb_info(env, info, &count, values.data(), &self, nullptr) == napi_ok && count >= required;
    }
};

struct Utf8 {
    std::vector<char> bytes;
    std::size_t length = 0;

    ~Utf8()
    {
        if (!bytes.empty()) {
            OPENSSL_cleanse(bytes.data(), bytes.size());
        }
    }

    bool Read(napi_env env, napi_value value, std::size_t maximum)
    {
        if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok ||
            length == 0 || length > maximum) {
            return false;
        }
        bytes.resize(length + 1);
        std::size_t actual = 0;
        return napi_get_value_string_utf8(env, value, bytes.data(), bytes.size(), &actual) == napi_ok && actual == length;
    }

    std::string_view View() const { return {bytes.data(), length}; }
};

TlsServer* UnwrapServer(napi_env env, napi_value object)
{
    bool tagged = false;
    void* native = nullptr;
    if (napi_check_object_type_tag(env, object, &kServerType, &tagged) != napi_ok || !tagged ||
        napi_unwrap(env, object, &native) != napi_ok) {
        return nullptr;
    }
    return static_cast<TlsServer*>(native);
}

struct Buffer {
    void* data = nullptr;
    std::size_t size = 0;

    bool Read(napi_env env, napi_value value)
    {
        return napi_get_arraybuffer_info(env, value, &data, &size) == napi_ok && size <= TlsServer::kMaxChunkBytes;
    }

    const unsigned char* Bytes() const { return static_cast<const unsigned char*>(data); }
};

napi_value Boolean(napi_env env, bool value)
{
    napi_value result = nullptr;
    return napi_get_boolean(env, value, &result) == napi_ok ? result : Error(env);
}

napi_value ByteArray(napi_env env, const std::vector<unsigned char>& bytes)
{
    napi_value result = nullptr;
    if (bytes.empty()) {
        return napi_get_null(env, &result) == napi_ok ? result : Error(env);
    }
    void* data = nullptr;
    if (napi_create_arraybuffer(env, bytes.size(), &data, &result) != napi_ok || !data) {
        return Error(env);
    }
    std::memcpy(data, bytes.data(), bytes.size());
    return result;
}

template <typename Work>
napi_value Invoke(napi_env env, napi_callback_info info, std::size_t required, Work work)
{
    Arguments args;
    if (!args.Read(env, info, required)) {
        return ArgumentError(env);
    }
    auto* server = UnwrapServer(env, args.self);
    if (!server) {
        return ArgumentError(env);
    }
    try {
        return work(*server, args);
    } catch (...) {
        return Error(env);
    }
}

napi_value Handshake(napi_env env, napi_callback_info info)
{
    return Invoke(env, info, 0, [env](TlsServer& server, const Arguments&) {
        return Boolean(env, server.Handshake());
    });
}

napi_value Feed(napi_env env, napi_callback_info info)
{
    return Invoke(env, info, 1, [env](TlsServer& server, const Arguments& args) {
        Buffer buffer;
        if (!buffer.Read(env, args.values[0])) {
            return ArgumentError(env);
        }
        server.Feed(buffer.Bytes(), buffer.size);
        napi_value result = nullptr;
        return napi_get_undefined(env, &result) == napi_ok ? result : Error(env);
    });
}

napi_value Read(napi_env env, napi_callback_info info)
{
    return Invoke(env, info, 0, [env](TlsServer& server, const Arguments&) {
        return ByteArray(env, server.Read());
    });
}

napi_value Write(napi_env env, napi_callback_info info)
{
    return Invoke(env, info, 1, [env](TlsServer& server, const Arguments& args) {
        Buffer buffer;
        if (!buffer.Read(env, args.values[0])) {
            return ArgumentError(env);
        }
        const auto count = server.Write(buffer.Bytes(), buffer.size);
        napi_value result = nullptr;
        return napi_create_uint32(env, static_cast<std::uint32_t>(count), &result) == napi_ok ? result : Error(env);
    });
}

napi_value TakeOutput(napi_env env, napi_callback_info info)
{
    return Invoke(env, info, 0, [env](TlsServer& server, const Arguments&) {
        return ByteArray(env, server.TakeOutput());
    });
}

napi_value IsClosed(napi_env env, napi_callback_info info)
{
    return Invoke(env, info, 0, [env](TlsServer& server, const Arguments&) {
        return Boolean(env, server.IsClosed());
    });
}

napi_value Close(napi_env env, napi_callback_info info)
{
    return Invoke(env, info, 0, [env](TlsServer& server, const Arguments&) {
        server.Close();
        napi_value result = nullptr;
        return napi_get_undefined(env, &result) == napi_ok ? result : Error(env);
    });
}

napi_value WrapConnection(napi_env env, std::unique_ptr<TlsServer> connection)
{
    const napi_property_descriptor methods[] = {
        {"handshake", nullptr, Handshake, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"feed", nullptr, Feed, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"read", nullptr, Read, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"write", nullptr, Write, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"takeOutput", nullptr, TakeOutput, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"isClosed", nullptr, IsClosed, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"close", nullptr, Close, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_value instance = nullptr;
    if (napi_create_object(env, &instance) != napi_ok ||
        napi_define_properties(env, instance, std::size(methods), methods) != napi_ok ||
        napi_type_tag_object(env, instance, &kServerType) != napi_ok ||
        napi_wrap(env, instance, connection.get(), [](napi_env, void* native, void*) {
            delete static_cast<TlsServer*>(native);
        }, nullptr, nullptr) != napi_ok) {
        return Error(env);
    }
    static_cast<void>(connection.release());
    return instance;
}

napi_value CreateServer(napi_env env, napi_callback_info info)
{
    Arguments args;
    if (!args.Read(env, info, 2)) {
        return ArgumentError(env);
    }
    try {
        Utf8 certificate;
        Utf8 privateKey;
        if (!certificate.Read(env, args.values[0], TlsServer::kMaxPemBytes) ||
            !privateKey.Read(env, args.values[1], TlsServer::kMaxPemBytes)) {
            return ArgumentError(env);
        }
        return WrapConnection(env, std::make_unique<TlsServer>(certificate.View(), privateKey.View()));
    } catch (...) {
        return Error(env);
    }
}

napi_value CreatePinnedClient(napi_env env, napi_callback_info info)
{
    Arguments args;
    if (!args.Read(env, info, 1)) {
        return ArgumentError(env);
    }
    try {
        Utf8 fingerprint;
        if (!fingerprint.Read(env, args.values[0], TlsServer::kEncodedFingerprintBytes)) {
            return ArgumentError(env);
        }
        return WrapConnection(env, std::make_unique<TlsServer>(fingerprint.View()));
    } catch (...) {
        return Error(env);
    }
}

napi_value Init(napi_env env, napi_value exports)
{
    const napi_property_descriptor properties[] = {
        {"createServer", nullptr, CreateServer, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"createPinnedClient", nullptr, CreatePinnedClient, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    return napi_define_properties(env, exports, std::size(properties), properties) == napi_ok ? exports : Error(env);
}

napi_module module = {1, 0, nullptr, Init, "memolight_tls", nullptr, {nullptr}};

} // namespace

extern "C" __attribute__((constructor)) void RegisterMemolightTls()
{
    napi_module_register(&module);
}
