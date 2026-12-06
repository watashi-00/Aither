#ifndef AITHER_SHIM_H
#define AITHER_SHIM_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AITHER_SHIM_ABI_VERSION 1

typedef struct aither_shim aither_shim;

typedef enum {
    AITHER_SHIM_OK = 0,
    AITHER_SHIM_INVALID_ARGUMENT = 1,
    AITHER_SHIM_LUA_ERROR = 2,
    AITHER_SHIM_INVALID_RESPONSE = 3,
    AITHER_SHIM_OUT_OF_MEMORY = 4
} aither_shim_status;

typedef enum {
    AITHER_SHIM_VALUE_NULL = 0,
    AITHER_SHIM_VALUE_BOOLEAN = 1,
    AITHER_SHIM_VALUE_NUMBER = 2,
    AITHER_SHIM_VALUE_STRING = 3,
    AITHER_SHIM_VALUE_ARRAY = 4,
    AITHER_SHIM_VALUE_OBJECT = 5,
    AITHER_SHIM_VALUE_LIGHTUSERDATA = 6
} aither_shim_value_type;

typedef struct aither_shim_value aither_shim_value;
typedef struct aither_shim_entry aither_shim_entry;

struct aither_shim_value {
    aither_shim_value_type type;
    union {
        int boolean;
        double number;
        void *lightuserdata;
        struct {
            const char *data;
            size_t length;
        } string;
        struct {
            const aither_shim_value *values;
            size_t count;
        } array;
        struct {
            const aither_shim_entry *entries;
            size_t count;
        } object;
    } as;
};

struct aither_shim_entry {
    const char *key;
    const aither_shim_value *value;
};

typedef struct {
    size_t struct_size;
    const char *bootstrap_path;
    const char *lua_path;
    const char *lua_cpath;
    const aither_shim_value *host_config;
} aither_shim_options;

typedef struct {
    aither_shim_status code;
    char *message;
} aither_shim_error;

/*
 * Values support null, booleans, finite numbers, UTF-8 strings, arrays,
 * string-keyed objects, and light userdata inputs. Input values are borrowed.
 * Results and errors are owned and must be cleared with their matching clear function.
 * Initialize error and result structs to zero before first use.
 * The bootstrap must return a factory that accepts host configuration and
 * returns a Lua Runtime object. Calls on one handle must be serialized.
 */
aither_shim_status aither_shim_create(
    const aither_shim_options *options,
    aither_shim **out_shim,
    aither_shim_error *out_error
);

void aither_shim_destroy(aither_shim *shim);

aither_shim_status aither_shim_invoke(
    aither_shim *shim,
    const char *method,
    const aither_shim_value *arguments,
    aither_shim_value *out_result,
    aither_shim_error *out_error
);

void aither_shim_value_clear(aither_shim_value *value);
void aither_shim_error_clear(aither_shim_error *error);
const char *aither_shim_status_name(aither_shim_status status);

#ifdef __cplusplus
}
#endif

#endif
