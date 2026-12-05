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
    AITHER_RUNTIME_CREATED = 0,
    AITHER_RUNTIME_RUNNING = 1,
    AITHER_RUNTIME_STOPPED = 2,
    AITHER_RUNTIME_FAILED = 3
} aither_runtime_state;

typedef struct {
    size_t struct_size;
    const char *bootstrap_path;
    const char *lua_path;
    const char *lua_cpath;
} aither_shim_options;

typedef struct {
    const char *role;
    const char *content;
    size_t content_length;
} aither_shim_message;

typedef struct {
    char *data;
    size_t length;
} aither_shim_string;

typedef struct {
    double *vector;
    size_t dimensions;
    aither_shim_string model;
} aither_shim_embedding;

typedef struct {
    aither_shim_string role;
    aither_shim_string content;
    aither_shim_string model;
    aither_shim_string finish_reason;
    int has_usage;
    size_t prompt_tokens;
    size_t completion_tokens;
    size_t total_tokens;
} aither_shim_chat_response;

typedef struct {
    aither_shim_status code;
    aither_shim_string message;
} aither_shim_error;

/*
 * Options and input strings are borrowed for the duration of each call.
 * Initialize output structs to {0}; clear owned outputs before reusing them.
 * Calls on one handle must be serialized by the host.
 */
aither_shim_status aither_shim_create(
    const aither_shim_options *options,
    aither_shim **out_shim,
    aither_shim_error *out_error
);

void aither_shim_destroy(aither_shim *shim);

aither_shim_status aither_shim_start(
    aither_shim *shim,
    aither_shim_error *out_error
);

aither_shim_status aither_shim_stop(
    aither_shim *shim,
    aither_shim_error *out_error
);

aither_shim_status aither_shim_get_state(
    aither_shim *shim,
    aither_runtime_state *out_state,
    aither_shim_error *out_error
);

aither_shim_status aither_shim_embed(
    aither_shim *shim,
    const char *input,
    size_t input_length,
    aither_shim_embedding *out_embedding,
    aither_shim_error *out_error
);

aither_shim_status aither_shim_chat(
    aither_shim *shim,
    const aither_shim_message *messages,
    size_t message_count,
    aither_shim_chat_response *out_response,
    aither_shim_error *out_error
);

void aither_shim_embedding_clear(aither_shim_embedding *embedding);
void aither_shim_chat_response_clear(aither_shim_chat_response *response);
void aither_shim_error_clear(aither_shim_error *error);
const char *aither_shim_status_name(aither_shim_status status);

#ifdef __cplusplus
}
#endif

#endif
