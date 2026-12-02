cmake_minimum_required(VERSION 3.16)
project(memolight_tls LANGUAGES C CXX)

if(NOT DEFINED OHOS_ARCH OR NOT CMAKE_SYSROOT OR NOT CMAKE_C_COMPILER_TARGET)
    message(FATAL_ERROR "Use the HarmonyOS Native SDK toolchain (ohos.toolchain.cmake) to build memolight_tls.")
endif()
if(OHOS_ARCH STREQUAL "arm64-v8a")
    set(openssl_target linux-aarch64)
elseif(OHOS_ARCH STREQUAL "x86_64")
    set(openssl_target linux-x86_64)
else()
    message(FATAL_ERROR "The transport TLS library supports arm64-v8a and x86_64. Received ${OHOS_ARCH}.")
endif()

include(ExternalProject)
include(ProcessorCount)
find_program(openssl_perl NAMES perl)
if(NOT openssl_perl)
    message(FATAL_ERROR "OpenSSL requires Perl. Install it and make it available on PATH.")
endif()
execute_process(COMMAND "${openssl_perl}" -MFindBin -MIPC::Cmd -e 1 RESULT_VARIABLE perl_status)
if(NOT perl_status STREQUAL "0")
    message(FATAL_ERROR "OpenSSL requires the full Perl installation with the core FindBin and IPC::Cmd modules.")
endif()
find_program(openssl_make NAMES gmake make)
if(openssl_make)
    execute_process(COMMAND "${openssl_make}" --version OUTPUT_VARIABLE make_version RESULT_VARIABLE make_status)
endif()
if(NOT openssl_make OR NOT make_status STREQUAL "0" OR NOT make_version MATCHES "GNU Make")
    message(FATAL_ERROR "OpenSSL requires GNU make. Install it and make it available on PATH as gmake or make.")
endif()

set(openssl_release 3.5.10)
set(openssl_archive "openssl-${openssl_release}.tar.gz")
# Official OpenSSL release and SHA-256. A local copy still goes through URL_HASH verification.
set(openssl_url "https://www.openssl.org/source/${openssl_archive}")
set(openssl_sha256 809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03)
if(DEFINED ENV{MEMOLIGHT_OPENSSL_ARCHIVE} AND NOT "$ENV{MEMOLIGHT_OPENSSL_ARCHIVE}" STREQUAL "")
    if(NOT EXISTS "$ENV{MEMOLIGHT_OPENSSL_ARCHIVE}" OR IS_DIRECTORY "$ENV{MEMOLIGHT_OPENSSL_ARCHIVE}")
        message(FATAL_ERROR "MEMOLIGHT_OPENSSL_ARCHIVE must name the existing official ${openssl_archive}.")
    endif()
    set(openssl_url "$ENV{MEMOLIGHT_OPENSSL_ARCHIVE}")
endif()
if(POLICY CMP0135)
    cmake_policy(SET CMP0135 NEW)
endif()

ProcessorCount(openssl_jobs)
if(openssl_jobs LESS 1)
    set(openssl_jobs 1)
elseif(openssl_jobs GREATER 8)
    set(openssl_jobs 8)
endif()
set(openssl_source "${CMAKE_CURRENT_BINARY_DIR}/openssl-src")
set(openssl_build "${CMAKE_CURRENT_BINARY_DIR}/openssl-build")
ExternalProject_Add(memolight_openssl
    URL "${openssl_url}"
    URL_HASH "SHA256=${openssl_sha256}"
    TLS_VERIFY TRUE
    DOWNLOAD_NAME "${openssl_archive}"
    SOURCE_DIR "${openssl_source}"
    BINARY_DIR "${openssl_build}"
    CONFIGURE_COMMAND "${CMAKE_COMMAND}" -E env
        "CC=\"${CMAKE_C_COMPILER}\""
        "AR=\"${CMAKE_AR}\""
        "RANLIB=\"${CMAKE_RANLIB}\""
        "CFLAGS=--target=${CMAKE_C_COMPILER_TARGET} --sysroot=\"${CMAKE_SYSROOT}\" -O2 -fPIC -fstack-protector-strong"
        "${openssl_perl}" "<SOURCE_DIR>/Configure" "${openssl_target}"
        no-shared no-module no-dso no-comp no-tests no-apps no-quic
    BUILD_COMMAND "${openssl_make}" -j${openssl_jobs} build_libs
    BUILD_BYPRODUCTS "${openssl_build}/libssl.a" "${openssl_build}/libcrypto.a"
    INSTALL_COMMAND ""
)

add_library(memolight_tls SHARED MemolightTls.cpp TlsServer.cpp)
add_dependencies(memolight_tls memolight_openssl)
target_compile_features(memolight_tls PRIVATE cxx_std_17)
target_include_directories(memolight_tls SYSTEM PRIVATE "${openssl_source}/include" "${openssl_build}/include")
set_target_properties(memolight_tls PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN TRUE)
target_link_options(memolight_tls PRIVATE -Wl,--exclude-libs,ALL -Wl,--no-undefined)
target_link_libraries(memolight_tls PRIVATE
    "${openssl_build}/libssl.a" "${openssl_build}/libcrypto.a"
    libace_napi.z.so
)
