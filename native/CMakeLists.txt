cmake_minimum_required(VERSION 3.20)
project(AitherTransport C)

add_library(aither_transport STATIC
    src/tcp.c
)

target_include_directories(aither_transport
    PUBLIC include
)

target_compile_features(aither_transport PUBLIC c_std_99)

if(WIN32)
    target_link_libraries(aither_transport PUBLIC ws2_32)
endif()
