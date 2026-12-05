cmake_minimum_required(VERSION 3.20)
project(AitherNative C)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

find_package(Lua 5.5 REQUIRED)

add_library(aither_transport STATIC
    src/tcp.c
)

target_include_directories(aither_transport
    PUBLIC include
)

target_compile_features(aither_transport PUBLIC c_std_99)
set_target_properties(aither_transport PROPERTIES POSITION_INDEPENDENT_CODE ON)

if(WIN32)
    target_link_libraries(aither_transport PUBLIC ws2_32)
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
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lua/aither/transport"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/lua/aither/transport"
)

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

add_executable(aither_shim_host_example
    ../examples/native_shim_host.c
)

target_link_libraries(aither_shim_host_example
    PRIVATE aither_shim
)

option(AITHER_BUILD_JAVA_SDK "Build the Java JNI SDK library" OFF)
if(AITHER_BUILD_JAVA_SDK)
    find_package(JNI REQUIRED)

    add_library(aither_java SHARED
        ../sdks/java/src/main/c/aither_jni.c
        ../sdks/java/src/main/c/aither_jni_utils.c
    )

    target_include_directories(aither_java
        PRIVATE ${JNI_INCLUDE_DIRS}
    )

    target_link_libraries(aither_java
        PRIVATE aither_shim
    )

    set_target_properties(aither_java PROPERTIES
        OUTPUT_NAME "aither_java"
        WINDOWS_EXPORT_ALL_SYMBOLS ON
    )
endif()
