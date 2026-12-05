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

    if(WIN32 AND NOT CMAKE_SIZEOF_VOID_P STREQUAL "8")
        message(FATAL_ERROR "The Java SDK native bundle currently supports Windows x86_64 only.")
    endif()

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

    if(WIN32)
        set(AITHER_LUA_RUNTIME_LIBRARY "" CACHE FILEPATH "Path to the Lua runtime DLL")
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

        add_custom_command(TARGET aither_java POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E copy_if_different
                "${AITHER_LUA_RUNTIME_LIBRARY}"
                "$<TARGET_FILE_DIR:aither_java>/lua55.dll"
            VERBATIM
        )
    endif()

    set_target_properties(aither_java PROPERTIES
        OUTPUT_NAME "aither_java"
        WINDOWS_EXPORT_ALL_SYMBOLS ON
    )
endif()
