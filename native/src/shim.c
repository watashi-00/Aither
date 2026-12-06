#include "aither/shim.h"

#include <lauxlib.h>
#include <lua.h>
#include <lualib.h>

#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define AITHER_SHIM_MAX_VALUE_DEPTH 64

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

    free(error->message);
    error->message = NULL;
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

    error->message = (char *)malloc(length + 1);
    if (error->message == NULL) {
        error->code = AITHER_SHIM_OUT_OF_MEMORY;
        return AITHER_SHIM_OUT_OF_MEMORY;
    }
    if (length > 0) {
        memcpy(error->message, message, length);
    }
    error->message[length] = '\0';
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

    size_t length = operation_length + message_length + 2;
    char *full_message = (char *)malloc(length + 1);
    if (full_message == NULL) {
        return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }
    memcpy(full_message, operation, operation_length);
    full_message[operation_length] = ':';
    full_message[operation_length + 1] = ' ';
    memcpy(full_message + operation_length + 2, message, message_length);
    full_message[length] = '\0';

    aither_shim_status status = set_error(error, AITHER_SHIM_LUA_ERROR, full_message, length);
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

static aither_shim_status push_value(
    lua_State *state,
    const aither_shim_value *value,
    size_t depth,
    aither_shim_error *error
)
{
    if (value == NULL || depth > AITHER_SHIM_MAX_VALUE_DEPTH) {
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "value is null or nested too deeply"
        );
    }

    switch (value->type) {
    case AITHER_SHIM_VALUE_NULL:
        lua_pushnil(state);
        return AITHER_SHIM_OK;
    case AITHER_SHIM_VALUE_BOOLEAN:
        if (value->as.boolean != 0 && value->as.boolean != 1) {
            return set_error_text(
                error,
                AITHER_SHIM_INVALID_ARGUMENT,
                "boolean values must be zero or one"
            );
        }
        lua_pushboolean(state, value->as.boolean);
        return AITHER_SHIM_OK;
    case AITHER_SHIM_VALUE_NUMBER:
        if (!isfinite(value->as.number)) {
            return set_error_text(
                error,
                AITHER_SHIM_INVALID_ARGUMENT,
                "numbers must be finite"
            );
        }
        lua_pushnumber(state, (lua_Number)value->as.number);
        return AITHER_SHIM_OK;
    case AITHER_SHIM_VALUE_LIGHTUSERDATA:
        if (value->as.lightuserdata == NULL) {
            return set_error_text(
                error,
                AITHER_SHIM_INVALID_ARGUMENT,
                "light userdata value must not be null"
            );
        }
        lua_pushlightuserdata(state, value->as.lightuserdata);
        return AITHER_SHIM_OK;
    case AITHER_SHIM_VALUE_STRING:
        if ((value->as.string.data == NULL && value->as.string.length != 0)
            || value->as.string.length > (size_t)LUA_MAXINTEGER) {
            return set_error_text(
                error,
                AITHER_SHIM_INVALID_ARGUMENT,
                "string value is invalid"
            );
        }
        lua_pushlstring(
            state,
            value->as.string.data == NULL ? "" : value->as.string.data,
            value->as.string.length
        );
        return AITHER_SHIM_OK;
    case AITHER_SHIM_VALUE_ARRAY:
        if (value->as.array.count > INT_MAX
            || (value->as.array.count > 0 && value->as.array.values == NULL)) {
            return set_error_text(
                error,
                AITHER_SHIM_INVALID_ARGUMENT,
                "array value is invalid"
            );
        }
        lua_createtable(state, (int)value->as.array.count, 0);
        lua_createtable(state, 0, 1);
        lua_pushboolean(state, 1);
        lua_setfield(state, -2, "__aither_array");
        lua_setmetatable(state, -2);
        for (size_t index = 0; index < value->as.array.count; index++) {
            aither_shim_status status = push_value(
                state,
                &value->as.array.values[index],
                depth + 1,
                error
            );
            if (status != AITHER_SHIM_OK) {
                return status;
            }
            lua_rawseti(state, -2, (lua_Integer)(index + 1));
        }
        return AITHER_SHIM_OK;
    case AITHER_SHIM_VALUE_OBJECT:
        if (value->as.object.count > INT_MAX
            || (value->as.object.count > 0 && value->as.object.entries == NULL)) {
            return set_error_text(
                error,
                AITHER_SHIM_INVALID_ARGUMENT,
                "object value is invalid"
            );
        }
        for (size_t index = 0; index < value->as.object.count; index++) {
            const aither_shim_entry *entry = &value->as.object.entries[index];
            if (entry->key == NULL || entry->value == NULL) {
                return set_error_text(
                    error,
                    AITHER_SHIM_INVALID_ARGUMENT,
                    "object entries require keys and values"
                );
            }
            for (size_t other = 0; other < index; other++) {
                if (strcmp(entry->key, value->as.object.entries[other].key) == 0) {
                    return set_error_text(
                        error,
                        AITHER_SHIM_INVALID_ARGUMENT,
                        "object contains duplicate keys"
                    );
                }
            }
        }

        lua_createtable(state, 0, (int)value->as.object.count);
        for (size_t index = 0; index < value->as.object.count; index++) {
            const aither_shim_entry *entry = &value->as.object.entries[index];
            lua_pushstring(state, entry->key);
            aither_shim_status status = push_value(
                state,
                entry->value,
                depth + 1,
                error
            );
            if (status != AITHER_SHIM_OK) {
                return status;
            }
            lua_settable(state, -3);
        }
        return AITHER_SHIM_OK;
    default:
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "value has an unsupported type"
        );
    }
}

static aither_shim_status push_host_config(
    lua_State *state,
    const aither_shim_value *config,
    aither_shim_error *error
)
{
    if (config == NULL) {
        lua_createtable(state, 0, 0);
        return AITHER_SHIM_OK;
    }
    if (config->type != AITHER_SHIM_VALUE_OBJECT) {
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "host configuration root must be an object"
        );
    }
    return push_value(state, config, 0, error);
}

static char *copy_string(const char *data, size_t length)
{
    if (length == SIZE_MAX) {
        return NULL;
    }
    char *copy = (char *)malloc(length + 1);
    if (copy == NULL) {
        return NULL;
    }
    if (length > 0) {
        memcpy(copy, data, length);
    }
    copy[length] = '\0';
    return copy;
}

void aither_shim_value_clear(aither_shim_value *value)
{
    if (value == NULL) {
        return;
    }

    switch (value->type) {
    case AITHER_SHIM_VALUE_STRING:
        free((void *)value->as.string.data);
        break;
    case AITHER_SHIM_VALUE_ARRAY:
        for (size_t index = 0; index < value->as.array.count; index++) {
            aither_shim_value_clear((aither_shim_value *)&value->as.array.values[index]);
        }
        free((void *)value->as.array.values);
        break;
    case AITHER_SHIM_VALUE_OBJECT:
        for (size_t index = 0; index < value->as.object.count; index++) {
            const aither_shim_entry *entry = &value->as.object.entries[index];
            free((void *)entry->key);
            aither_shim_value_clear((aither_shim_value *)entry->value);
            free((void *)entry->value);
        }
        free((void *)value->as.object.entries);
        break;
    default:
        break;
    }
    memset(value, 0, sizeof(*value));
    value->type = AITHER_SHIM_VALUE_NULL;
}

static aither_shim_status table_shape(
    lua_State *state,
    int index,
    size_t *out_count,
    int *out_is_array,
    aither_shim_error *error
)
{
    index = lua_absindex(state, index);
    int marked_array = 0;
    if (lua_getmetatable(state, index)) {
        lua_getfield(state, -1, "__aither_array");
        marked_array = lua_toboolean(state, -1);
        lua_pop(state, 2);
    }

    size_t count = 0;
    size_t max_index = 0;
    int only_positive_integer_keys = 1;
    int only_string_keys = 1;

    lua_pushnil(state);
    while (lua_next(state, index) != 0) {
        if (count == SIZE_MAX) {
            lua_pop(state, 2);
            return set_error_text(
                error,
                AITHER_SHIM_INVALID_RESPONSE,
                "Lua table has too many entries"
            );
        }
        count++;

        if (lua_isinteger(state, -2)) {
            lua_Integer key = lua_tointeger(state, -2);
            only_string_keys = 0;
            if (key < 1 || (uintmax_t)key > (uintmax_t)SIZE_MAX) {
                only_positive_integer_keys = 0;
            } else if ((size_t)key > max_index) {
                max_index = (size_t)key;
            }
        } else {
            only_positive_integer_keys = 0;
            if (lua_type(state, -2) != LUA_TSTRING) {
                only_string_keys = 0;
            }
        }
        lua_pop(state, 1);
    }

    int dense_array = only_positive_integer_keys && count == max_index;
    if (marked_array && !dense_array) {
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua array is not dense"
        );
    }
    if (marked_array || (count > 0 && dense_array)) {
        *out_is_array = 1;
        *out_count = count;
        return AITHER_SHIM_OK;
    }
    if (only_string_keys) {
        *out_is_array = 0;
        *out_count = count;
        return AITHER_SHIM_OK;
    }

    return set_error_text(
        error,
        AITHER_SHIM_INVALID_RESPONSE,
        "Lua table must be a dense array or a string-keyed object"
    );
}

static aither_shim_status read_lua_value(
    lua_State *state,
    int index,
    aither_shim_value *out_value,
    size_t depth,
    aither_shim_error *error
)
{
    if (depth > AITHER_SHIM_MAX_VALUE_DEPTH) {
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua result is nested too deeply"
        );
    }

    index = lua_absindex(state, index);
    memset(out_value, 0, sizeof(*out_value));
    switch (lua_type(state, index)) {
    case LUA_TNIL:
        out_value->type = AITHER_SHIM_VALUE_NULL;
        return AITHER_SHIM_OK;
    case LUA_TBOOLEAN:
        out_value->type = AITHER_SHIM_VALUE_BOOLEAN;
        out_value->as.boolean = lua_toboolean(state, index) ? 1 : 0;
        return AITHER_SHIM_OK;
    case LUA_TNUMBER: {
        int is_number = 0;
        lua_Number number = lua_tonumberx(state, index, &is_number);
        if (!is_number || !isfinite((double)number)) {
            return set_error_text(
                error,
                AITHER_SHIM_INVALID_RESPONSE,
                "Lua returned a non-finite number"
            );
        }
        out_value->type = AITHER_SHIM_VALUE_NUMBER;
        out_value->as.number = (double)number;
        return AITHER_SHIM_OK;
    }
    case LUA_TSTRING: {
        size_t length = 0;
        const char *string = lua_tolstring(state, index, &length);
        char *copy = copy_string(string, length);
        if (copy == NULL) {
            return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        }
        out_value->type = AITHER_SHIM_VALUE_STRING;
        out_value->as.string.data = copy;
        out_value->as.string.length = length;
        return AITHER_SHIM_OK;
    }
    case LUA_TTABLE: {
        size_t count = 0;
        int is_array = 0;
        aither_shim_status status = table_shape(
            state,
            index,
            &count,
            &is_array,
            error
        );
        if (status != AITHER_SHIM_OK) {
            return status;
        }
        if (is_array) {
            if (count > SIZE_MAX / sizeof(aither_shim_value)) {
                return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
            }
            aither_shim_value *values = count == 0
                ? NULL
                : (aither_shim_value *)calloc(count, sizeof(*values));
            if (count > 0 && values == NULL) {
                return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
            }
            out_value->type = AITHER_SHIM_VALUE_ARRAY;
            out_value->as.array.values = values;
            out_value->as.array.count = count;
            for (size_t item = 0; item < count; item++) {
                lua_rawgeti(state, index, (lua_Integer)(item + 1));
                status = read_lua_value(state, -1, &values[item], depth + 1, error);
                lua_pop(state, 1);
                if (status != AITHER_SHIM_OK) {
                    return status;
                }
            }
            return AITHER_SHIM_OK;
        }

        if (count > SIZE_MAX / sizeof(aither_shim_entry)) {
            return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        }
        aither_shim_entry *entries = count == 0
            ? NULL
            : (aither_shim_entry *)calloc(count, sizeof(*entries));
        if (count > 0 && entries == NULL) {
            return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        }
        out_value->type = AITHER_SHIM_VALUE_OBJECT;
        out_value->as.object.entries = entries;
        out_value->as.object.count = count;

        size_t entry_index = 0;
        lua_pushnil(state);
        while (lua_next(state, index) != 0) {
            size_t key_length = 0;
            const char *key = lua_tolstring(state, -2, &key_length);
            if (key == NULL || entry_index >= count) {
                lua_pop(state, 2);
                return set_error_text(
                    error,
                    AITHER_SHIM_INVALID_RESPONSE,
                    "Lua object contains a non-string key"
                );
            }
            char *key_copy = copy_string(key, key_length);
            aither_shim_value *value = (aither_shim_value *)calloc(1, sizeof(*value));
            if (key_copy == NULL || value == NULL) {
                free(key_copy);
                free(value);
                lua_pop(state, 2);
                return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
            }
            entries[entry_index].key = key_copy;
            entries[entry_index].value = value;
            status = read_lua_value(state, -1, value, depth + 1, error);
            lua_pop(state, 1);
            if (status != AITHER_SHIM_OK) {
                lua_pop(state, 1);
                return status;
            }
            entry_index++;
        }
        return AITHER_SHIM_OK;
    }
    default:
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua result contains an unsupported type"
        );
    }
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
        return "invalid Lua value";
    case AITHER_SHIM_OUT_OF_MEMORY:
        return "out of memory";
    default:
        return "unknown Shim status";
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
    if (!lua_isfunction(shim->state, -1)) {
        lua_close(shim->state);
        free(shim);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua bootstrap must return a factory function"
        );
    }

    aither_shim_status status = push_host_config(
        shim->state,
        options->host_config,
        out_error
    );
    if (status != AITHER_SHIM_OK) {
        lua_close(shim->state);
        free(shim);
        return status;
    }
    if (lua_pcall(shim->state, 1, 1, 0) != LUA_OK) {
        status = set_lua_error(shim->state, out_error, "Lua bootstrap factory failed");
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
            "Lua bootstrap factory must return a Runtime table"
        );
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

aither_shim_status aither_shim_invoke(
    aither_shim *shim,
    const char *method,
    const aither_shim_value *arguments,
    aither_shim_value *out_result,
    aither_shim_error *out_error
)
{
    aither_shim_error_clear(out_error);
    if (out_result != NULL) {
        memset(out_result, 0, sizeof(*out_result));
        out_result->type = AITHER_SHIM_VALUE_NULL;
    }
    if (shim == NULL || shim->state == NULL
        || method == NULL || method[0] == '\0'
        || (arguments != NULL && arguments->type != AITHER_SHIM_VALUE_ARRAY)
        || (arguments != NULL
            && arguments->as.array.count > (size_t)(INT_MAX - 1))) {
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "invoke requires a valid Shim, method name, and argument array"
        );
    }

    lua_State *state = shim->state;
    reset_stack(state);
    lua_rawgeti(state, LUA_REGISTRYINDEX, shim->runtime_reference);
    if (!lua_istable(state, -1)) {
        reset_stack(state);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua Runtime reference is invalid"
        );
    }

    lua_getfield(state, -1, method);
    if (!lua_isfunction(state, -1)) {
        reset_stack(state);
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "Lua Runtime method is missing or is not callable"
        );
    }
    lua_pushvalue(state, -2);
    lua_remove(state, -3);

    size_t argument_count = arguments == NULL ? 0 : arguments->as.array.count;
    for (size_t index = 0; index < argument_count; index++) {
        aither_shim_status status = push_value(
            state,
            &arguments->as.array.values[index],
            0,
            out_error
        );
        if (status != AITHER_SHIM_OK) {
            reset_stack(state);
            return status;
        }
    }

    if (lua_pcall(
            state,
            (int)argument_count + 1,
            out_result == NULL ? 0 : 1,
            0
        ) != LUA_OK) {
        aither_shim_status status = set_lua_error(state, out_error, method);
        reset_stack(state);
        return status;
    }

    if (out_result != NULL) {
        aither_shim_status status = read_lua_value(
            state,
            -1,
            out_result,
            0,
            out_error
        );
        if (status != AITHER_SHIM_OK) {
            aither_shim_value_clear(out_result);
            reset_stack(state);
            return status;
        }
    }

    reset_stack(state);
    return AITHER_SHIM_OK;
}
