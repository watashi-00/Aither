add_executable(aither_resident_capacity_host resident_capacity_host.c)
target_compile_features(aither_resident_capacity_host PRIVATE c_std_99)
target_link_libraries(aither_resident_capacity_host PRIVATE aither_shim)

if(NOT WIN32)
    target_link_libraries(aither_resident_capacity_host PRIVATE m)
endif()
