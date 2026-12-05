#include "aither/shim.h"

#include <lauxlib.h>
#include <lua.h>
#include <lualib.h>

#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

struct aither_shim {
    lua_State *state;
    int runtime_reference;
};

static void reset_stack(lua_State *state)
{
    lua_settop(state, 0);
}

void aither_shim_error_clear(aither_shim_error *error)
{
    if (error == NULL) {
        return;
    }

    free(error->message.data);
    error->message.data = NULL;
    error->message.length = 0;
    error->code = AITHER_SHIM_OK;
}

static aither_shim_status set_error(
    aither_shim_error *error,
    aither_shim_status code,
    const char *message,
    size_t length
)
{
    if (error == NULL) {
        return code;
    }

    aither_shim_error_clear(error);
    error->code = code;
    if (message == NULL) {
        return code;
    }
    if (length == SIZE_MAX) {
        error->code = AITHER_SHIM_OUT_OF_MEMORY;
        return AITHER_SHIM_OUT_OF_MEMORY;
    }

    error->message.data = (char *)malloc(length + 1);
    if (error->message.data == NULL) {
        error->code = AITHER_SHIM_OUT_OF_MEMORY;
        return AITHER_SHIM_OUT_OF_MEMORY;
    }
    if (length > 0) {
        memcpy(error->message.data, message, length);
    }
    error->message.data[length] = '\0';
    error->message.length = length;
    return code;
}

static aither_shim_status set_error_text(
    aither_shim_error *error,
    aither_shim_status code,
    const char *message
)
{
    return set_error(error, code, message, message == NULL ? 0 : strlen(message));
}

static aither_shim_status set_lua_error(
    lua_State *state,
    aither_shim_error *error,
    const char *operation
)
{
    size_t message_length = 0;
    const char *message = lua_tolstring(state, -1, &message_length);
    if (message == NULL) {
        message = "Lua operation failed with a non-string error";
        message_length = strlen(message);
    }

    size_t operation_length = strlen(operation);
    if (message_length > SIZE_MAX - 3
        || operation_length > SIZE_MAX - message_length - 3) {
        return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }
    size_t full_length = operation_length + message_length + 2;
    char *full_message = (char *)malloc(full_length + 1);
    if (full_message == NULL) {
        return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }

    memcpy(full_message, operation, operation_length);
    full_message[operation_length] = ':';
    full_message[operation_length + 1] = ' ';
    memcpy(full_message + operation_length + 2, message, message_length);
    full_message[full_length] = '\0';

    aither_shim_status status = set_error(
        error,
        AITHER_SHIM_LUA_ERROR,
        full_message,
        full_length
    );
    free(full_message);
    return status;
}

static void prepend_package_path(lua_State *state, const char *field, const char *prefix)
{
    if (prefix == NULL || prefix[0] == '\0') {
        return;
    }

    lua_getglobal(state, "package");
    lua_getfield(state, -1, field);
    const char *current = lua_tostring(state, -1);
    if (current == NULL) {
        current = "";
    }
    lua_pushfstring(state, "%s;%s", prefix, current);
    lua_setfield(state, -3, field);
    lua_pop(state, 2);
}

static int has_runtime_method(lua_State *state, int runtime_index, const char *name)
{
    lua_getfield(state, runtime_index, name);
    int valid = lua_isfunction(state, -1);
    lua_pop(state, 1);
    return valid;
}

static aither_shim_status begin_runtime_call(
    aither_shim *shim,
    const char *method,
    aither_shim_error *error
)
{
    lua_State *state = shim->state;
    reset_stack(state);
    lua_rawgeti(state, LUA_REGISTRYINDEX, shim->runtime_reference);
    if (!lua_istable(state, -1)) {
        reset_stack(state);
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua bootstrap runtime reference is invalid"
        );
    }

    lua_getfield(state, -1, method);
    if (!lua_isfunction(state, -1)) {
        reset_stack(state);
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua runtime method is missing or is not callable"
        );
    }

    lua_pushvalue(state, -2);
    lua_remove(state, -3);
    return AITHER_SHIM_OK;
}

static aither_shim_status call_runtime_method(
    aither_shim *shim,
    const char *method,
    int argument_count,
    int result_count,
    aither_shim_error *error
)
{
    if (lua_pcall(
            shim->state,
            argument_count + 1,
            result_count,
            0
        ) != LUA_OK) {
        return set_lua_error(shim->state, error, method);
    }
    return AITHER_SHIM_OK;
}

static int copy_lua_string(
    lua_State *state,
    int index,
    aither_shim_string *out_string
)
{
    size_t length = 0;
    if (lua_type(state, index) != LUA_TSTRING) {
        return 0;
    }
    const char *value = lua_tolstring(state, index, &length);
    if (value == NULL || length == SIZE_MAX) {
        return 0;
    }

    char *copy = (char *)malloc(length + 1);
    if (copy == NULL) {
        return -1;
    }
    if (length > 0) {
        memcpy(copy, value, length);
    }
    copy[length] = '\0';

    out_string->data = copy;
    out_string->length = length;
    return 1;
}

static int read_optional_lua_string(
    lua_State *state,
    int table_index,
    const char *field,
    aither_shim_string *out_string
)
{
    lua_getfield(state, table_index, field);
    if (lua_isnil(state, -1)) {
        lua_pop(state, 1);
        return 0;
    }

    int copied = copy_lua_string(state, -1, out_string);
    lua_pop(state, 1);
    return copied;
}

void aither_shim_embedding_clear(aither_shim_embedding *embedding)
{
    if (embedding == NULL) {
        return;
    }

    free(embedding->vector);
    free(embedding->model.data);
    memset(embedding, 0, sizeof(*embedding));
}

void aither_shim_chat_response_clear(aither_shim_chat_response *response)
{
    if (response == NULL) {
        return;
    }

    free(response->role.data);
    free(response->content.data);
    free(response->model.data);
    free(response->finish_reason.data);
    memset(response, 0, sizeof(*response));
}

const char *aither_shim_status_name(aither_shim_status status)
{
    switch (status) {
    case AITHER_SHIM_OK:
        return "ok";
    case AITHER_SHIM_INVALID_ARGUMENT:
        return "invalid argument";
    case AITHER_SHIM_LUA_ERROR:
        return "Lua error";
    case AITHER_SHIM_INVALID_RESPONSE:
        return "invalid Lua runtime response";
    case AITHER_SHIM_OUT_OF_MEMORY:
        return "out of memory";
    default:
        return "unknown shim status";
    }
}

aither_shim_status aither_shim_create(
    const aither_shim_options *options,
    aither_shim **out_shim,
    aither_shim_error *out_error
)
{
    if (out_shim != NULL) {
        *out_shim = NULL;
    }
    aither_shim_error_clear(out_error);

    if (options == NULL
        || out_shim == NULL
        || options->struct_size < sizeof(aither_shim_options)
        || options->bootstrap_path == NULL
        || options->bootstrap_path[0] == '\0') {
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "create requires options, an output handle, and a bootstrap path"
        );
    }

    aither_shim *shim = (aither_shim *)calloc(1, sizeof(*shim));
    if (shim == NULL) {
        return set_error_text(out_error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }

    shim->state = luaL_newstate();
    if (shim->state == NULL) {
        free(shim);
        return set_error_text(out_error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }

    luaL_openlibs(shim->state);
    prepend_package_path(shim->state, "path", options->lua_path);
    prepend_package_path(shim->state, "cpath", options->lua_cpath);

    if (luaL_loadfilex(shim->state, options->bootstrap_path, NULL) != LUA_OK) {
        aither_shim_status status = set_lua_error(
            shim->state,
            out_error,
            "could not load Lua bootstrap"
        );
        lua_close(shim->state);
        free(shim);
        return status;
    }
    if (lua_pcall(shim->state, 0, 1, 0) != LUA_OK) {
        aither_shim_status status = set_lua_error(
            shim->state,
            out_error,
            "Lua bootstrap failed"
        );
        lua_close(shim->state);
        free(shim);
        return status;
    }

    if (!lua_istable(shim->state, -1)) {
        lua_close(shim->state);
        free(shim);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua bootstrap must return a Runtime table"
        );
    }

    const char *required_methods[] = {
        "status",
        "start",
        "stop",
        "embed",
        "chat"
    };
    for (size_t index = 0;
        index < sizeof(required_methods) / sizeof(required_methods[0]);
        index++) {
        if (!has_runtime_method(shim->state, -1, required_methods[index])) {
            lua_close(shim->state);
            free(shim);
            return set_error_text(
                out_error,
                AITHER_SHIM_INVALID_RESPONSE,
                "Lua bootstrap returned a table missing a required Runtime method"
            );
        }
    }

    shim->runtime_reference = luaL_ref(shim->state, LUA_REGISTRYINDEX);
    *out_shim = shim;
    return AITHER_SHIM_OK;
}

void aither_shim_destroy(aither_shim *shim)
{
    if (shim == NULL) {
        return;
    }

    if (shim->state != NULL) {
        lua_close(shim->state);
    }
    free(shim);
}

aither_shim_status aither_shim_start(
    aither_shim *shim,
    aither_shim_error *out_error
)
{
    aither_shim_error_clear(out_error);
    if (shim == NULL || shim->state == NULL) {
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "start requires a valid Shim handle"
        );
    }

    aither_shim_status status = begin_runtime_call(shim, "start", out_error);
    if (status != AITHER_SHIM_OK) {
        return status;
    }
    status = call_runtime_method(shim, "start", 0, 0, out_error);
    reset_stack(shim->state);
    return status;
}

aither_shim_status aither_shim_stop(
    aither_shim *shim,
    aither_shim_error *out_error
)
{
    aither_shim_error_clear(out_error);
    if (shim == NULL || shim->state == NULL) {
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "stop requires a valid Shim handle"
        );
    }

    aither_shim_status status = begin_runtime_call(shim, "stop", out_error);
    if (status != AITHER_SHIM_OK) {
        return status;
    }
    status = call_runtime_method(shim, "stop", 0, 0, out_error);
    reset_stack(shim->state);
    return status;
}

aither_shim_status aither_shim_get_state(
    aither_shim *shim,
    aither_runtime_state *out_state,
    aither_shim_error *out_error
)
{
    aither_shim_error_clear(out_error);
    if (shim == NULL || shim->state == NULL || out_state == NULL) {
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "get_state requires a valid Shim handle and output state"
        );
    }

    aither_shim_status status = begin_runtime_call(shim, "status", out_error);
    if (status != AITHER_SHIM_OK) {
        return status;
    }
    status = call_runtime_method(shim, "status", 0, 1, out_error);
    if (status != AITHER_SHIM_OK) {
        reset_stack(shim->state);
        return status;
    }

    if (lua_type(shim->state, -1) != LUA_TSTRING) {
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Runtime status must be a string"
        );
    }

    const char *state = lua_tostring(shim->state, -1);
    if (strcmp(state, "CREATED") == 0) {
        *out_state = AITHER_RUNTIME_CREATED;
    } else if (strcmp(state, "RUNNING") == 0) {
        *out_state = AITHER_RUNTIME_RUNNING;
    } else if (strcmp(state, "STOPPED") == 0) {
        *out_state = AITHER_RUNTIME_STOPPED;
    } else if (strcmp(state, "FAILED") == 0) {
        *out_state = AITHER_RUNTIME_FAILED;
    } else {
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Runtime returned an unknown state"
        );
    }

    reset_stack(shim->state);
    return AITHER_SHIM_OK;
}

aither_shim_status aither_shim_embed(
    aither_shim *shim,
    const char *input,
    size_t input_length,
    aither_shim_embedding *out_embedding,
    aither_shim_error *out_error
)
{
    aither_shim_error_clear(out_error);
    if (out_embedding != NULL) {
        memset(out_embedding, 0, sizeof(*out_embedding));
    }
    if (shim == NULL || shim->state == NULL || input == NULL
        || out_embedding == NULL) {
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "embed requires a valid Shim handle, input, and output"
        );
    }

    aither_shim_status status = begin_runtime_call(shim, "embed", out_error);
    if (status != AITHER_SHIM_OK) {
        return status;
    }
    lua_pushlstring(shim->state, input, input_length);
    status = call_runtime_method(shim, "embed", 1, 1, out_error);
    if (status != AITHER_SHIM_OK) {
        reset_stack(shim->state);
        return status;
    }

    if (!lua_istable(shim->state, -1)) {
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Runtime embed must return a table"
        );
    }

    int response_index = lua_gettop(shim->state);
    lua_getfield(shim->state, response_index, "vector");
    if (!lua_istable(shim->state, -1)) {
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Embedding response vector must be an array"
        );
    }

    size_t dimensions = lua_rawlen(shim->state, -1);
    if (dimensions == 0
        || dimensions > SIZE_MAX / sizeof(double)
        || dimensions > (size_t)LUA_MAXINTEGER) {
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Embedding response vector has an invalid size"
        );
    }

    out_embedding->vector = (double *)malloc(dimensions * sizeof(double));
    if (out_embedding->vector == NULL) {
        reset_stack(shim->state);
        return set_error_text(out_error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }
    out_embedding->dimensions = dimensions;

    for (size_t index = 0; index < dimensions; index++) {
        lua_rawgeti(shim->state, -1, (lua_Integer)(index + 1));
        int is_number = 0;
        lua_Number value = lua_tonumberx(shim->state, -1, &is_number);
        lua_pop(shim->state, 1);
        if (!is_number || !isfinite((double)value)) {
            aither_shim_embedding_clear(out_embedding);
            reset_stack(shim->state);
            return set_error_text(
                out_error,
                AITHER_SHIM_INVALID_RESPONSE,
                "Embedding response contains a non-numeric vector value"
            );
        }
        out_embedding->vector[index] = (double)value;
    }

    lua_pop(shim->state, 1);
    int copied = read_optional_lua_string(
        shim->state,
        response_index,
        "model",
        &out_embedding->model
    );
    if (copied <= 0) {
        aither_shim_embedding_clear(out_embedding);
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            copied == 0 ? AITHER_SHIM_INVALID_RESPONSE : AITHER_SHIM_OUT_OF_MEMORY,
            copied == 0 ? "Embedding response model must be a string" : NULL
        );
    }

    reset_stack(shim->state);
    return AITHER_SHIM_OK;
}

static int read_nonnegative_integer(
    lua_State *state,
    int table_index,
    const char *field,
    size_t *out_value
)
{
    lua_getfield(state, table_index, field);
    if (lua_isnil(state, -1)) {
        lua_pop(state, 1);
        *out_value = 0;
        return 1;
    }

    int is_integer = 0;
    lua_Integer value = lua_tointegerx(state, -1, &is_integer);
    lua_pop(state, 1);
    if (!is_integer || value < 0 || (uintmax_t)value > (uintmax_t)SIZE_MAX) {
        return 0;
    }
    *out_value = (size_t)value;
    return 1;
}

aither_shim_status aither_shim_chat(
    aither_shim *shim,
    const aither_shim_message *messages,
    size_t message_count,
    aither_shim_chat_response *out_response,
    aither_shim_error *out_error
)
{
    aither_shim_error_clear(out_error);
    if (out_response != NULL) {
        memset(out_response, 0, sizeof(*out_response));
    }
    if (shim == NULL || shim->state == NULL || messages == NULL
        || message_count == 0 || message_count > INT32_MAX
        || out_response == NULL) {
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "chat requires a valid Shim handle, messages, and output"
        );
    }
    for (size_t index = 0; index < message_count; index++) {
        if (messages[index].role == NULL || messages[index].content == NULL) {
            return set_error_text(
                out_error,
                AITHER_SHIM_INVALID_ARGUMENT,
                "chat messages require role and content strings"
            );
        }
    }

    aither_shim_status status = begin_runtime_call(shim, "chat", out_error);
    if (status != AITHER_SHIM_OK) {
        return status;
    }

    lua_createtable(shim->state, (int)message_count, 0);
    for (size_t index = 0; index < message_count; index++) {
        lua_createtable(shim->state, 0, 2);
        lua_pushstring(shim->state, messages[index].role);
        lua_setfield(shim->state, -2, "role");
        lua_pushlstring(
            shim->state,
            messages[index].content,
            messages[index].content_length
        );
        lua_setfield(shim->state, -2, "content");
        lua_rawseti(shim->state, -2, (lua_Integer)(index + 1));
    }

    status = call_runtime_method(shim, "chat", 1, 1, out_error);
    if (status != AITHER_SHIM_OK) {
        reset_stack(shim->state);
        return status;
    }
    if (!lua_istable(shim->state, -1)) {
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Runtime chat must return a table"
        );
    }

    int response_index = lua_gettop(shim->state);
    lua_getfield(shim->state, response_index, "message");
    if (!lua_istable(shim->state, -1)) {
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Chat response message must be a table"
        );
    }

    int message_index = lua_gettop(shim->state);
    int copied = read_optional_lua_string(
        shim->state,
        message_index,
        "role",
        &out_response->role
    );
    if (copied > 0) {
        copied = read_optional_lua_string(
            shim->state,
            message_index,
            "content",
            &out_response->content
        );
    }
    lua_pop(shim->state, 1);
    if (copied <= 0) {
        aither_shim_chat_response_clear(out_response);
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            copied == 0 ? AITHER_SHIM_INVALID_RESPONSE : AITHER_SHIM_OUT_OF_MEMORY,
            copied == 0 ? "Assistant message role and content must be strings" : NULL
        );
    }

    copied = read_optional_lua_string(
        shim->state,
        response_index,
        "model",
        &out_response->model
    );
    if (copied <= 0) {
        aither_shim_chat_response_clear(out_response);
        reset_stack(shim->state);
        return set_error_text(
            out_error,
            copied == 0 ? AITHER_SHIM_INVALID_RESPONSE : AITHER_SHIM_OUT_OF_MEMORY,
            copied == 0 ? "Chat response model must be a string" : NULL
        );
    }

    copied = read_optional_lua_string(
        shim->state,
        response_index,
        "finish_reason",
        &out_response->finish_reason
    );
    if (copied < 0) {
        aither_shim_chat_response_clear(out_response);
        reset_stack(shim->state);
        return set_error_text(out_error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }

    lua_getfield(shim->state, response_index, "usage");
    if (!lua_isnil(shim->state, -1)) {
        if (!lua_istable(shim->state, -1)) {
            aither_shim_chat_response_clear(out_response);
            reset_stack(shim->state);
            return set_error_text(
                out_error,
                AITHER_SHIM_INVALID_RESPONSE,
                "Chat response usage must be a table"
            );
        }

        int usage_index = lua_gettop(shim->state);
        if (!read_nonnegative_integer(
                shim->state,
                usage_index,
                "prompt_tokens",
                &out_response->prompt_tokens
            )
            || !read_nonnegative_integer(
                shim->state,
                usage_index,
                "completion_tokens",
                &out_response->completion_tokens
            )
            || !read_nonnegative_integer(
                shim->state,
                usage_index,
                "total_tokens",
                &out_response->total_tokens
            )) {
            aither_shim_chat_response_clear(out_response);
            reset_stack(shim->state);
            return set_error_text(
                out_error,
                AITHER_SHIM_INVALID_RESPONSE,
                "Chat response usage counts must be non-negative integers"
            );
        }
        out_response->has_usage = 1;
    }

    reset_stack(shim->state);
    return AITHER_SHIM_OK;
}
