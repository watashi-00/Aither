#ifndef AITHER_SHIM_TEST_API_H
#define AITHER_SHIM_TEST_API_H

#include "aither/shim.h"

#include <lua.h>

typedef void (*aither_shim_test_entry_callback)(void *userdata);

aither_shim_status aither_shim_test_create(
    const aither_shim_options *options,
    aither_shim **out_shim,
    aither_shim_error *out_error,
    lua_Alloc allocator,
    void *allocator_userdata,
    aither_shim_test_entry_callback protected_entry,
    void *test_userdata
);

#endif
