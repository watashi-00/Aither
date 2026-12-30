#include "aither/shim.h"

#include <lauxlib.h>
#include <lua.h>
#include <lualib.h>

#include <limits.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef AITHER_SHIM_TESTING
#include "shim_test_api.h"
#endif

#define AITHER_SHIM_MAX_VALUE_DEPTH 64
/* A shared DAG (t = {t, t} repeated) has shallow depth but exponential
   node count; depth alone does not bound conversion work or memory. */
#define AITHER_SHIM_MAX_VALUE_NODES 262144
#define AITHER_SHIM_DEFAULT_MAX_MEMORY_BYTES ((size_t)64 * 1024 * 1024)
#define AITHER_SHIM_DEFAULT_MAX_INSTRUCTIONS UINT64_C(10000000)
#define AITHER_SHIM_INSTRUCTION_INTERVAL 1000
#define AITHER_SHIM_MAX_SAFE_INTEGER 9007199254740991.0

typedef struct {
    size_t bytes_in_use;
    size_t max_bytes;
    int limit_exceeded;
} memory_limit;

struct aither_shim {
    lua_State *state;
    int runtime_reference;
    int invoke_callback_reference;
    memory_limit memory;
    uint64_t max_instructions;
    uint64_t instructions;
};

typedef struct {
    const aither_shim_options *options;
    struct aither_shim *shim;
    aither_shim_error *error;
    aither_shim_status status;
    void (*protected_entry)(void *userdata);
    void *test_userdata;
} create_context;

typedef struct {
    struct aither_shim *shim;
    const char *method;
    const aither_shim_value *arguments;
    size_t argument_count;
    aither_shim_value *result;
    aither_shim_error *error;
    aither_shim_status status;
} invoke_context;

typedef void (*protected_entry_callback)(void *userdata);

static int initialize_runtime_protected(lua_State *state);
static int invoke_protected(lua_State *state);
static void instruction_limit_hook(lua_State *state, lua_Debug *debug);
static aither_shim_status set_error_text(
    aither_shim_error *error,
    aither_shim_status code,
    const char *message
);

static void *bounded_lua_allocator(
    void *userdata,
    void *pointer,
    size_t old_size,
    size_t new_size
)
{
    memory_limit *limit = (memory_limit *)userdata;
    if (pointer == NULL) {
        old_size = 0;
    }
    size_t retained_size = old_size <= limit->bytes_in_use
        ? limit->bytes_in_use - old_size
        : 0;
    if (new_size == 0) {
        free(pointer);
        limit->bytes_in_use = retained_size;
        return NULL;
    }
    if (retained_size > limit->max_bytes
        || new_size > limit->max_bytes - retained_size) {
        limit->limit_exceeded = 1;
        return NULL;
    }

    void *allocation = realloc(pointer, new_size);
    if (allocation != NULL) {
        limit->bytes_in_use = retained_size + new_size;
    }
    return allocation;
}

static aither_shim *shim_from_state(lua_State *state)
{
    return *(aither_shim **)lua_getextraspace(state);
}

static void install_instruction_hook(lua_State *state)
{
    lua_sethook(
        state,
        instruction_limit_hook,
        LUA_MASKCOUNT,
        AITHER_SHIM_INSTRUCTION_INTERVAL
    );
}

static void reset_instruction_budget(aither_shim *shim, lua_State *state)
{
    shim->instructions = 0;
    install_instruction_hook(state);
}

static void instruction_limit_hook(lua_State *state, lua_Debug *debug)
{
    (void)debug;
    aither_shim *shim = shim_from_state(state);
    if (shim == NULL) {
        return;
    }

    shim->instructions += AITHER_SHIM_INSTRUCTION_INTERVAL;
    if (shim->instructions > shim->max_instructions) {
        luaL_error(state, "%s", "limit_exceeded: instructions");
    }
}

static const aither_shim_value *object_field(
    const aither_shim_value *object,
    const char *key
)
{
    if (object == NULL || object->type != AITHER_SHIM_VALUE_OBJECT) {
        return NULL;
    }
    for (size_t index = 0; index < object->as.object.count; index++) {
        const aither_shim_entry *entry = &object->as.object.entries[index];
        if (entry->key != NULL && strcmp(entry->key, key) == 0) {
            return entry->value;
        }
    }
    return NULL;
}

static int parse_limit_number(
    const aither_shim_value *value,
    const char *name,
    double default_value,
    double *out_value,
    aither_shim_error *error
)
{
    if (value == NULL) {
        *out_value = default_value;
        return 1;
    }
    if (value->type != AITHER_SHIM_VALUE_NUMBER
        || !isfinite(value->as.number)
        || value->as.number < 1
        || value->as.number > AITHER_SHIM_MAX_SAFE_INTEGER
        || value->as.number != (double)(uint64_t)value->as.number) {
        char message[128];
        (void)snprintf(message, sizeof(message), "limits.%s must be a positive safe integer", name);
        set_error_text(error, AITHER_SHIM_INVALID_ARGUMENT, message);
        return 0;
    }
    *out_value = value->as.number;
    return 1;
}

static int read_resource_limits(
    const aither_shim_options *options,
    memory_limit *memory,
    uint64_t *max_instructions,
    aither_shim_error *error
)
{
    const aither_shim_value *host_config = options->host_config;
    if (host_config != NULL && host_config->type != AITHER_SHIM_VALUE_OBJECT) {
        set_error_text(
            error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "host configuration root must be an object"
        );
        return 0;
    }

    const aither_shim_value *limits = object_field(host_config, "limits");
    if (limits != NULL && limits->type != AITHER_SHIM_VALUE_OBJECT) {
        set_error_text(error, AITHER_SHIM_INVALID_ARGUMENT, "limits must be a table");
        return 0;
    }
    double max_memory_bytes = 0;
    double max_instruction_count = 0;
    if (!parse_limit_number(
            object_field(limits, "max_memory_bytes"),
            "max_memory_bytes",
            (double)AITHER_SHIM_DEFAULT_MAX_MEMORY_BYTES,
            &max_memory_bytes,
            error
        )
        || !parse_limit_number(
            object_field(limits, "max_instructions_per_call"),
            "max_instructions_per_call",
            (double)AITHER_SHIM_DEFAULT_MAX_INSTRUCTIONS,
            &max_instruction_count,
            error
        )) {
        return 0;
    }
    if (max_memory_bytes > (double)SIZE_MAX) {
        set_error_text(
            error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "limits.max_memory_bytes exceeds the platform limit"
        );
        return 0;
    }

    memory->max_bytes = (size_t)max_memory_bytes;
    *max_instructions = (uint64_t)max_instruction_count;
    return 1;
}

static int coroutine_create_limited(lua_State *state)
{
    luaL_checktype(state, 1, LUA_TFUNCTION);
    aither_shim *shim = shim_from_state(state);
    lua_State *thread = lua_newthread(state);
    *(aither_shim **)lua_getextraspace(thread) = shim;
    lua_pushvalue(state, 1);
    lua_xmove(state, thread, 1);
    install_instruction_hook(thread);
    return 1;
}

static int coroutine_resume_limited(lua_State *state)
{
    luaL_checktype(state, 1, LUA_TTHREAD);
    aither_shim *shim = shim_from_state(state);
    lua_State *thread = lua_tothread(state, 1);
    if (thread == state) {
        lua_pushboolean(state, 0);
        lua_pushliteral(state, "cannot resume a running coroutine");
        return 2;
    }
    int argument_count = lua_gettop(state) - 1;
    lua_xmove(state, thread, argument_count);
    install_instruction_hook(thread);

    int result_count = 0;
    int resume_status = lua_resume(thread, state, argument_count, &result_count);
    if (resume_status == LUA_OK || resume_status == LUA_YIELD) {
        lua_pushboolean(state, 1);
        lua_xmove(thread, state, result_count);
        return result_count + 1;
    }

    lua_pushboolean(state, 0);
    if (lua_gettop(thread) > 0) {
        lua_xmove(thread, state, 1);
    } else {
        lua_pushliteral(state, "coroutine resume failed");
    }
    return 2;
}

static int wrapped_coroutine_resume_limited(lua_State *state)
{
    aither_shim *shim = shim_from_state(state);
    lua_State *thread = lua_tothread(state, lua_upvalueindex(1));
    int argument_count = lua_gettop(state);
    lua_xmove(state, thread, argument_count);
    install_instruction_hook(thread);

    int result_count = 0;
    int resume_status = lua_resume(thread, state, argument_count, &result_count);
    if (resume_status == LUA_OK || resume_status == LUA_YIELD) {
        lua_xmove(thread, state, result_count);
        return result_count;
    }

    if (lua_gettop(thread) > 0) {
        lua_xmove(thread, state, 1);
    } else {
        lua_pushliteral(state, "coroutine resume failed");
    }
    return lua_error(state);
}

static int coroutine_wrap_limited(lua_State *state)
{
    luaL_checktype(state, 1, LUA_TFUNCTION);
    aither_shim *shim = shim_from_state(state);
    lua_State *thread = lua_newthread(state);
    *(aither_shim **)lua_getextraspace(thread) = shim;
    lua_pushvalue(state, 1);
    lua_xmove(state, thread, 1);
    install_instruction_hook(thread);
    lua_pushcclosure(state, wrapped_coroutine_resume_limited, 1);
    return 1;
}

static int reject_debug_sethook(lua_State *state)
{
    return luaL_error(state, "%s", "debug.sethook is disabled by the Aither Shim");
}

static int install_resource_hooks(lua_State *state)
{
    lua_getglobal(state, "coroutine");
    if (!lua_istable(state, -1)) {
        lua_pop(state, 1);
        return 0;
    }
    lua_pushcfunction(state, coroutine_create_limited);
    lua_setfield(state, -2, "create");
    lua_pushcfunction(state, coroutine_resume_limited);
    lua_setfield(state, -2, "resume");
    lua_pushcfunction(state, coroutine_wrap_limited);
    lua_setfield(state, -2, "wrap");
    lua_pop(state, 1);

    lua_getglobal(state, "debug");
    if (lua_istable(state, -1)) {
        lua_pushcfunction(state, reject_debug_sethook);
        lua_setfield(state, -2, "sethook");
    }
    lua_pop(state, 1);
    return 1;
}

static void reset_stack(lua_State *state)
{
    lua_settop(state, 0);
}

/*
 * After a memory-limit error the heap is still at the limit: the garbage
 * left by the failed call is unreachable but not yet collected, so the
 * next invocation would fail the same way. Collect deterministically
 * (twice, so finalizers and weak tables settle) before returning, which
 * makes recovery independent of GC timing. The limit itself is unchanged.
 */
static void recover_after_memory_limit(aither_shim *shim)
{
    reset_stack(shim->state);
    lua_gc(shim->state, LUA_GCCOLLECT, 0);
    lua_gc(shim->state, LUA_GCCOLLECT, 0);
    shim->memory.limit_exceeded = 0;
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

static int stringify_lua_error(lua_State *state)
{
    luaL_tolstring(state, 1, NULL);
    return 1;
}

/* Lua prefixes errors raised above level 0 with "path:line: ". That
   internal source location must not cross the SDK boundary. */
static void strip_lua_location(const char **message, size_t *length)
{
    const char *text = *message;
    size_t size = *length;
    size_t index = 0;
    while (index + 1 < size) {
        if (text[index] == ':' && text[index + 1] == ' ') {
            size_t digit = index;
            while (digit > 0 && text[digit - 1] >= '0'
                && text[digit - 1] <= '9') {
                digit -= 1;
            }
            if (digit < index && digit > 0 && text[digit - 1] == ':') {
                *message = text + index + 2;
                *length = size - index - 2;
                return;
            }
        }
        index += 1;
    }
}

/* Structured runtime errors carry a stable kind. Copy it out before
   the error value is stringified so the boundary message can lead
   with the code hosts branch on. Returns malloc'd text or NULL. */
static char *structured_error_kind(lua_State *state)
{
    if (lua_type(state, -1) != LUA_TTABLE || !lua_checkstack(state, 2)) {
        return NULL;
    }
    lua_getfield(state, -1, "_aither_error");
    int structured = lua_toboolean(state, -1);
    lua_pop(state, 1);
    if (!structured) {
        return NULL;
    }
    lua_getfield(state, -1, "kind");
    size_t kind_length = 0;
    const char *kind = lua_type(state, -1) == LUA_TSTRING
        ? lua_tolstring(state, -1, &kind_length)
        : NULL;
    char *copy = NULL;
    if (kind != NULL && kind_length > 0) {
        copy = (char *)malloc(kind_length + 1);
        if (copy != NULL) {
            memcpy(copy, kind, kind_length);
            copy[kind_length] = '\0';
        }
    }
    lua_pop(state, 1);
    return copy;
}

static aither_shim_status set_lua_error(
    lua_State *state,
    aither_shim_error *error,
    const char *operation,
    int lua_status
)
{
    if (lua_status == LUA_ERRMEM) {
        aither_shim *shim = shim_from_state(state);
        if (shim != NULL && shim->memory.limit_exceeded) {
            return set_error_text(
                error,
                AITHER_SHIM_OUT_OF_MEMORY,
                "limit_exceeded: memory"
            );
        }
        return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, "Lua ran out of memory");
    }

    char *error_kind = structured_error_kind(state);
    size_t message_length = 0;
    const char *message = lua_type(state, -1) == LUA_TSTRING
        ? lua_tolstring(state, -1, &message_length)
        : NULL;
    if (message == NULL) {
        int error_index = lua_gettop(state);
        if (lua_checkstack(state, 2)) {
            lua_pushcfunction(state, stringify_lua_error);
            lua_pushvalue(state, error_index);
            if (lua_pcall(state, 1, 1, 0) == LUA_OK
                && lua_type(state, -1) == LUA_TSTRING) {
                message = lua_tolstring(state, -1, &message_length);
            }
        }
        if (message == NULL) {
            message = "Lua operation failed with a non-string error";
            message_length = strlen(message);
        }
    }

    strip_lua_location(&message, &message_length);
    size_t kind_length = error_kind != NULL ? strlen(error_kind) : 0;
    int prefix_kind = error_kind != NULL
        && !(message_length > kind_length
            && memcmp(message, error_kind, kind_length) == 0
            && message[kind_length] == ':');
    size_t operation_length = strlen(operation);
    size_t prefix_length = prefix_kind ? kind_length + 2 : 0;
    if (message_length > SIZE_MAX - prefix_length - 3
        || operation_length > SIZE_MAX - message_length - prefix_length - 3) {
        free(error_kind);
        return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }
    size_t length = operation_length + prefix_length + message_length + 2;
    char *full_message = (char *)malloc(length + 1);
    if (full_message == NULL) {
        free(error_kind);
        return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }
    memcpy(full_message, operation, operation_length);
    full_message[operation_length] = ':';
    full_message[operation_length + 1] = ' ';
    size_t offset = operation_length + 2;
    if (prefix_kind) {
        memcpy(full_message + offset, error_kind, kind_length);
        full_message[offset + kind_length] = ':';
        full_message[offset + kind_length + 1] = ' ';
        offset += prefix_length;
    }
    memcpy(full_message + offset, message, message_length);
    full_message[length] = '\0';

    aither_shim_status status = set_error(error, AITHER_SHIM_LUA_ERROR, full_message, length);
    free(full_message);
    free(error_kind);
    return status;
}

static int prepend_package_path(lua_State *state, const char *field, const char *prefix)
{
    if (prefix == NULL || prefix[0] == '\0') {
        return 1;
    }
    if (!lua_checkstack(state, 4)) {
        return 0;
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
    return 1;
}

/*
 * One shared array metatable per Lua state, kept in the registry.
 * Allocating a fresh metatable table for every transported array
 * made each boundary crossing pay a table allocation plus a hash
 * slot for the marker; the marker is a shape tag, not per-array
 * state, so every array can share the same metatable.
 */
static const char array_metatable_registry_key;

static void push_array_metatable(lua_State *state)
{
    lua_rawgetp(state, LUA_REGISTRYINDEX, &array_metatable_registry_key);
    if (lua_istable(state, -1)) {
        return;
    }
    lua_pop(state, 1);
    lua_createtable(state, 0, 1);
    lua_pushboolean(state, 1);
    lua_setfield(state, -2, "__aither_array");
    lua_pushvalue(state, -1);
    lua_rawsetp(state, LUA_REGISTRYINDEX, &array_metatable_registry_key);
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
    if (!lua_checkstack(state, 4)) {
        return set_error_text(
            error,
            AITHER_SHIM_OUT_OF_MEMORY,
            "Lua stack could not grow while converting a host value"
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
        push_array_metatable(state);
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
        if (!lua_checkstack(state, 1)) {
            return set_error_text(
                error,
                AITHER_SHIM_OUT_OF_MEMORY,
                "Lua stack could not grow while converting host configuration"
            );
        }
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
    if (!lua_checkstack(state, 4)) {
        return set_error_text(
            error,
            AITHER_SHIM_OUT_OF_MEMORY,
            "Lua stack could not grow while inspecting a Lua table"
        );
    }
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

/*
 * Shared-table memo for one result conversion. The same Lua table can
 * be referenced from several places in a result (for example a response
 * shared by a completion and a stream event); converting it once and
 * copying the converted subtree avoids traversing the Lua table again
 * for every reference. The converted value tree stays a tree with
 * single ownership, so aither_shim_value_clear is unchanged. A table
 * met again while its own conversion is still in progress is a cycle,
 * which is rejected explicitly instead of by the depth limit.
 */
typedef struct {
    const void *table;
    const aither_shim_value *converted;
    int in_progress;
} table_memo_entry;

/* Open-addressing hash by table pointer, so lookup stays constant time
   for results with many tables instead of scanning every entry. */
typedef struct {
    table_memo_entry *slots;
    size_t count;
    size_t capacity;
} table_memo;

static size_t table_memo_slot(const table_memo *memo, const void *table)
{
    size_t mask = memo->capacity - 1;
    size_t slot = (size_t)((uintptr_t)table >> 4) & mask;
    while (memo->slots[slot].table != NULL
        && memo->slots[slot].table != table) {
        slot = (slot + 1) & mask;
    }
    return slot;
}

static table_memo_entry *table_memo_find(table_memo *memo, const void *table)
{
    if (memo->capacity == 0) {
        return NULL;
    }
    table_memo_entry *entry = &memo->slots[table_memo_slot(memo, table)];
    return entry->table == table ? entry : NULL;
}

static int table_memo_grow(table_memo *memo)
{
    size_t capacity = memo->capacity == 0 ? 64 : memo->capacity * 2;
    if (capacity < memo->capacity
        || capacity > SIZE_MAX / sizeof(table_memo_entry)) {
        return 0;
    }
    table_memo_entry *slots =
        (table_memo_entry *)calloc(capacity, sizeof(*slots));
    if (slots == NULL) {
        return 0;
    }
    table_memo grown = { slots, memo->count, capacity };
    for (size_t index = 0; index < memo->capacity; index++) {
        if (memo->slots[index].table != NULL) {
            grown.slots[table_memo_slot(&grown, memo->slots[index].table)] =
                memo->slots[index];
        }
    }
    free(memo->slots);
    *memo = grown;
    return 1;
}

static table_memo_entry *table_memo_add(
    table_memo *memo,
    const void *table,
    const aither_shim_value *converted
)
{
    if ((memo->count + 1) * 10 >= memo->capacity * 7
        && !table_memo_grow(memo)) {
        return NULL;
    }
    table_memo_entry *entry = &memo->slots[table_memo_slot(memo, table)];
    entry->table = table;
    entry->converted = converted;
    entry->in_progress = 1;
    memo->count++;
    return entry;
}

static aither_shim_status copy_shim_value(
    aither_shim_value *out_value,
    const aither_shim_value *source,
    size_t *node_count,
    aither_shim_error *error
)
{
    *node_count += 1;
    if (*node_count > AITHER_SHIM_MAX_VALUE_NODES) {
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua result contains too many values"
        );
    }
    memset(out_value, 0, sizeof(*out_value));
    out_value->type = source->type;
    switch (source->type) {
    case AITHER_SHIM_VALUE_STRING: {
        char *copy = copy_string(
            source->as.string.data, source->as.string.length);
        if (copy == NULL) {
            return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        }
        out_value->as.string.data = copy;
        out_value->as.string.length = source->as.string.length;
        return AITHER_SHIM_OK;
    }
    case AITHER_SHIM_VALUE_ARRAY: {
        size_t count = source->as.array.count;
        if (count > SIZE_MAX / sizeof(aither_shim_value)) {
            return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        }
        aither_shim_value *values = count == 0
            ? NULL
            : (aither_shim_value *)calloc(count, sizeof(*values));
        if (count > 0 && values == NULL) {
            return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        }
        out_value->as.array.values = values;
        out_value->as.array.count = count;
        for (size_t index = 0; index < count; index++) {
            aither_shim_status status = copy_shim_value(
                &values[index],
                &source->as.array.values[index],
                node_count,
                error
            );
            if (status != AITHER_SHIM_OK) {
                return status;
            }
        }
        return AITHER_SHIM_OK;
    }
    case AITHER_SHIM_VALUE_OBJECT: {
        size_t count = source->as.object.count;
        if (count > SIZE_MAX / sizeof(aither_shim_entry)) {
            return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        }
        aither_shim_entry *entries = count == 0
            ? NULL
            : (aither_shim_entry *)calloc(count, sizeof(*entries));
        if (count > 0 && entries == NULL) {
            return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        }
        out_value->as.object.entries = entries;
        out_value->as.object.count = count;
        for (size_t index = 0; index < count; index++) {
            const aither_shim_entry *source_entry =
                &source->as.object.entries[index];
            char *key_copy = copy_string(
                source_entry->key, strlen(source_entry->key));
            aither_shim_value *value =
                (aither_shim_value *)calloc(1, sizeof(*value));
            if (key_copy == NULL || value == NULL) {
                free(key_copy);
                free(value);
                return set_error_text(
                    error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
            }
            entries[index].key = key_copy;
            entries[index].value = value;
            aither_shim_status status = copy_shim_value(
                value, source_entry->value, node_count, error);
            if (status != AITHER_SHIM_OK) {
                return status;
            }
        }
        return AITHER_SHIM_OK;
    }
    default:
        *out_value = *source;
        return AITHER_SHIM_OK;
    }
}

static aither_shim_status read_lua_value(
    lua_State *state,
    int index,
    aither_shim_value *out_value,
    size_t depth,
    size_t *node_count,
    table_memo *memo,
    aither_shim_error *error
)
{
    *node_count += 1;
    if (*node_count > AITHER_SHIM_MAX_VALUE_NODES) {
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua result contains too many values"
        );
    }
    if (depth > AITHER_SHIM_MAX_VALUE_DEPTH) {
        return set_error_text(
            error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua result is nested too deeply"
        );
    }
    if (!lua_checkstack(state, 4)) {
        return set_error_text(
            error,
            AITHER_SHIM_OUT_OF_MEMORY,
            "Lua stack could not grow while converting a Lua result"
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
        const void *table = lua_topointer(state, index);
        table_memo_entry *memo_entry = table_memo_find(memo, table);
        if (memo_entry != NULL) {
            if (memo_entry->in_progress) {
                return set_error_text(
                    error,
                    AITHER_SHIM_INVALID_RESPONSE,
                    "Lua result contains a cyclic table"
                );
            }
            return copy_shim_value(
                out_value, memo_entry->converted, node_count, error);
        }
        memo_entry = table_memo_add(memo, table, out_value);
        if (memo_entry == NULL) {
            return set_error_text(error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        }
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
                status = read_lua_value(state, -1, &values[item], depth + 1, node_count, memo, error);
                lua_pop(state, 1);
                if (status != AITHER_SHIM_OK) {
                    return status;
                }
            }
            table_memo_find(memo, table)->in_progress = 0;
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
            status = read_lua_value(state, -1, value, depth + 1, node_count, memo, error);
            lua_pop(state, 1);
            if (status != AITHER_SHIM_OK) {
                lua_pop(state, 1);
                return status;
            }
            entry_index++;
        }
        table_memo_find(memo, table)->in_progress = 0;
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

static int initialize_runtime_protected(lua_State *state)
{
    create_context *context = (create_context *)lua_touserdata(state, 1);
    lua_settop(state, 0);

    if (!lua_checkstack(state, 8)) {
        context->status = set_error_text(
            context->error,
            AITHER_SHIM_OUT_OF_MEMORY,
            "Lua stack could not grow during Runtime initialization"
        );
        return 0;
    }

    if (context->protected_entry != NULL) {
        context->protected_entry(context->test_userdata);
    }

    luaL_openlibs(state);
    if (!install_resource_hooks(state)) {
        context->status = set_error_text(
            context->error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua coroutine library is unavailable"
        );
        return 0;
    }
    if (!prepend_package_path(state, "path", context->options->lua_path)
        || !prepend_package_path(state, "cpath", context->options->lua_cpath)) {
        context->status = set_error_text(
            context->error,
            AITHER_SHIM_OUT_OF_MEMORY,
            "Lua stack could not grow while configuring package paths"
        );
        return 0;
    }

    int load_status = luaL_loadfilex(
        state,
        context->options->bootstrap_path,
        NULL
    );
    if (load_status != LUA_OK) {
        if (load_status == LUA_ERRMEM) {
            context->status = set_error_text(
                context->error,
                AITHER_SHIM_OUT_OF_MEMORY,
                "Lua ran out of memory while loading the bootstrap"
            );
            return 0;
        }
        return lua_error(state);
    }

    int call_status = lua_pcall(state, 0, 1, 0);
    if (call_status != LUA_OK) {
        if (call_status == LUA_ERRMEM) {
            context->status = set_error_text(
                context->error,
                AITHER_SHIM_OUT_OF_MEMORY,
                "Lua ran out of memory while running the bootstrap"
            );
            return 0;
        }
        return lua_error(state);
    }
    if (!lua_isfunction(state, -1)) {
        context->status = set_error_text(
            context->error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua bootstrap must return a factory function"
        );
        return 0;
    }

    context->status = push_host_config(
        state,
        context->options->host_config,
        context->error
    );
    if (context->status != AITHER_SHIM_OK) {
        return 0;
    }

    call_status = lua_pcall(state, 1, 1, 0);
    if (call_status != LUA_OK) {
        if (call_status == LUA_ERRMEM) {
            context->status = set_error_text(
                context->error,
                AITHER_SHIM_OUT_OF_MEMORY,
                "Lua ran out of memory while creating the Runtime"
            );
            return 0;
        }
        return lua_error(state);
    }
    if (!lua_istable(state, -1)) {
        context->status = set_error_text(
            context->error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua bootstrap factory must return a Runtime table"
        );
        return 0;
    }

    context->shim->runtime_reference = luaL_ref(state, LUA_REGISTRYINDEX);
    lua_pushcfunction(state, invoke_protected);
    context->shim->invoke_callback_reference = luaL_ref(state, LUA_REGISTRYINDEX);
    return 0;
}

static aither_shim_status create_shim(
    const aither_shim_options *options,
    aither_shim **out_shim,
    aither_shim_error *out_error,
    lua_Alloc allocator,
    void *allocator_userdata,
    protected_entry_callback protected_entry,
    void *test_userdata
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

    memory_limit memory = { 0 };
    uint64_t max_instructions = 0;
    if (!read_resource_limits(options, &memory, &max_instructions, out_error)) {
        return out_error == NULL ? AITHER_SHIM_INVALID_ARGUMENT : out_error->code;
    }

    aither_shim *shim = (aither_shim *)calloc(1, sizeof(*shim));
    if (shim == NULL) {
        return set_error_text(out_error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
    }
    shim->memory = memory;
    shim->max_instructions = max_instructions;
    shim->state = allocator == NULL
        ? lua_newstate(bounded_lua_allocator, &shim->memory, 0u)
        : lua_newstate(allocator, allocator_userdata, 0u);
    if (shim->state == NULL) {
        aither_shim_status status = shim->memory.limit_exceeded
            ? set_error_text(
                out_error,
                AITHER_SHIM_OUT_OF_MEMORY,
                "limit_exceeded: memory"
            )
            : set_error_text(out_error, AITHER_SHIM_OUT_OF_MEMORY, NULL);
        free(shim);
        return status;
    }
    *(aither_shim **)lua_getextraspace(shim->state) = shim;
    reset_instruction_budget(shim, shim->state);

    create_context context = {
        .options = options,
        .shim = shim,
        .error = out_error,
        .status = AITHER_SHIM_OK,
        .protected_entry = protected_entry,
        .test_userdata = test_userdata
    };
    lua_pushcfunction(shim->state, initialize_runtime_protected);
    lua_pushlightuserdata(shim->state, &context);
    int call_status = lua_pcall(shim->state, 1, 0, 0);
    aither_shim_status status;
    if (call_status != LUA_OK) {
        status = set_lua_error(
            shim->state,
            out_error,
            "Lua Runtime initialization failed",
            call_status
        );
    } else {
        status = context.status;
        if (status != AITHER_SHIM_OK
            && out_error != NULL
            && out_error->code == AITHER_SHIM_OK) {
            status = set_error_text(
                out_error,
                status,
                "Lua Runtime initialization failed"
            );
        }
        if (status != AITHER_SHIM_OK && shim->memory.limit_exceeded) {
            status = set_error_text(
                out_error,
                AITHER_SHIM_OUT_OF_MEMORY,
                "limit_exceeded: memory"
            );
        }
    }
    if (status != AITHER_SHIM_OK) {
        lua_close(shim->state);
        free(shim);
        return status;
    }

    *out_shim = shim;
    return AITHER_SHIM_OK;
}

#ifdef AITHER_SHIM_TESTING
aither_shim_status aither_shim_test_create(
    const aither_shim_options *options,
    aither_shim **out_shim,
    aither_shim_error *out_error,
    lua_Alloc allocator,
    void *allocator_userdata,
    aither_shim_test_entry_callback protected_entry,
    void *test_userdata
)
{
    if (allocator == NULL) {
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "test creation requires a custom Lua allocator"
        );
    }
    return create_shim(
        options,
        out_shim,
        out_error,
        allocator,
        allocator_userdata,
        protected_entry,
        test_userdata
    );
}
#endif

aither_shim_status aither_shim_create(
    const aither_shim_options *options,
    aither_shim **out_shim,
    aither_shim_error *out_error
)
{
    return create_shim(
        options,
        out_shim,
        out_error,
        NULL,
        NULL,
        NULL,
        NULL
    );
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

static int invoke_protected(lua_State *state)
{
    invoke_context *context = (invoke_context *)lua_touserdata(state, 1);
    lua_settop(state, 0);

    if (!lua_checkstack(state, 4)) {
        context->status = set_error_text(
            context->error,
            AITHER_SHIM_OUT_OF_MEMORY,
            "Lua stack could not grow before invoking a Runtime method"
        );
        return 0;
    }

    lua_rawgeti(state, LUA_REGISTRYINDEX, context->shim->runtime_reference);
    if (!lua_istable(state, -1)) {
        context->status = set_error_text(
            context->error,
            AITHER_SHIM_INVALID_RESPONSE,
            "Lua Runtime reference is invalid"
        );
        return 0;
    }

    lua_getfield(state, -1, context->method);
    if (!lua_isfunction(state, -1)) {
        context->status = set_error_text(
            context->error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "Lua Runtime method is missing or is not callable"
        );
        return 0;
    }
    lua_pushvalue(state, -2);
    lua_remove(state, -3);

    if (context->argument_count > (size_t)(INT_MAX - 2)
        || !lua_checkstack(state, (int)context->argument_count + 2)) {
        context->status = set_error_text(
            context->error,
            AITHER_SHIM_OUT_OF_MEMORY,
            "Lua stack could not grow for Runtime method arguments"
        );
        return 0;
    }
    for (size_t index = 0; index < context->argument_count; index++) {
        context->status = push_value(
            state,
            &context->arguments->as.array.values[index],
            0,
            context->error
        );
        if (context->status != AITHER_SHIM_OK) {
            return 0;
        }
    }

    lua_call(
        state,
        (int)context->argument_count + 1,
        context->result == NULL ? 0 : 1
    );
    if (context->result != NULL) {
        size_t node_count = 0;
        table_memo memo = { NULL, 0, 0 };
        context->status = read_lua_value(
            state,
            -1,
            context->result,
            0,
            &node_count,
            &memo,
            context->error
        );
        free(memo.slots);
        if (context->status != AITHER_SHIM_OK) {
            aither_shim_value_clear(context->result);
        }
    }
    return 0;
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
            && (arguments->as.array.count > (size_t)(INT_MAX - 2)
                || (arguments->as.array.count > 0
                    && arguments->as.array.values == NULL)))) {
        return set_error_text(
            out_error,
            AITHER_SHIM_INVALID_ARGUMENT,
            "invoke requires a valid Shim, method name, and argument array"
        );
    }

    lua_State *state = shim->state;
    reset_stack(state);
    shim->memory.limit_exceeded = 0;
    reset_instruction_budget(shim, state);
    if (!lua_checkstack(state, 2) && shim->memory.limit_exceeded) {
        recover_after_memory_limit(shim);
    }
    if (!lua_checkstack(state, 2)) {
        if (shim->memory.limit_exceeded) {
            recover_after_memory_limit(shim);
            return set_error_text(
                out_error,
                AITHER_SHIM_OUT_OF_MEMORY,
                "limit_exceeded: memory"
            );
        }
        return set_error_text(
            out_error,
            AITHER_SHIM_OUT_OF_MEMORY,
            "Lua stack could not grow before invoking a Runtime method"
        );
    }

    size_t argument_count = arguments == NULL ? 0 : arguments->as.array.count;
    invoke_context context = {
        .shim = shim,
        .method = method,
        .arguments = arguments,
        .argument_count = argument_count,
        .result = out_result,
        .error = out_error,
        .status = AITHER_SHIM_OK
    };
    lua_rawgeti(state, LUA_REGISTRYINDEX, shim->invoke_callback_reference);
    lua_pushlightuserdata(state, &context);
    int call_status = lua_pcall(state, 1, 0, 0);
    if (call_status != LUA_OK) {
        aither_shim_value_clear(out_result);
        aither_shim_status status = set_lua_error(
            state,
            out_error,
            method,
            call_status
        );
        if (shim->memory.limit_exceeded) {
            recover_after_memory_limit(shim);
        } else {
            reset_stack(state);
        }
        return status;
    }
    if (context.status != AITHER_SHIM_OK) {
        if (shim->memory.limit_exceeded) {
            context.status = set_error_text(
                out_error,
                AITHER_SHIM_OUT_OF_MEMORY,
                "limit_exceeded: memory"
            );
            recover_after_memory_limit(shim);
            return context.status;
        }
        if (out_error != NULL && out_error->code == AITHER_SHIM_OK) {
            context.status = set_error_text(
                out_error,
                context.status,
                "Lua Runtime invocation failed"
            );
        }
        reset_stack(state);
        return context.status;
    }

    reset_stack(state);
    return AITHER_SHIM_OK;
}
