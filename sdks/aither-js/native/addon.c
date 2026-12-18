#define NAPI_VERSION 8

#include <node_api.h>

#include "aither/shim.h"
#include "aither/transport.h"
#include "aither/transport_cancel.h"

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef NODE_GYP_MODULE_NAME
#define NODE_GYP_MODULE_NAME aither_napi
#endif

#define NODE_VALUE_MAX_DEPTH 64

typedef struct allocation {
    void *memory;
    struct allocation *next;
} allocation;

typedef struct {
    allocation *allocations;
    int out_of_memory;
} arena;

typedef struct cancellation_token cancellation_token;

typedef struct {
    aither_shim *shim;
    uint32_t next_token_id;
    size_t pending_work;
    int closing;
    cancellation_token *tokens;
} runtime_handle;

struct cancellation_token {
    runtime_handle *owner;
    aither_transport_cancel_token *native_token;
    uint32_t id;
    int registered;
    int finalized;
    cancellation_token *next;
};

typedef struct {
    napi_env env;
    napi_async_work work;
    napi_deferred deferred;
    napi_ref handle_reference;
    runtime_handle *handle;
    arena memory;
    char *method;
    aither_shim_value arguments;
    aither_shim_value result;
    aither_shim_error error;
    aither_shim_status status;
} invoke_work;

typedef struct {
    napi_env env;
    napi_async_work work;
    napi_deferred deferred;
    napi_ref handle_reference;
    runtime_handle *handle;
} destroy_work;

static void *arena_allocate(arena *memory, size_t size)
{
    allocation *item;
    void *result;

    if (size == 0) {
        size = 1;
    }
    result = calloc(1, size);
    if (result == NULL) {
        memory->out_of_memory = 1;
        return NULL;
    }
    item = (allocation *)malloc(sizeof(*item));
    if (item == NULL) {
        free(result);
        memory->out_of_memory = 1;
        return NULL;
    }
    item->memory = result;
    item->next = memory->allocations;
    memory->allocations = item;
    return result;
}

static void arena_clear(arena *memory)
{
    allocation *item = memory->allocations;
    while (item != NULL) {
        allocation *next = item->next;
        free(item->memory);
        free(item);
        item = next;
    }
    memory->allocations = NULL;
}

static void throw_error(napi_env env, const char *message, const char *code)
{
    napi_value text;
    napi_value error;
    napi_value code_value;

    if (napi_create_string_utf8(env, message, NAPI_AUTO_LENGTH, &text) != napi_ok
        || napi_create_error(env, NULL, text, &error) != napi_ok
        || napi_create_string_utf8(env, code, NAPI_AUTO_LENGTH, &code_value) != napi_ok) {
        return;
    }
    napi_set_named_property(env, error, "code", code_value);
    napi_throw(env, error);
}

static void throw_type_error(napi_env env, const char *message)
{
    napi_throw_type_error(env, "ERR_INVALID_ARG_TYPE", message);
}

static const char *status_code(aither_shim_status status)
{
    switch (status) {
    case AITHER_SHIM_INVALID_ARGUMENT:
        return "INVALID_ARGUMENT";
    case AITHER_SHIM_LUA_ERROR:
        return "LUA_ERROR";
    case AITHER_SHIM_INVALID_RESPONSE:
        return "INVALID_RESPONSE";
    case AITHER_SHIM_OUT_OF_MEMORY:
        return "OUT_OF_MEMORY";
    case AITHER_SHIM_OK:
    default:
        return "RUNTIME_ERROR";
    }
}

static void throw_shim_error(
    napi_env env,
    const char *operation,
    const aither_shim_error *error
)
{
    char message[1024];
    const char *detail = error->message == NULL
        ? aither_shim_status_name(error->code)
        : error->message;
    (void)snprintf(message, sizeof(message), "Aither %s failed: %s", operation, detail);
    throw_error(env, message, status_code(error->code));
}

static int get_utf8(
    napi_env env,
    napi_value value,
    arena *memory,
    char **out_data,
    size_t *out_length,
    int reject_nul
)
{
    size_t length = 0;
    char *data;

    if (napi_get_value_string_utf8(env, value, NULL, 0, &length) != napi_ok
        || length == SIZE_MAX) {
        return 0;
    }
    data = (char *)arena_allocate(memory, length + 1);
    if (data == NULL
        || napi_get_value_string_utf8(env, value, data, length + 1, &length) != napi_ok) {
        return 0;
    }
    if (reject_nul && memchr(data, '\0', length) != NULL) {
        return 0;
    }
    *out_data = data;
    *out_length = length;
    return 1;
}

static int get_property(napi_env env, napi_value object, const char *name, napi_value *out)
{
    bool has_property = false;
    return napi_has_named_property(env, object, name, &has_property) == napi_ok
        && has_property
        && napi_get_named_property(env, object, name, out) == napi_ok;
}

static int convert_input(
    napi_env env,
    napi_value input,
    arena *memory,
    size_t depth,
    napi_value *ancestors,
    aither_shim_value *out
);

static int convert_array(
    napi_env env,
    napi_value input,
    arena *memory,
    size_t depth,
    napi_value *ancestors,
    aither_shim_value *out
)
{
    uint32_t count = 0;
    aither_shim_value *values = NULL;

    if (napi_get_array_length(env, input, &count) != napi_ok) {
        return 0;
    }
    if (count > 0) {
        values = (aither_shim_value *)arena_allocate(
            memory,
            (size_t)count * sizeof(*values)
        );
        if (values == NULL) {
            return 0;
        }
    }
    out->type = AITHER_SHIM_VALUE_ARRAY;
    out->as.array.values = values;
    out->as.array.count = count;
    for (uint32_t index = 0; index < count; index++) {
        napi_value item;
        if (napi_get_element(env, input, index, &item) != napi_ok
            || !convert_input(env, item, memory, depth + 1, ancestors, &values[index])) {
            return 0;
        }
    }
    return 1;
}

static int convert_object(
    napi_env env,
    napi_value input,
    arena *memory,
    size_t depth,
    napi_value *ancestors,
    aither_shim_value *out
)
{
    napi_value keys;
    uint32_t count = 0;
    aither_shim_entry *entries = NULL;

    if (napi_get_all_property_names(
            env,
            input,
            napi_key_own_only,
            napi_key_enumerable,
            napi_key_numbers_to_strings,
            &keys) != napi_ok
        || napi_get_array_length(env, keys, &count) != napi_ok) {
        return 0;
    }
    if (count > 0) {
        entries = (aither_shim_entry *)arena_allocate(
            memory,
            (size_t)count * sizeof(*entries)
        );
        if (entries == NULL) {
            return 0;
        }
    }
    out->type = AITHER_SHIM_VALUE_OBJECT;
    out->as.object.entries = entries;
    out->as.object.count = count;
    for (uint32_t index = 0; index < count; index++) {
        napi_value key;
        napi_value value;
        size_t key_length = 0;
        char *key_data;
        aither_shim_value *converted;

        if (napi_get_element(env, keys, index, &key) != napi_ok
            || !get_utf8(env, key, memory, &key_data, &key_length, 1)
            || napi_get_property(env, input, key, &value) != napi_ok) {
            return 0;
        }
        converted = (aither_shim_value *)arena_allocate(memory, sizeof(*converted));
        if (converted == NULL
            || !convert_input(env, value, memory, depth + 1, ancestors, converted)) {
            return 0;
        }
        entries[index].key = key_data;
        entries[index].value = converted;
    }
    return 1;
}

static int convert_input(
    napi_env env,
    napi_value input,
    arena *memory,
    size_t depth,
    napi_value *ancestors,
    aither_shim_value *out
)
{
    napi_valuetype type;

    if (depth > NODE_VALUE_MAX_DEPTH
        || napi_typeof(env, input, &type) != napi_ok) {
        return 0;
    }
    memset(out, 0, sizeof(*out));
    switch (type) {
    case napi_null:
        out->type = AITHER_SHIM_VALUE_NULL;
        return 1;
    case napi_boolean: {
        bool value = false;
        if (napi_get_value_bool(env, input, &value) != napi_ok) {
            return 0;
        }
        out->type = AITHER_SHIM_VALUE_BOOLEAN;
        out->as.boolean = value ? 1 : 0;
        return 1;
    }
    case napi_number:
        out->type = AITHER_SHIM_VALUE_NUMBER;
        return napi_get_value_double(env, input, &out->as.number) == napi_ok
            && isfinite(out->as.number);
    case napi_string: {
        size_t length = 0;
        char *data;
        if (!get_utf8(env, input, memory, &data, &length, 0)) {
            return 0;
        }
        out->type = AITHER_SHIM_VALUE_STRING;
        out->as.string.data = data;
        out->as.string.length = length;
        return 1;
    }
    case napi_object: {
        bool is_array = false;
        for (size_t index = 0; index < depth; index++) {
            bool same = false;
            if (napi_strict_equals(env, input, ancestors[index], &same) != napi_ok || same) {
                return 0;
            }
        }
        ancestors[depth] = input;
        if (napi_is_array(env, input, &is_array) != napi_ok) {
            return 0;
        }
        return is_array
            ? convert_array(env, input, memory, depth, ancestors, out)
            : convert_object(env, input, memory, depth, ancestors, out);
    }
    default:
        return 0;
    }
}

static int convert_output(napi_env env, const aither_shim_value *input, napi_value *out);

static int convert_output_array(
    napi_env env,
    const aither_shim_value *input,
    napi_value *out
)
{
    napi_value array;
    if (input->as.array.count > UINT32_MAX
        || napi_create_array_with_length(env, input->as.array.count, &array) != napi_ok) {
        return 0;
    }
    for (size_t index = 0; index < input->as.array.count; index++) {
        napi_value item;
        if (!convert_output(env, &input->as.array.values[index], &item)
            || napi_set_element(env, array, (uint32_t)index, item) != napi_ok) {
            return 0;
        }
    }
    *out = array;
    return 1;
}

static int convert_output_object(
    napi_env env,
    const aither_shim_value *input,
    napi_value *out
)
{
    napi_value object;
    if (napi_create_object(env, &object) != napi_ok) {
        return 0;
    }
    for (size_t index = 0; index < input->as.object.count; index++) {
        const aither_shim_entry *entry = &input->as.object.entries[index];
        napi_value key;
        napi_value value;
        if (napi_create_string_utf8(env, entry->key, NAPI_AUTO_LENGTH, &key) != napi_ok
            || !convert_output(env, entry->value, &value)
            || napi_set_property(env, object, key, value) != napi_ok) {
            return 0;
        }
    }
    *out = object;
    return 1;
}

static int convert_output(napi_env env, const aither_shim_value *input, napi_value *out)
{
    switch (input->type) {
    case AITHER_SHIM_VALUE_NULL:
        return napi_get_null(env, out) == napi_ok;
    case AITHER_SHIM_VALUE_BOOLEAN:
        return napi_get_boolean(env, input->as.boolean != 0, out) == napi_ok;
    case AITHER_SHIM_VALUE_NUMBER:
        return napi_create_double(env, input->as.number, out) == napi_ok;
    case AITHER_SHIM_VALUE_STRING:
        return napi_create_string_utf8(
            env,
            input->as.string.data,
            input->as.string.length,
            out
        ) == napi_ok;
    case AITHER_SHIM_VALUE_ARRAY:
        return convert_output_array(env, input, out);
    case AITHER_SHIM_VALUE_OBJECT:
        return convert_output_object(env, input, out);
    default:
        return 0;
    }
}

static runtime_handle *unwrap_handle(napi_env env, napi_value value)
{
    runtime_handle *handle = NULL;
    if (napi_unwrap(env, value, (void **)&handle) != napi_ok
        || handle == NULL
        || handle->shim == NULL
        || handle->closing) {
        throw_error(env, "Runtime handle is closed", "RUNTIME_CLOSED");
        return NULL;
    }
    return handle;
}

static void remove_token(runtime_handle *handle, cancellation_token *token)
{
    cancellation_token **current = &handle->tokens;
    while (*current != NULL) {
        if (*current == token) {
            *current = token->next;
            token->next = NULL;
            return;
        }
        current = &(*current)->next;
    }
}

static void release_tokens_after_shim_destroy(runtime_handle *handle)
{
    cancellation_token *token = handle->tokens;
    handle->tokens = NULL;
    while (token != NULL) {
        cancellation_token *next = token->next;
        token->owner = NULL;
        token->registered = 0;
        token->next = NULL;
        aither_transport_cancel_token_destroy(token->native_token);
        token->native_token = NULL;
        if (token->finalized) {
            free(token);
        }
        token = next;
    }
}

static void finalize_handle(napi_env env, void *data, void *hint)
{
    runtime_handle *handle = (runtime_handle *)data;
    (void)env;
    (void)hint;
    if (handle != NULL) {
        aither_shim_destroy(handle->shim);
        release_tokens_after_shim_destroy(handle);
        free(handle);
    }
}

static void finalize_token(napi_env env, void *data, void *hint)
{
    cancellation_token *token = (cancellation_token *)data;
    (void)env;
    (void)hint;
    if (token != NULL) {
        if (token->registered && token->owner != NULL) {
            token->finalized = 1;
            return;
        }
        if (token->owner != NULL) {
            remove_token(token->owner, token);
        }
        aither_transport_cancel_token_destroy(token->native_token);
        free(token);
    }
}

static napi_value create_runtime(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_value options;
    napi_value bootstrap_value;
    napi_value lua_value;
    napi_value cpath_value;
    napi_value config_value;
    napi_valuetype type;
    arena memory = { 0 };
    char *bootstrap_path = NULL;
    char *lua_path = NULL;
    char *lua_cpath = NULL;
    size_t path_length = 0;
    aither_shim_value host_configuration = { 0 };
    napi_value ancestors[NODE_VALUE_MAX_DEPTH + 1] = { 0 };
    aither_shim_options shim_options = { 0 };
    aither_shim_error shim_error = { 0 };
    aither_shim *shim = NULL;
    runtime_handle *handle = NULL;
    napi_value result;

    if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc != 1
        || napi_typeof(env, argv[0], &type) != napi_ok || type != napi_object) {
        throw_type_error(env, "create requires an options object");
        return NULL;
    }
    options = argv[0];
    if (!get_property(env, options, "bootstrapPath", &bootstrap_value)
        || !get_property(env, options, "luaPath", &lua_value)
        || !get_property(env, options, "luaCPath", &cpath_value)
        || !get_property(env, options, "hostConfiguration", &config_value)
        || napi_typeof(env, bootstrap_value, &type) != napi_ok || type != napi_string
        || napi_typeof(env, lua_value, &type) != napi_ok || type != napi_string
        || napi_typeof(env, cpath_value, &type) != napi_ok || type != napi_string
        || !get_utf8(env, bootstrap_value, &memory, &bootstrap_path, &path_length, 1)
        || !get_utf8(env, lua_value, &memory, &lua_path, &path_length, 1)
        || !get_utf8(env, cpath_value, &memory, &lua_cpath, &path_length, 1)
        || !convert_input(
            env,
            config_value,
            &memory,
            0,
            ancestors,
            &host_configuration
        )
        || host_configuration.type != AITHER_SHIM_VALUE_OBJECT) {
        arena_clear(&memory);
        if (!memory.out_of_memory) {
            throw_type_error(
                env,
                "create requires UTF-8 paths and an object hostConfiguration"
            );
        } else {
            throw_error(env, "Could not convert Node values to Shim values", "OUT_OF_MEMORY");
        }
        return NULL;
    }

    shim_options.struct_size = sizeof(shim_options);
    shim_options.bootstrap_path = bootstrap_path;
    shim_options.lua_path = lua_path;
    shim_options.lua_cpath = lua_cpath;
    shim_options.host_config = &host_configuration;
    shim_error.code = AITHER_SHIM_OK;
    if (aither_shim_create(&shim_options, &shim, &shim_error) != AITHER_SHIM_OK) {
        arena_clear(&memory);
        throw_shim_error(env, "create", &shim_error);
        aither_shim_error_clear(&shim_error);
        return NULL;
    }
    aither_shim_error_clear(&shim_error);
    arena_clear(&memory);

    handle = (runtime_handle *)calloc(1, sizeof(*handle));
    if (handle == NULL || napi_create_object(env, &result) != napi_ok) {
        aither_shim_destroy(shim);
        free(handle);
        throw_error(env, "Could not allocate a Runtime handle", "OUT_OF_MEMORY");
        return NULL;
    }
    handle->shim = shim;
    if (napi_wrap(env, result, handle, finalize_handle, NULL, NULL) != napi_ok) {
        finalize_handle(env, handle, NULL);
        throw_error(env, "Could not wrap the Runtime handle", "RUNTIME_ERROR");
        return NULL;
    }
    return result;
}

static bool invoke_returns_value(const invoke_work *work)
{
    return strcmp(work->method, "start") != 0
        && strcmp(work->method, "stop") != 0;
}

static void execute_invoke(napi_env env, void *data)
{
    invoke_work *work = (invoke_work *)data;
    aither_shim_value *result = invoke_returns_value(work)
        ? &work->result
        : NULL;
    (void)env;
    work->status = aither_shim_invoke(
        work->handle->shim,
        work->method,
        &work->arguments,
        result,
        &work->error
    );
}

static void complete_invoke(napi_env env, napi_status status, void *data)
{
    invoke_work *work = (invoke_work *)data;
    napi_value value;

    work->handle->pending_work--;
    if (status != napi_ok) {
        napi_value message;
        napi_value error;
        napi_value code;
        napi_create_string_utf8(env, "Native Runtime invocation was cancelled", NAPI_AUTO_LENGTH, &message);
        napi_create_error(env, NULL, message, &error);
        napi_create_string_utf8(env, "NATIVE_WORK_CANCELLED", NAPI_AUTO_LENGTH, &code);
        napi_set_named_property(env, error, "code", code);
        napi_reject_deferred(env, work->deferred, error);
    } else if (work->status != AITHER_SHIM_OK) {
        char message[1024];
        const char *detail = work->error.message == NULL
            ? aither_shim_status_name(work->status)
            : work->error.message;
        (void)snprintf(message, sizeof(message), "Aither invoke failed: %s", detail);
        napi_create_string_utf8(env, message, NAPI_AUTO_LENGTH, &value);
        napi_value error;
        napi_value code;
        napi_create_error(env, NULL, value, &error);
        napi_create_string_utf8(env, status_code(work->status), NAPI_AUTO_LENGTH, &code);
        napi_set_named_property(env, error, "code", code);
        napi_reject_deferred(env, work->deferred, error);
    } else if (!invoke_returns_value(work)) {
        napi_get_undefined(env, &value);
        napi_resolve_deferred(env, work->deferred, value);
    } else if (convert_output(env, &work->result, &value)) {
        napi_resolve_deferred(env, work->deferred, value);
    } else {
        napi_create_string_utf8(
            env,
            "Could not convert Shim result to a Node value",
            NAPI_AUTO_LENGTH,
            &value
        );
        napi_value error;
        napi_value code;
        napi_create_error(env, NULL, value, &error);
        napi_create_string_utf8(env, "INVALID_RESPONSE", NAPI_AUTO_LENGTH, &code);
        napi_set_named_property(env, error, "code", code);
        napi_reject_deferred(env, work->deferred, error);
    }

    aither_shim_value_clear(&work->result);
    aither_shim_error_clear(&work->error);
    arena_clear(&work->memory);
    napi_delete_reference(env, work->handle_reference);
    napi_delete_async_work(env, work->work);
    free(work);
}

static void discard_invoke_work(napi_env env, invoke_work *work)
{
    if (work->work != NULL) {
        napi_delete_async_work(env, work->work);
    }
    if (work->handle_reference != NULL) {
        napi_delete_reference(env, work->handle_reference);
    }
    arena_clear(&work->memory);
    free(work);
}

static napi_value invoke_runtime(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value argv[3];
    napi_value promise;
    napi_value method_value;
    napi_value arguments_value;
    napi_value ancestors[NODE_VALUE_MAX_DEPTH + 1] = { 0 };
    napi_valuetype type;
    runtime_handle *handle;
    invoke_work *work;
    size_t method_length = 0;
    napi_value resource_name;

    if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc != 3) {
        throw_type_error(env, "invoke requires a Runtime handle, method, and argument array");
        return NULL;
    }
    handle = unwrap_handle(env, argv[0]);
    if (handle == NULL) {
        return NULL;
    }
    method_value = argv[1];
    arguments_value = argv[2];
    bool is_array = false;
    if (napi_typeof(env, method_value, &type) != napi_ok || type != napi_string
        || napi_is_array(env, arguments_value, &is_array) != napi_ok || !is_array) {
        throw_type_error(env, "invoke method must be a string and args must be an array");
        return NULL;
    }

    work = (invoke_work *)calloc(1, sizeof(*work));
    if (work == NULL) {
        throw_error(env, "Could not allocate an invocation", "OUT_OF_MEMORY");
        return NULL;
    }
    work->env = env;
    work->handle = handle;
    if (!get_utf8(
            env,
            method_value,
            &work->memory,
            &work->method,
            &method_length,
            1
        )
        || method_length == 0
        || !convert_input(
            env,
            arguments_value,
            &work->memory,
            0,
            ancestors,
            &work->arguments
        )
        || work->arguments.type != AITHER_SHIM_VALUE_ARRAY) {
        int out_of_memory = work->memory.out_of_memory;
        arena_clear(&work->memory);
        free(work);
        if (!out_of_memory) {
            throw_type_error(env, "invoke requires a non-empty method and serializable args");
        } else {
            throw_error(env, "Could not convert Node values to Shim values", "OUT_OF_MEMORY");
        }
        return NULL;
    }

    if (napi_create_promise(env, &work->deferred, &promise) != napi_ok
        || napi_create_reference(env, argv[0], 1, &work->handle_reference) != napi_ok
        || napi_create_string_utf8(env, "Aither Runtime invocation", NAPI_AUTO_LENGTH, &resource_name) != napi_ok
        || napi_create_async_work(
            env,
            NULL,
            resource_name,
            execute_invoke,
            complete_invoke,
            work,
            &work->work
        ) != napi_ok) {
        discard_invoke_work(env, work);
        throw_error(env, "Could not queue a Runtime invocation", "RUNTIME_ERROR");
        return NULL;
    }
    handle->pending_work++;
    if (napi_queue_async_work(env, work->work) != napi_ok) {
        handle->pending_work--;
        discard_invoke_work(env, work);
        throw_error(env, "Could not queue a Runtime invocation", "RUNTIME_ERROR");
        return NULL;
    }
    return promise;
}

static void execute_destroy(napi_env env, void *data)
{
    destroy_work *work = (destroy_work *)data;
    (void)env;
    aither_shim_destroy(work->handle->shim);
    work->handle->shim = NULL;
}

static void complete_destroy(napi_env env, napi_status status, void *data)
{
    destroy_work *work = (destroy_work *)data;
    if (status == napi_ok) {
        release_tokens_after_shim_destroy(work->handle);
        napi_value undefined;
        napi_get_undefined(env, &undefined);
        napi_resolve_deferred(env, work->deferred, undefined);
    } else {
        work->handle->closing = 0;
        napi_value message;
        napi_value error;
        napi_create_string_utf8(env, "Native Runtime destruction was cancelled", NAPI_AUTO_LENGTH, &message);
        napi_create_error(env, NULL, message, &error);
        napi_reject_deferred(env, work->deferred, error);
    }
    napi_delete_reference(env, work->handle_reference);
    napi_delete_async_work(env, work->work);
    free(work);
}

static void discard_destroy_work(napi_env env, destroy_work *work)
{
    if (work->work != NULL) {
        napi_delete_async_work(env, work->work);
    }
    if (work->handle_reference != NULL) {
        napi_delete_reference(env, work->handle_reference);
    }
    free(work);
}

static napi_value destroy_runtime(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_value promise;
    napi_value resource_name;
    runtime_handle *handle;
    destroy_work *work;

    if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc != 1) {
        throw_type_error(env, "destroy requires a Runtime handle");
        return NULL;
    }
    handle = unwrap_handle(env, argv[0]);
    if (handle == NULL) {
        return NULL;
    }
    if (handle->pending_work != 0) {
        throw_error(env, "Runtime still has native work in flight", "RUNTIME_BUSY");
        return NULL;
    }
    handle->closing = 1;
    work = (destroy_work *)calloc(1, sizeof(*work));
    if (work == NULL) {
        handle->closing = 0;
        throw_error(env, "Could not allocate Runtime destruction work", "OUT_OF_MEMORY");
        return NULL;
    }
    work->env = env;
    work->handle = handle;
    if (napi_create_promise(env, &work->deferred, &promise) != napi_ok
        || napi_create_reference(env, argv[0], 1, &work->handle_reference) != napi_ok
        || napi_create_string_utf8(env, "Aither Runtime destruction", NAPI_AUTO_LENGTH, &resource_name) != napi_ok
        || napi_create_async_work(
            env,
            NULL,
            resource_name,
            execute_destroy,
            complete_destroy,
            work,
            &work->work
        ) != napi_ok
        || napi_queue_async_work(env, work->work) != napi_ok) {
        handle->closing = 0;
        discard_destroy_work(env, work);
        throw_error(env, "Could not queue Runtime destruction", "RUNTIME_ERROR");
        return NULL;
    }
    return promise;
}

static cancellation_token *unwrap_token(napi_env env, napi_value value)
{
    cancellation_token *token = NULL;
    if (napi_unwrap(env, value, (void **)&token) != napi_ok || token == NULL
        || token->native_token == NULL) {
        throw_type_error(env, "Expected a live cancellation token");
        return NULL;
    }
    return token;
}

static napi_value create_cancellation_token(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    napi_value object;
    napi_value id_value;
    runtime_handle *handle;
    cancellation_token *token;

    if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc != 1) {
        throw_type_error(env, "createCancellationToken requires a Runtime handle");
        return NULL;
    }
    handle = unwrap_handle(env, argv[0]);
    if (handle == NULL) {
        return NULL;
    }
    token = (cancellation_token *)calloc(1, sizeof(*token));
    if (token == NULL) {
        throw_error(env, "Could not allocate a cancellation token", "OUT_OF_MEMORY");
        return NULL;
    }
    token->native_token = aither_transport_cancel_token_create();
    if (token->native_token == NULL) {
        free(token);
        throw_error(env, "Could not allocate a native cancellation token", "OUT_OF_MEMORY");
        return NULL;
    }
    token->owner = handle;
    handle->next_token_id++;
    if (handle->next_token_id == 0) {
        handle->next_token_id++;
    }
    token->id = handle->next_token_id;
    if (napi_create_object(env, &object) != napi_ok
        || napi_create_uint32(env, token->id, &id_value) != napi_ok
        || napi_set_named_property(env, object, "id", id_value) != napi_ok
        || napi_wrap(env, object, token, finalize_token, NULL, NULL) != napi_ok) {
        finalize_token(env, token, NULL);
        throw_error(env, "Could not create a cancellation token", "RUNTIME_ERROR");
        return NULL;
    }
    token->next = handle->tokens;
    handle->tokens = token;
    return object;
}

static int invoke_cancel_method(
    napi_env env,
    runtime_handle *handle,
    uint32_t token_id,
    aither_transport_cancel_token *token,
    int register_token
)
{
    aither_shim_value values[2] = { 0 };
    aither_shim_value arguments = { 0 };
    aither_shim_error error = { 0 };
    const char *method;
    aither_shim_status status;

    values[0].type = AITHER_SHIM_VALUE_NUMBER;
    values[0].as.number = (double)token_id;
    arguments.type = AITHER_SHIM_VALUE_ARRAY;
    arguments.as.array.values = values;
    arguments.as.array.count = 1;
    if (register_token) {
        values[1].type = AITHER_SHIM_VALUE_LIGHTUSERDATA;
        values[1].as.lightuserdata = token;
        arguments.as.array.count = 2;
        method = "register_stream_cancel_token";
    } else {
        method = "unregister_stream_cancel_token";
    }
    status = aither_shim_invoke(handle->shim, method, &arguments, NULL, &error);
    if (status != AITHER_SHIM_OK) {
        /* The Shim message already leads with the method name. */
        throw_shim_error(env, "invoke", &error);
    }
    aither_shim_error_clear(&error);
    return status == AITHER_SHIM_OK;
}

static napi_value register_cancellation_token(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value argv[3];
    runtime_handle *handle;
    cancellation_token *token;
    uint32_t id;

    if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc != 3) {
        throw_type_error(env, "registerCancellationToken requires a handle, id, and token");
        return NULL;
    }
    handle = unwrap_handle(env, argv[0]);
    token = unwrap_token(env, argv[2]);
    if (handle == NULL || token == NULL) {
        return NULL;
    }
    if (token->owner != handle
        || napi_get_value_uint32(env, argv[1], &id) != napi_ok
        || id != token->id
        || token->registered
        || handle->pending_work != 0) {
        throw_type_error(env, "Cancellation token is invalid or Runtime is busy");
        return NULL;
    }
    if (!invoke_cancel_method(env, handle, id, token->native_token, 1)) {
        return NULL;
    }
    token->registered = 1;
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    return undefined;
}

static napi_value unregister_cancellation_token(napi_env env, napi_callback_info info)
{
    size_t argc = 3;
    napi_value argv[3];
    runtime_handle *handle;
    cancellation_token *token;
    uint32_t id;

    if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc != 3) {
        throw_type_error(env, "unregisterCancellationToken requires a handle, id, and token");
        return NULL;
    }
    handle = unwrap_handle(env, argv[0]);
    token = unwrap_token(env, argv[2]);
    if (handle == NULL || token == NULL) {
        return NULL;
    }
    if (napi_get_value_uint32(env, argv[1], &id) != napi_ok
        || id == 0
        || token->owner != handle
        || token->id != id
        || !token->registered
        || handle->pending_work != 0) {
        throw_type_error(env, "Cancellation token id is invalid or Runtime is busy");
        return NULL;
    }
    if (!invoke_cancel_method(env, handle, id, NULL, 0)) {
        return NULL;
    }
    token->registered = 0;
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    return undefined;
}

static napi_value cancel_cancellation_token(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    cancellation_token *token;

    if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc != 1) {
        throw_type_error(env, "cancelCancellationToken requires a token");
        return NULL;
    }
    token = unwrap_token(env, argv[0]);
    if (token == NULL) {
        return NULL;
    }
    aither_transport_cancel_token_request(token->native_token);
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    return undefined;
}

static napi_value destroy_cancellation_token(napi_env env, napi_callback_info info)
{
    size_t argc = 1;
    napi_value argv[1];
    cancellation_token *token = NULL;

    if (napi_get_cb_info(env, info, &argc, argv, NULL, NULL) != napi_ok || argc != 1) {
        throw_type_error(env, "destroyCancellationToken requires a token");
        return NULL;
    }
    if (napi_unwrap(env, argv[0], (void **)&token) != napi_ok || token == NULL) {
        throw_type_error(env, "Expected a cancellation token");
        return NULL;
    }
    if (token->registered) {
        throw_error(env, "Cancellation token must be unregistered before destruction", "TOKEN_REGISTERED");
        return NULL;
    }
    if (napi_remove_wrap(env, argv[0], (void **)&token) != napi_ok) {
        throw_error(env, "Could not release cancellation token", "RUNTIME_ERROR");
        return NULL;
    }
    finalize_token(env, token, NULL);
    napi_value undefined;
    napi_get_undefined(env, &undefined);
    return undefined;
}

static napi_value initialize(napi_env env, napi_value exports)
{
    napi_property_descriptor properties[] = {
        { "create", NULL, create_runtime, NULL, NULL, NULL, napi_default, NULL },
        { "invoke", NULL, invoke_runtime, NULL, NULL, NULL, napi_default, NULL },
        { "destroy", NULL, destroy_runtime, NULL, NULL, NULL, napi_default, NULL },
        { "createCancellationToken", NULL, create_cancellation_token, NULL, NULL, NULL, napi_default, NULL },
        { "registerCancellationToken", NULL, register_cancellation_token, NULL, NULL, NULL, napi_default, NULL },
        { "unregisterCancellationToken", NULL, unregister_cancellation_token, NULL, NULL, NULL, napi_default, NULL },
        { "cancelCancellationToken", NULL, cancel_cancellation_token, NULL, NULL, NULL, napi_default, NULL },
        { "destroyCancellationToken", NULL, destroy_cancellation_token, NULL, NULL, NULL, napi_default, NULL }
    };
    if (napi_define_properties(
            env,
            exports,
            sizeof(properties) / sizeof(properties[0]),
            properties) != napi_ok) {
        return NULL;
    }
    return exports;
}

NAPI_MODULE(NODE_GYP_MODULE_NAME, initialize)
