cmake_minimum_required(VERSION 3.20)
project(AitherBenchmarks C)

set(AITHER_ROOT "${CMAKE_CURRENT_LIST_DIR}/..")
set(AITHER_NATIVE_DIR "${AITHER_ROOT}/build/native" CACHE PATH
    "Directory containing the Aither native build")

add_library(aither_shim SHARED IMPORTED GLOBAL)
if(WIN32)
    set_target_properties(aither_shim PROPERTIES
        IMPORTED_LOCATION "${AITHER_NATIVE_DIR}/aither_shim.dll"
        IMPORTED_IMPLIB "${AITHER_NATIVE_DIR}/aither_shim.lib"
        INTERFACE_INCLUDE_DIRECTORIES "${AITHER_ROOT}/native/include"
    )
else()
    set_target_properties(aither_shim PROPERTIES
        IMPORTED_LOCATION "${AITHER_NATIVE_DIR}/libaither_shim.so"
        INTERFACE_INCLUDE_DIRECTORIES "${AITHER_ROOT}/native/include"
    )
endif()

add_subdirectory(aither)
add_subdirectory(legacy)
