cmake_minimum_required(VERSION 3.20)
project(AitherNative C)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

if(WIN32
    AND NOT LUA_INCLUDE_DIR
    AND NOT LUA_LIBRARIES
    AND NOT LUA_LIBRARY)
    set(_aither_lua_include_dir "${CMAKE_CURRENT_SOURCE_DIR}/.deps/lua-5.5.1/include")
    if(EXISTS "${_aither_lua_include_dir}/lua.h")
        find_file(_aither_lua_library
            NAMES lua55.lib
            HINTS "${CMAKE_CURRENT_SOURCE_DIR}/.deps/lua-5.5.1"
            NO_DEFAULT_PATH
        )
        if(_aither_lua_library)
            set(LUA_INCLUDE_DIR "${_aither_lua_include_dir}")
            set(LUA_LIBRARY "${_aither_lua_library}")
        endif()
    endif()
endif()

if(LUA_INCLUDE_DIR AND (LUA_LIBRARIES OR LUA_LIBRARY))
    if(NOT EXISTS "${LUA_INCLUDE_DIR}/lua.h")
        message(FATAL_ERROR "LUA_INCLUDE_DIR does not contain lua.h: ${LUA_INCLUDE_DIR}")
    endif()

    file(STRINGS "${LUA_INCLUDE_DIR}/lua.h" _lua_major_line
        REGEX "^#define[ \t]+LUA_VERSION_MAJOR_N[ \t]+[0-9]+$")
    file(STRINGS "${LUA_INCLUDE_DIR}/lua.h" _lua_minor_line
        REGEX "^#define[ \t]+LUA_VERSION_MINOR_N[ \t]+[0-9]+$")
    if(_lua_major_line AND _lua_minor_line)
        string(REGEX REPLACE ".*LUA_VERSION_MAJOR_N[ \t]+([0-9]+).*" "\\1"
            _lua_major "${_lua_major_line}")
        string(REGEX REPLACE ".*LUA_VERSION_MINOR_N[ \t]+([0-9]+).*" "\\1"
            _lua_minor "${_lua_minor_line}")
    else()
        file(STRINGS "${LUA_INCLUDE_DIR}/lua.h" _lua_major_line
            REGEX "^#define[ \t]+LUA_VERSION_MAJOR[ \t]+\"[0-9]+\"$")
        file(STRINGS "${LUA_INCLUDE_DIR}/lua.h" _lua_minor_line
            REGEX "^#define[ \t]+LUA_VERSION_MINOR[ \t]+\"[0-9]+\"$")
        if(_lua_major_line AND _lua_minor_line)
            string(REGEX REPLACE ".*LUA_VERSION_MAJOR[ \t]+\"([0-9]+)\".*" "\\1"
                _lua_major "${_lua_major_line}")
            string(REGEX REPLACE ".*LUA_VERSION_MINOR[ \t]+\"([0-9]+)\".*" "\\1"
                _lua_minor "${_lua_minor_line}")
        endif()
    endif()

    if(NOT _lua_major OR NOT _lua_minor
        OR "${_lua_major}.${_lua_minor}" VERSION_LESS "5.5")
        message(FATAL_ERROR "Lua 5.5 or newer is required in ${LUA_INCLUDE_DIR}")
    endif()
    if(NOT LUA_LIBRARIES)
        set(LUA_LIBRARIES "${LUA_LIBRARY}")
    endif()
    set(LUA_VERSION_STRING "${_lua_major}.${_lua_minor}")
    set(LUA_FOUND TRUE)
    message(STATUS "Using configured Lua ${LUA_VERSION_STRING} from ${LUA_INCLUDE_DIR}")
else()
    find_package(Lua 5.5 REQUIRED)
endif()
find_package(Threads REQUIRED)
find_package(OpenSSL 1.1.1 REQUIRED COMPONENTS SSL)
include(CTest)

# Cancellation request only, without the transport or OpenSSL. Hosts that
# merely cancel in-flight work (the Java JNI bridge) link this instead of
# aither_transport so OpenSSL is not duplicated into their binary.
add_library(aither_transport_cancel STATIC
    src/transport_cancel.c
)

target_include_directories(aither_transport_cancel
    PUBLIC include
)

target_compile_features(aither_transport_cancel PUBLIC c_std_99)
target_link_libraries(aither_transport_cancel
    PUBLIC Threads::Threads
)
set_target_properties(aither_transport_cancel PROPERTIES
    POSITION_INDEPENDENT_CODE ON
)

if(WIN32)
    target_link_libraries(aither_transport_cancel PUBLIC ws2_32)
endif()

add_library(aither_transport STATIC
    src/tcp.c
    src/transport_pool.c
)

target_include_directories(aither_transport
    PUBLIC include
)

target_compile_features(aither_transport PUBLIC c_std_99)
target_link_libraries(aither_transport
    PUBLIC aither_transport_cancel Threads::Threads
        OpenSSL::SSL OpenSSL::Crypto
)
set_target_properties(aither_transport PROPERTIES POSITION_INDEPENDENT_CODE ON)

if(WIN32)
    target_link_libraries(aither_transport PUBLIC ws2_32)
endif()

if(BUILD_TESTING)
    add_executable(aither_transport_test tests/transport_test.c)
    target_link_libraries(aither_transport_test PRIVATE aither_transport)
    add_test(NAME native_transport_test COMMAND aither_transport_test)
    set_tests_properties(native_transport_test PROPERTIES TIMEOUT 10)

    add_executable(aither_transport_tls_test tests/transport_tls_test.c)
    target_link_libraries(aither_transport_tls_test PRIVATE aither_transport)
    add_test(NAME native_transport_tls_test COMMAND aither_transport_tls_test)
    set_tests_properties(native_transport_tls_test PROPERTIES TIMEOUT 30)

    add_executable(aither_transport_pool_test tests/transport_pool_test.c)
    target_link_libraries(aither_transport_pool_test PRIVATE aither_transport)
    add_test(NAME native_transport_pool_test COMMAND aither_transport_pool_test)
    set_tests_properties(native_transport_pool_test PROPERTIES TIMEOUT 10)
endif()

add_library(aither_transport_native MODULE
    src/lua_module.c
)

target_include_directories(aither_transport_native
    PRIVATE ${LUA_INCLUDE_DIR}
)

target_link_libraries(aither_transport_native
    PRIVATE aither_transport ${LUA_LIBRARIES}
)

set_target_properties(aither_transport_native PROPERTIES
    PREFIX ""
    OUTPUT_NAME "_native"
    ARCHIVE_OUTPUT_NAME "aither_transport_native"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lua/aither/transport"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lua/aither/transport"
)

if(WIN32 AND VCPKG_INSTALLED_DIR AND VCPKG_TARGET_TRIPLET)
    file(GLOB _openssl_runtime_dlls
        "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}/bin/libcrypto*.dll"
        "${VCPKG_INSTALLED_DIR}/${VCPKG_TARGET_TRIPLET}/bin/libssl*.dll"
    )
    foreach(_openssl_runtime_dll IN LISTS _openssl_runtime_dlls)
        add_custom_command(TARGET aither_transport_native POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E copy_if_different
                "${_openssl_runtime_dll}"
                "${CMAKE_BINARY_DIR}"
            VERBATIM
        )
    endforeach()
endif()

add_library(aither_fs_native MODULE
    src/fs_module.c
)

target_include_directories(aither_fs_native
    PRIVATE ${LUA_INCLUDE_DIR}
)

target_link_libraries(aither_fs_native
    PRIVATE ${LUA_LIBRARIES}
)

set_target_properties(aither_fs_native PROPERTIES
    PREFIX ""
    OUTPUT_NAME "_native"
    ARCHIVE_OUTPUT_NAME "aither_fs_native"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lua/aither/fs"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lua/aither/fs"
)

if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    set_target_properties(aither_transport_native PROPERTIES
        BUILD_WITH_INSTALL_RPATH TRUE
        INSTALL_RPATH "$ORIGIN/../../.."
    )
    set_target_properties(aither_fs_native PROPERTIES
        BUILD_WITH_INSTALL_RPATH TRUE
        INSTALL_RPATH "$ORIGIN/../../.."
    )
elseif(APPLE)
    # Lua loads these as _native.so from lua/aither/<module>/; the
    # bundled Lua and OpenSSL dylibs sit three levels up in the
    # platform package root.
    set_target_properties(aither_transport_native aither_fs_native PROPERTIES
        SUFFIX ".so"
        BUILD_WITH_INSTALL_RPATH TRUE
        INSTALL_RPATH "@loader_path/../../.."
    )
endif()

add_library(aither_shim SHARED
    src/shim.c
)

target_include_directories(aither_shim
    PUBLIC include
    PRIVATE ${LUA_INCLUDE_DIR}
)

target_link_libraries(aither_shim
    PRIVATE ${LUA_LIBRARIES}
)

target_compile_features(aither_shim PUBLIC c_std_99)

set_target_properties(aither_shim PROPERTIES
    OUTPUT_NAME "aither_shim"
    WINDOWS_EXPORT_ALL_SYMBOLS ON
)

if(BUILD_TESTING)
    add_executable(aither_shim_stack_safety_test
        tests/shim_stack_safety_test.c
        src/shim.c
    )

    target_include_directories(aither_shim_stack_safety_test
        PRIVATE include tests ${LUA_INCLUDE_DIR}
    )

    target_compile_definitions(aither_shim_stack_safety_test
        PRIVATE AITHER_SHIM_TESTING
    )

    target_compile_features(aither_shim_stack_safety_test PRIVATE c_std_99)
    target_link_libraries(aither_shim_stack_safety_test PRIVATE ${LUA_LIBRARIES})

    add_test(
        NAME shim_stack_safety
        COMMAND aither_shim_stack_safety_test
            "${CMAKE_CURRENT_SOURCE_DIR}/tests/shim_test_bootstrap.lua"
    )
    set_tests_properties(shim_stack_safety PROPERTIES TIMEOUT 15)

    add_executable(aither_shim_resource_limits_test
        tests/shim_resource_limits_test.c
        src/shim.c
    )

    target_include_directories(aither_shim_resource_limits_test
        PRIVATE include ${LUA_INCLUDE_DIR}
    )

    target_compile_features(aither_shim_resource_limits_test PRIVATE c_std_99)
    target_link_libraries(aither_shim_resource_limits_test PRIVATE ${LUA_LIBRARIES})

    add_test(
        NAME shim_resource_limits
        COMMAND aither_shim_resource_limits_test
            "${CMAKE_CURRENT_SOURCE_DIR}/tests/shim_limits_test_bootstrap.lua"
            "tests/fixtures/lua/resource_limit_chat_provider.lua"
            "${CMAKE_BINARY_DIR}/lua/?${CMAKE_SHARED_MODULE_SUFFIX}"
    )
    set_tests_properties(shim_resource_limits PROPERTIES
        TIMEOUT 15
        WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/.."
    )

    # Seed-corpus replay for the fuzz harnesses. The same sources build as
    # libFuzzer targets below when AITHER_BUILD_FUZZERS is enabled; replay
    # keeps the committed corpus exercised by every sanitizer CTest run.
    function(aither_add_fuzz_replay target source corpus_dir)
        add_executable(${target} ${source} ${ARGN})
        target_include_directories(${target}
            PRIVATE include ${LUA_INCLUDE_DIR}
        )
        target_compile_definitions(${target} PRIVATE
            AITHER_FUZZ_STANDALONE
            "AITHER_FUZZ_SRC_DIR=\"${CMAKE_CURRENT_SOURCE_DIR}/../src\""
            "AITHER_FUZZ_BOOTSTRAP_PATH=\"${CMAKE_CURRENT_SOURCE_DIR}/tests/shim_test_bootstrap.lua\""
        )
        target_compile_features(${target} PRIVATE c_std_99)
        target_link_libraries(${target} PRIVATE ${LUA_LIBRARIES})
        file(GLOB corpus_files CONFIGURE_DEPENDS
            "${CMAKE_CURRENT_SOURCE_DIR}/../tests/fuzz/corpus/${corpus_dir}/*"
        )
        add_test(
            NAME fuzz_corpus_${corpus_dir}
            COMMAND ${target} ${corpus_files}
        )
        set_tests_properties(fuzz_corpus_${corpus_dir} PROPERTIES TIMEOUT 60)
    endfunction()

    aither_add_fuzz_replay(aither_fuzz_http_replay fuzz/lua_fuzz.c http)
    target_compile_definitions(aither_fuzz_http_replay
        PRIVATE AITHER_FUZZ_TARGET_HTTP
    )
    aither_add_fuzz_replay(aither_fuzz_json_replay fuzz/lua_fuzz.c json)
    target_compile_definitions(aither_fuzz_json_replay
        PRIVATE AITHER_FUZZ_TARGET_JSON
    )
    aither_add_fuzz_replay(aither_fuzz_shim_replay fuzz/shim_fuzz.c shim
        src/shim.c
    )
endif()

option(AITHER_BUILD_FUZZERS "Build libFuzzer targets (Clang only)" OFF)
if(AITHER_BUILD_FUZZERS)
    if(NOT CMAKE_C_COMPILER_ID MATCHES "Clang")
        message(FATAL_ERROR
            "AITHER_BUILD_FUZZERS requires Clang for -fsanitize=fuzzer."
        )
    endif()

    function(aither_add_fuzzer target source)
        add_executable(${target} ${source} ${ARGN})
        target_include_directories(${target}
            PRIVATE include ${LUA_INCLUDE_DIR}
        )
        target_compile_definitions(${target} PRIVATE
            "AITHER_FUZZ_SRC_DIR=\"${CMAKE_CURRENT_SOURCE_DIR}/../src\""
            "AITHER_FUZZ_BOOTSTRAP_PATH=\"${CMAKE_CURRENT_SOURCE_DIR}/tests/shim_test_bootstrap.lua\""
        )
        target_compile_features(${target} PRIVATE c_std_99)
        target_compile_options(${target} PRIVATE
            -fsanitize=fuzzer,address,undefined
            -fno-omit-frame-pointer
        )
        target_link_options(${target} PRIVATE
            -fsanitize=fuzzer,address,undefined
        )
        target_link_libraries(${target} PRIVATE ${LUA_LIBRARIES})
    endfunction()

    aither_add_fuzzer(aither_fuzz_http fuzz/lua_fuzz.c)
    target_compile_definitions(aither_fuzz_http
        PRIVATE AITHER_FUZZ_TARGET_HTTP
    )
    aither_add_fuzzer(aither_fuzz_json fuzz/lua_fuzz.c)
    target_compile_definitions(aither_fuzz_json
        PRIVATE AITHER_FUZZ_TARGET_JSON
    )
    aither_add_fuzzer(aither_fuzz_shim fuzz/shim_fuzz.c src/shim.c)
endif()

if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    set_target_properties(aither_shim PROPERTIES
        BUILD_WITH_INSTALL_RPATH TRUE
        INSTALL_RPATH "$ORIGIN"
    )
elseif(APPLE)
    set_target_properties(aither_shim PROPERTIES
        BUILD_WITH_INSTALL_RPATH TRUE
        INSTALL_NAME_DIR "@rpath"
        INSTALL_RPATH "@loader_path"
    )
endif()

option(AITHER_BUILD_NODE_API_ADDON "Build the shared Node-API native addon" OFF)
if(AITHER_BUILD_NODE_API_ADDON)
    set(AITHER_NODE_INCLUDE_DIR "" CACHE PATH "Directory containing node_api.h")
    set(AITHER_NODE_LIBRARY "" CACHE FILEPATH "Path to Node.js import library on Windows")
    if(NOT AITHER_NODE_INCLUDE_DIR
        OR NOT EXISTS "${AITHER_NODE_INCLUDE_DIR}/node_api.h")
        message(FATAL_ERROR
            "Set AITHER_NODE_INCLUDE_DIR to the Node.js headers directory containing node_api.h."
        )
    endif()

    add_library(aither_napi MODULE
        ../sdks/aither-js/native/addon.c
    )
    target_include_directories(aither_napi PRIVATE "${AITHER_NODE_INCLUDE_DIR}")
    target_compile_definitions(aither_napi PRIVATE NODE_GYP_MODULE_NAME=aither_napi)
    target_compile_features(aither_napi PRIVATE c_std_99)
    target_link_libraries(aither_napi PRIVATE aither_shim aither_transport)

    if(WIN32)
        if(NOT AITHER_NODE_LIBRARY OR NOT EXISTS "${AITHER_NODE_LIBRARY}")
            message(FATAL_ERROR
                "Set AITHER_NODE_LIBRARY to node.lib from the matching Node.js headers package."
            )
        endif()
        target_sources(aither_napi PRIVATE
            src/win_delay_load_hook.c
        )
        target_link_libraries(aither_napi PRIVATE
            OpenSSL::SSL
            OpenSSL::Crypto
            "${AITHER_NODE_LIBRARY}"
            delayimp
            ws2_32
        )
        target_link_options(aither_napi PRIVATE
            "/DELAYLOAD:node.exe"
            "/IGNORE:4199"
        )
    endif()

    set_target_properties(aither_napi PROPERTIES
        PREFIX ""
        SUFFIX ".node"
        OUTPUT_NAME "aither_napi"
        LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}"
        RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}"
    )

    if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
        set_target_properties(aither_napi PROPERTIES
            BUILD_WITH_INSTALL_RPATH TRUE
            INSTALL_RPATH "$ORIGIN"
        )
    elseif(APPLE)
        # Node-API symbols resolve from the host process at load time.
        target_link_options(aither_napi PRIVATE
            "LINKER:-undefined,dynamic_lookup"
        )
        set_target_properties(aither_napi PROPERTIES
            BUILD_WITH_INSTALL_RPATH TRUE
            INSTALL_RPATH "@loader_path"
        )
    endif()
endif()

add_executable(aither_shim_host_example
    ../examples/runtime/native/shim_host.c
)

target_link_libraries(aither_shim_host_example
    PRIVATE aither_shim ${LUA_LIBRARIES}
)

option(AITHER_BUILD_JAVA_SDK "Build the Java JNI SDK library" OFF)
if(AITHER_BUILD_JAVA_SDK)
    find_package(JNI REQUIRED)

    if(NOT WIN32 AND NOT CMAKE_SYSTEM_NAME STREQUAL "Linux"
        AND NOT APPLE)
        message(FATAL_ERROR
            "The Java SDK native bundle supports Windows x86_64, "
            "Linux x86_64/aarch64, and macOS arm64 only."
        )
    endif()
    set(AITHER_JAVA_SDK_PROCESSOR_SUPPORTED FALSE)
    if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|amd64|AMD64)$"
        AND NOT APPLE)
        set(AITHER_JAVA_SDK_PROCESSOR_SUPPORTED TRUE)
    elseif((CMAKE_SYSTEM_NAME STREQUAL "Linux" OR APPLE)
        AND CMAKE_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64|ARM64)$")
        set(AITHER_JAVA_SDK_PROCESSOR_SUPPORTED TRUE)
    endif()
    if(NOT CMAKE_SIZEOF_VOID_P EQUAL 8
        OR NOT AITHER_JAVA_SDK_PROCESSOR_SUPPORTED)
        message(FATAL_ERROR
            "The Java SDK native bundle supports Windows x86_64, "
            "Linux x86_64/aarch64, and macOS arm64 only."
        )
    endif()

    add_library(aither_java SHARED
        ../sdks/aither-java/runtime/src/main/c/aither_jni.c
        ../sdks/aither-java/runtime/src/main/c/aither_jni_utils.c
    )

    target_include_directories(aither_java
        PRIVATE ${JNI_INCLUDE_DIRS}
    )

    target_link_libraries(aither_java
        PRIVATE aither_shim aither_transport_cancel Threads::Threads
    )
    if(WIN32)
        target_link_libraries(aither_java PRIVATE ws2_32)
    endif()

    set(AITHER_LUA_RUNTIME_LIBRARY "" CACHE FILEPATH "Path to the Lua runtime library")
    if(WIN32)
        if(NOT AITHER_LUA_RUNTIME_LIBRARY)
            find_program(AITHER_LUA_EXECUTABLE NAMES lua.exe lua55.exe lua)
            if(AITHER_LUA_EXECUTABLE)
                get_filename_component(AITHER_LUA_RUNTIME_DIRECTORY
                    "${AITHER_LUA_EXECUTABLE}" DIRECTORY
                )
                unset(AITHER_LUA_RUNTIME_LIBRARY CACHE)
                find_file(AITHER_LUA_RUNTIME_LIBRARY
                    NAMES lua55.dll lua5.5.dll
                    HINTS "${AITHER_LUA_RUNTIME_DIRECTORY}"
                    NO_DEFAULT_PATH
                )
            endif()
        endif()
        if(NOT AITHER_LUA_RUNTIME_LIBRARY)
            message(FATAL_ERROR
                "Could not locate the Lua runtime DLL. Set AITHER_LUA_RUNTIME_LIBRARY."
            )
        endif()

        set(AITHER_LUA_RUNTIME_BUNDLE_NAME "lua55.dll")
    elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux" OR APPLE)
        if(NOT AITHER_LUA_RUNTIME_LIBRARY
            OR NOT EXISTS "${AITHER_LUA_RUNTIME_LIBRARY}")
            message(FATAL_ERROR
                "Set AITHER_LUA_RUNTIME_LIBRARY to the Lua 5.5 shared library "
                "to bundle with the Java SDK."
            )
        endif()

        if(APPLE)
            set(AITHER_LUA_RUNTIME_BUNDLE_NAME "liblua5.5.dylib")
        else()
            set(AITHER_LUA_RUNTIME_BUNDLE_NAME "liblua5.5.so.0")
        endif()
    endif()

    if(WIN32 OR CMAKE_SYSTEM_NAME STREQUAL "Linux" OR APPLE)
        add_custom_command(TARGET aither_java POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E copy_if_different
                "${AITHER_LUA_RUNTIME_LIBRARY}"
                "$<TARGET_FILE_DIR:aither_java>/${AITHER_LUA_RUNTIME_BUNDLE_NAME}"
            VERBATIM
        )
    endif()

    set_target_properties(aither_java PROPERTIES
        OUTPUT_NAME "aither_java"
        WINDOWS_EXPORT_ALL_SYMBOLS ON
    )

    if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
        set_target_properties(aither_java PROPERTIES
            BUILD_WITH_INSTALL_RPATH TRUE
            INSTALL_RPATH "$ORIGIN"
        )
    elseif(APPLE)
        set_target_properties(aither_java PROPERTIES
            BUILD_WITH_INSTALL_RPATH TRUE
            INSTALL_NAME_DIR "@rpath"
            INSTALL_RPATH "@loader_path"
        )
    endif()
endif()
