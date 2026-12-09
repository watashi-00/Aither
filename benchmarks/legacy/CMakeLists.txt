add_executable(aither_embedding_host aither_embedding_host.c)
target_compile_features(aither_embedding_host PRIVATE c_std_99)
target_link_libraries(aither_embedding_host PRIVATE aither_shim)

add_executable(aither_chat_benchmark_host aither_chat_host.c)
target_compile_features(aither_chat_benchmark_host PRIVATE c_std_99)
target_link_libraries(aither_chat_benchmark_host PRIVATE aither_shim)

if(NOT WIN32)
    target_link_libraries(aither_embedding_host PRIVATE m)
    target_link_libraries(aither_chat_benchmark_host PRIVATE m)
endif()
