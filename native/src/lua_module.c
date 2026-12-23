#include "aither/transport.h"
#include "aither/transport_pool.h"

#include <lauxlib.h>
#include <lua.h>

#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/opensslv.h>
#include <openssl/rand.h>
#if OPENSSL_VERSION_NUMBER >= 0x30000000L
#include <openssl/core_names.h>
#include <openssl/kdf.h>
#include <openssl/params.h>
#else
#include <openssl/hmac.h>
#endif

#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <inttypes.h>
#include <signal.h>
#ifndef _WIN32
#include <time.h>
#endif

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

#define CHANNEL_METATABLE "aither.transport.channel"
#define LISTENER_METATABLE "aither.transport.listener"
#define POOL_METATABLE "aither.transport.pool"

static const char cancellation_tokens_registry_key;
#define DEFAULT_TIMEOUT_MS 5000
#define DEFAULT_ACCEPT_WAIT_MS 200
#define DEFAULT_LISTEN_BACKLOG 128
#define DEFAULT_RECEIVE_CAPACITY 8192
#define DEFAULT_POLL_EVENT_LIMIT 256
#define CRYPTO_MAX_PBKDF2_ITERATIONS 10000000
#define CRYPTO_MAX_PBKDF2_KEY_LENGTH 1024
#define CRYPTO_MAX_RANDOM_BYTES 65536

typedef struct {
    aither_transport_channel *channel;
    uint32_t timeout_ms;
} lua_transport_channel;

typedef struct {
    aither_transport_listener *listener;
} lua_transport_listener;

typedef struct {
    aither_transport_pool *pool;
} lua_transport_pool;

static volatile sig_atomic_t shutdown_requested;

#ifdef _WIN32
static BOOL WINAPI transport_console_handler(DWORD event)
{
    if (event == CTRL_C_EVENT
        || event == CTRL_BREAK_EVENT
        || event == CTRL_CLOSE_EVENT
        || event == CTRL_SHUTDOWN_EVENT) {
        shutdown_requested = 1;
        return TRUE;
    }
    return FALSE;
}
#else
static void transport_signal_handler(int signal_number)
{
    (void)signal_number;
    shutdown_requested = 1;
}
#endif

static lua_transport_channel *check_channel(lua_State *state, int index)
{
    lua_transport_channel *channel = (lua_transport_channel *)luaL_checkudata(
        state,
        index,
        CHANNEL_METATABLE
    );
    if (channel->channel == NULL) {
        luaL_argerror(state, index, "transport channel is closed");
    }
    return channel;
}

static int transport_channel_send(lua_State *state)
{
    lua_transport_channel *channel = check_channel(state, 1);
    size_t size = 0;
    const char *data = luaL_checklstring(state, 2, &size);
    lua_Integer timeout_ms = luaL_optinteger(
        state,
        3,
        (lua_Integer)channel->timeout_ms
    );

    if (timeout_ms <= 0 || (uintmax_t)timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 3, "timeout must be a positive number of milliseconds");
    }

    aither_transport_status status = aither_transport_channel_send_with_timeout(
        channel->channel,
        (const uint8_t *)data,
        size,
        (uint32_t)timeout_ms
    );
    if (status != AITHER_TRANSPORT_OK) {
        return luaL_error(state, "transport send failed: %s",
            aither_transport_status_name(status));
    }

    return 0;
}

static int transport_channel_receive(lua_State *state)
{
    lua_transport_channel *channel = check_channel(state, 1);
    lua_Integer capacity = luaL_optinteger(
        state,
        2,
        DEFAULT_RECEIVE_CAPACITY
    );
    lua_Integer timeout_ms = luaL_optinteger(
        state,
        3,
        (lua_Integer)channel->timeout_ms
    );

    if (capacity <= 0 || (uintmax_t)capacity > (uintmax_t)SIZE_MAX) {
        return luaL_argerror(state, 2, "capacity must be a positive size");
    }
    if (timeout_ms <= 0 || (uintmax_t)timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 3, "timeout must be a positive number of milliseconds");
    }

    uint8_t *buffer = (uint8_t *)malloc((size_t)capacity);
    if (buffer == NULL) {
        return luaL_error(state, "could not allocate transport receive buffer");
    }

    size_t received = 0;
    aither_transport_status status = aither_transport_channel_receive(
        channel->channel,
        buffer,
        (size_t)capacity,
        (uint32_t)timeout_ms,
        &received
    );

    if (status == AITHER_TRANSPORT_EOF) {
        free(buffer);
        lua_pushnil(state);
        return 1;
    }
    if (status != AITHER_TRANSPORT_OK) {
        free(buffer);
        return luaL_error(state, "transport receive failed: %s",
            aither_transport_status_name(status));
    }

    lua_pushlstring(state, (const char *)buffer, received);
    free(buffer);
    return 1;
}

static int transport_channel_try_receive(lua_State *state)
{
    lua_transport_channel *channel = check_channel(state, 1);
    lua_Integer capacity = luaL_optinteger(
        state,
        2,
        DEFAULT_RECEIVE_CAPACITY
    );
    if (capacity <= 0 || (uintmax_t)capacity > (uintmax_t)SIZE_MAX) {
        return luaL_argerror(state, 2, "capacity must be a positive size");
    }

    uint8_t *buffer = (uint8_t *)malloc((size_t)capacity);
    if (buffer == NULL) {
        return luaL_error(state, "could not allocate transport receive buffer");
    }

    size_t received = 0;
    aither_transport_status status = aither_transport_channel_try_receive(
        channel->channel,
        buffer,
        (size_t)capacity,
        &received
    );
    if (status == AITHER_TRANSPORT_EOF) {
        free(buffer);
        lua_pushnil(state);
        return 1;
    }
    if (status == AITHER_TRANSPORT_TIMEOUT) {
        free(buffer);
        lua_pushnil(state);
        lua_pushliteral(state, "pending");
        return 2;
    }
    if (status != AITHER_TRANSPORT_OK) {
        free(buffer);
        return luaL_error(state, "transport receive failed: %s",
            aither_transport_status_name(status));
    }

    lua_pushlstring(state, (const char *)buffer, received);
    free(buffer);
    return 1;
}

/* Like luaL_checklstring, but numbers are not coerced to strings. */
static const char *check_string_argument(
    lua_State *state,
    int index,
    size_t *size
)
{
    if (lua_type(state, index) != LUA_TSTRING) {
        luaL_argerror(state, index, "must be a string");
    }
    return lua_tolstring(state, index, size);
}

static int transport_channel_start_tls(lua_State *state)
{
    lua_transport_channel *channel = check_channel(state, 1);
    size_t host_size = 0;
    const char *host = check_string_argument(state, 2, &host_size);
    if (host_size == 0 || memchr(host, '\0', host_size) != NULL) {
        return luaL_argerror(state, 2,
            "host must be a non-empty string without null bytes");
    }
    if (lua_type(state, 3) != LUA_TBOOLEAN) {
        return luaL_argerror(state, 3, "verify must be a boolean");
    }
    int verify_peer = lua_toboolean(state, 3);

    const char *ca_file = NULL;
    if (!lua_isnoneornil(state, 4)) {
        size_t ca_file_size = 0;
        ca_file = check_string_argument(state, 4, &ca_file_size);
        if (ca_file_size == 0
            || memchr(ca_file, '\0', ca_file_size) != NULL) {
            return luaL_argerror(state, 4,
                "ca_file must be a non-empty string without null bytes");
        }
    }

    lua_Integer timeout_ms = luaL_optinteger(
        state,
        5,
        (lua_Integer)channel->timeout_ms
    );
    if (timeout_ms <= 0 || (uintmax_t)timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 5,
            "timeout must be a positive number of milliseconds");
    }

    aither_transport_status status = aither_transport_channel_start_tls(
        channel->channel,
        host,
        verify_peer,
        ca_file,
        (uint32_t)timeout_ms
    );
    if (status != AITHER_TRANSPORT_OK) {
        return luaL_error(state, "transport start_tls failed: %s",
            aither_transport_status_name(status));
    }

    lua_pushboolean(state, 1);
    return 1;
}

static int transport_channel_tls_channel_binding(lua_State *state)
{
    lua_transport_channel *channel = check_channel(state, 1);
    unsigned char binding[64];
    size_t binding_size = 0;
    aither_transport_status status =
        aither_transport_channel_tls_channel_binding(
            channel->channel, binding, sizeof(binding), &binding_size);
    if (status == AITHER_TRANSPORT_INVALID_ARGUMENT) {
        lua_pushnil(state);
        return 1;
    }
    if (status != AITHER_TRANSPORT_OK) {
        return luaL_error(state, "transport tls_channel_binding failed: %s",
            aither_transport_status_name(status));
    }
    lua_pushlstring(state, (const char *)binding, binding_size);
    return 1;
}

static int transport_channel_close(lua_State *state)
{
    lua_transport_channel *channel = (lua_transport_channel *)luaL_checkudata(
        state,
        1,
        CHANNEL_METATABLE
    );
    if (channel->channel != NULL) {
        aither_transport_channel_close(channel->channel);
        channel->channel = NULL;
    }
    return 0;
}

static int transport_channel_gc(lua_State *state)
{
    lua_transport_channel *channel =
        (lua_transport_channel *)lua_touserdata(state, 1);
    if (channel != NULL && channel->channel != NULL) {
        aither_transport_channel_close(channel->channel);
        channel->channel = NULL;
    }
    return 0;
}

static int transport_register_cancel_token(lua_State *state)
{
    lua_Integer token_id = luaL_checkinteger(state, 1);
    if (token_id <= 0) {
        return luaL_argerror(state, 1, "cancellation token id must be positive");
    }
    if (!lua_islightuserdata(state, 2)) {
        return luaL_argerror(state, 2, "cancellation token must be native userdata");
    }
    void *token = lua_touserdata(state, 2);
    if (token == NULL) {
        return luaL_argerror(state, 2, "cancellation token must not be null");
    }

    lua_rawgetp(state, LUA_REGISTRYINDEX, &cancellation_tokens_registry_key);
    lua_pushinteger(state, token_id);
    lua_pushlightuserdata(state, token);
    lua_rawset(state, -3);
    lua_pop(state, 1);
    return 0;
}

static int transport_unregister_cancel_token(lua_State *state)
{
    lua_Integer token_id = luaL_checkinteger(state, 1);
    if (token_id <= 0) {
        return luaL_argerror(state, 1, "cancellation token id must be positive");
    }

    lua_rawgetp(state, LUA_REGISTRYINDEX, &cancellation_tokens_registry_key);
    lua_pushinteger(state, token_id);
    lua_pushnil(state);
    lua_rawset(state, -3);
    lua_pop(state, 1);
    return 0;
}

static aither_transport_cancel_token *get_cancel_token(
    lua_State *state,
    lua_Integer token_id
)
{
    lua_rawgetp(state, LUA_REGISTRYINDEX, &cancellation_tokens_registry_key);
    lua_pushinteger(state, token_id);
    lua_rawget(state, -2);
    aither_transport_cancel_token *token = lua_islightuserdata(state, -1)
        ? (aither_transport_cancel_token *)lua_touserdata(state, -1)
        : NULL;
    lua_pop(state, 2);
    return token;
}

static int transport_cancel_token_cancelled(lua_State *state)
{
    lua_Integer token_id = luaL_checkinteger(state, 1);
    if (token_id <= 0) {
        return luaL_argerror(state, 1, "cancellation token id must be positive");
    }
    aither_transport_cancel_token *token = get_cancel_token(state, token_id);
    /* An unregistered token belongs to an operation that already ended;
     * treat it as cancelled so retry loops stop instead of starting
     * another attempt for a caller that is gone. */
    lua_pushboolean(
        state,
        token == NULL || aither_transport_cancel_token_is_cancelled(token)
    );
    return 1;
}

static int transport_open_channel(lua_State *state, int use_tls)
{
    size_t host_size = 0;
    const char *host = luaL_checklstring(state, 1, &host_size);
    lua_Integer port = luaL_checkinteger(state, 2);
    lua_Integer timeout_ms = luaL_optinteger(
        state,
        3,
        DEFAULT_TIMEOUT_MS
    );
    lua_Integer total_timeout_ms = luaL_optinteger(state, 4, 0);

    if (memchr(host, '\0', host_size) != NULL) {
        return luaL_argerror(state, 1, "host must not contain a null byte");
    }
    if (port <= 0 || port > UINT16_MAX) {
        return luaL_argerror(state, 2, "port must be between 1 and 65535");
    }
    if (timeout_ms <= 0 || (uintmax_t)timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 3, "timeout must be a positive number of milliseconds");
    }
    if (total_timeout_ms < 0 || (uintmax_t)total_timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 4, "total timeout must be a non-negative number of milliseconds");
    }

    aither_transport_cancel_token *cancel_token = NULL;
    if (!lua_isnoneornil(state, 5)) {
        lua_Integer token_id = luaL_checkinteger(state, 5);
        if (token_id <= 0) {
            return luaL_argerror(state, 5, "invalid cancellation token id");
        }
        cancel_token = get_cancel_token(state, token_id);
        if (cancel_token == NULL) {
            return luaL_argerror(state, 5, "unknown cancellation token id");
        }
    }

    lua_transport_channel *channel = (lua_transport_channel *)lua_newuserdatauv(
        state,
        sizeof(*channel),
        0
    );
    channel->channel = NULL;
    channel->timeout_ms = (uint32_t)timeout_ms;

    luaL_getmetatable(state, CHANNEL_METATABLE);
    lua_setmetatable(state, -2);

    aither_transport_status status = use_tls
        ? aither_transport_tls_open_with_options(
            host,
            (uint16_t)port,
            (uint32_t)timeout_ms,
            (uint32_t)total_timeout_ms,
            cancel_token,
            &channel->channel
        )
        : aither_transport_tcp_open_with_options(
            host,
            (uint16_t)port,
            (uint32_t)timeout_ms,
            (uint32_t)total_timeout_ms,
            cancel_token,
            &channel->channel
        );
    if (status != AITHER_TRANSPORT_OK) {
        lua_pop(state, 1);
        return luaL_error(state, "transport open failed: %s",
            aither_transport_status_name(status));
    }

    return 1;
}

static int transport_open_tcp(lua_State *state)
{
    return transport_open_channel(state, 0);
}

static int transport_open_tls(lua_State *state)
{
    return transport_open_channel(state, 1);
}

static lua_transport_listener *check_listener(lua_State *state, int index)
{
    lua_transport_listener *listener =
        (lua_transport_listener *)luaL_checkudata(
            state,
            index,
            LISTENER_METATABLE
        );
    if (listener->listener == NULL) {
        luaL_argerror(state, index, "transport listener is closed");
    }
    return listener;
}

static int transport_listen_tcp(lua_State *state)
{
    size_t host_size = 0;
    const char *host = luaL_checklstring(state, 1, &host_size);
    lua_Integer port = luaL_checkinteger(state, 2);
    lua_Integer backlog = luaL_optinteger(
        state,
        3,
        DEFAULT_LISTEN_BACKLOG
    );

    if (memchr(host, '\0', host_size) != NULL) {
        return luaL_argerror(state, 1, "host must not contain a null byte");
    }
    if (port < 0 || port > UINT16_MAX) {
        return luaL_argerror(state, 2, "port must be between 0 and 65535");
    }
    if (backlog <= 0 || backlog > 1024) {
        return luaL_argerror(state, 3, "backlog must be between 1 and 1024");
    }

    lua_transport_listener *listener =
        (lua_transport_listener *)lua_newuserdatauv(
            state,
            sizeof(*listener),
            0
        );
    listener->listener = NULL;
    luaL_getmetatable(state, LISTENER_METATABLE);
    lua_setmetatable(state, -2);

    aither_transport_status status = aither_transport_tcp_listen(
        host,
        (uint16_t)port,
        (int)backlog,
        &listener->listener
    );
    if (status != AITHER_TRANSPORT_OK) {
        lua_pop(state, 1);
        return luaL_error(state, "transport listen failed: %s",
            aither_transport_status_name(status));
    }
    return 1;
}

static int transport_listener_accept(lua_State *state)
{
    lua_transport_listener *listener = check_listener(state, 1);
    lua_Integer wait_timeout_ms = luaL_optinteger(
        state,
        2,
        DEFAULT_ACCEPT_WAIT_MS
    );
    lua_Integer channel_timeout_ms = luaL_optinteger(
        state,
        3,
        DEFAULT_TIMEOUT_MS
    );
    if (wait_timeout_ms < 0
        || (uintmax_t)wait_timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 2,
            "wait timeout must be a non-negative 32-bit integer");
    }
    if (channel_timeout_ms <= 0
        || (uintmax_t)channel_timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 3,
            "channel timeout must be a positive 32-bit integer");
    }

    lua_transport_channel *channel = (lua_transport_channel *)lua_newuserdatauv(
        state,
        sizeof(*channel),
        0
    );
    channel->channel = NULL;
    channel->timeout_ms = (uint32_t)channel_timeout_ms;

    aither_transport_channel *accepted_channel = NULL;
    aither_transport_status status = aither_transport_listener_accept(
        listener->listener,
        (uint32_t)wait_timeout_ms,
        (uint32_t)channel_timeout_ms,
        &accepted_channel
    );
    if (status == AITHER_TRANSPORT_TIMEOUT) {
        lua_pop(state, 1);
        lua_pushnil(state);
        return 1;
    }
    if (status != AITHER_TRANSPORT_OK) {
        lua_pop(state, 1);
        return luaL_error(state, "transport accept failed: %s",
            aither_transport_status_name(status));
    }

    channel->channel = accepted_channel;
    luaL_getmetatable(state, CHANNEL_METATABLE);
    lua_setmetatable(state, -2);
    return 1;
}

static int transport_listener_port(lua_State *state)
{
    lua_transport_listener *listener = check_listener(state, 1);
    uint16_t port = 0;
    aither_transport_status status = aither_transport_listener_port(
        listener->listener,
        &port
    );
    if (status != AITHER_TRANSPORT_OK) {
        return luaL_error(state, "transport listener port lookup failed: %s",
            aither_transport_status_name(status));
    }
    lua_pushinteger(state, (lua_Integer)port);
    return 1;
}

static int transport_listener_close(lua_State *state)
{
    lua_transport_listener *listener =
        (lua_transport_listener *)luaL_checkudata(
            state,
            1,
            LISTENER_METATABLE
        );
    if (listener->listener != NULL) {
        aither_transport_listener_close(listener->listener);
        listener->listener = NULL;
    }
    return 0;
}

static int transport_listener_gc(lua_State *state)
{
    lua_transport_listener *listener =
        (lua_transport_listener *)lua_touserdata(state, 1);
    if (listener != NULL && listener->listener != NULL) {
        aither_transport_listener_close(listener->listener);
        listener->listener = NULL;
    }
    return 0;
}

static int transport_monotonic_ms(lua_State *state)
{
    uint64_t timestamp = aither_transport_monotonic_ms();
    if (timestamp > (uint64_t)LUA_MAXINTEGER) {
        return luaL_error(state, "monotonic timestamp exceeds Lua integer range");
    }
    lua_pushinteger(state, (lua_Integer)timestamp);
    return 1;
}

static int transport_sleep_ms(lua_State *state)
{
    lua_Integer milliseconds = luaL_checkinteger(state, 1);
    if (milliseconds < 0) {
        return luaL_error(state, "sleep_ms requires a non-negative duration");
    }
    if (milliseconds == 0) {
        return 0;
    }
#ifdef _WIN32
    Sleep((DWORD)milliseconds);
#else
    struct timespec remaining;
    remaining.tv_sec = (time_t)(milliseconds / 1000);
    remaining.tv_nsec = (long)(milliseconds % 1000) * 1000000L;
    while (nanosleep(&remaining, &remaining) != 0 && errno == EINTR) {
    }
#endif
    return 0;
}

static int transport_install_shutdown_handlers(lua_State *state)
{
    shutdown_requested = 0;
#ifdef _WIN32
    if (!SetConsoleCtrlHandler(transport_console_handler, TRUE)) {
        return luaL_error(state, "could not install console shutdown handler");
    }
#else
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = transport_signal_handler;
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGINT, &action, NULL) != 0
        || sigaction(SIGTERM, &action, NULL) != 0) {
        return luaL_error(state, "could not install process shutdown handlers: %s",
            strerror(errno));
    }
#endif
    lua_pushboolean(state, 1);
    return 1;
}

static int transport_shutdown_requested(lua_State *state)
{
    lua_pushboolean(state, shutdown_requested != 0);
    return 1;
}

static lua_transport_pool *check_pool(lua_State *state, int index)
{
    lua_transport_pool *pool = (lua_transport_pool *)luaL_checkudata(
        state,
        index,
        POOL_METATABLE
    );
    if (pool->pool == NULL) {
        luaL_argerror(state, index, "transport worker pool is closed");
    }
    return pool;
}

static int transport_pool_new(lua_State *state)
{
    lua_Integer worker_count = luaL_checkinteger(state, 1);
    lua_Integer max_tasks = luaL_checkinteger(state, 2);
    lua_Integer max_pending_events = luaL_checkinteger(state, 3);
    if (worker_count <= 0
        || worker_count > AITHER_TRANSPORT_POOL_MAX_WORKERS) {
        return luaL_argerror(
            state, 1, "worker_count must be between 1 and 256");
    }
    if (max_tasks <= 0) {
        return luaL_argerror(state, 2, "max_tasks must be positive");
    }
    if (max_pending_events <= 0) {
        return luaL_argerror(state, 3, "max_pending_events must be positive");
    }

    lua_transport_pool *pool = (lua_transport_pool *)lua_newuserdatauv(
        state,
        sizeof(*pool),
        0
    );
    pool->pool = NULL;
    luaL_getmetatable(state, POOL_METATABLE);
    lua_setmetatable(state, -2);
    pool->pool = aither_transport_pool_create(
        (size_t)worker_count,
        (size_t)max_tasks,
        (size_t)max_pending_events
    );
    if (pool->pool == NULL) {
        return luaL_error(state, "could not create transport worker pool");
    }
    return 1;
}

static int transport_pool_submit(lua_State *state)
{
    lua_transport_pool *pool = check_pool(state, 1);
    size_t host_size = 0;
    const char *host = luaL_checklstring(state, 2, &host_size);
    lua_Integer port = luaL_checkinteger(state, 3);
    size_t request_size = 0;
    const char *request = luaL_checklstring(state, 4, &request_size);
    lua_Integer timeout_ms = luaL_checkinteger(state, 5);
    lua_Integer total_timeout_ms = luaL_checkinteger(state, 6);
    lua_Integer max_response_bytes = luaL_checkinteger(state, 7);
    int use_tls = 0;
    if (lua_gettop(state) >= 8) {
        if (lua_type(state, 8) != LUA_TBOOLEAN) {
            return luaL_argerror(state, 8, "use_tls must be a boolean");
        }
        use_tls = lua_toboolean(state, 8);
    }

    if (host_size == 0 || memchr(host, '\0', host_size) != NULL) {
        return luaL_argerror(state, 2, "host must be a non-empty string without null bytes");
    }
    if (port <= 0 || port > UINT16_MAX) {
        return luaL_argerror(state, 3, "port must be between 1 and 65535");
    }
    if (request_size == 0) {
        return luaL_argerror(state, 4, "request must not be empty");
    }
    if (timeout_ms <= 0 || (uintmax_t)timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 5, "timeout must be a positive 32-bit integer");
    }
    if (total_timeout_ms <= 0 || (uintmax_t)total_timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 6, "total timeout must be a positive 32-bit integer");
    }
    if (max_response_bytes <= 0
        || (uintmax_t)max_response_bytes > (uintmax_t)SIZE_MAX) {
        return luaL_argerror(state, 7, "max_response_bytes must be a positive size");
    }

    uint64_t id = 0;
    aither_transport_pool_status status =
        aither_transport_pool_submit_with_options(
        pool->pool,
        host,
        (uint16_t)port,
        (const uint8_t *)request,
        request_size,
        (uint32_t)timeout_ms,
        (uint32_t)total_timeout_ms,
        (size_t)max_response_bytes,
        use_tls,
        &id
    );
    if (status == AITHER_POOL_QUEUE_FULL) {
        lua_pushnil(state);
        lua_pushliteral(state, "QUEUE_FULL");
        return 2;
    }
    if (status == AITHER_POOL_OUT_OF_MEMORY) {
        return luaL_error(state, "could not allocate transport task");
    }
    if (status != AITHER_POOL_OK) {
        return luaL_error(state, "transport task submission failed");
    }
    if (id > (uint64_t)LUA_MAXINTEGER) {
        (void)aither_transport_pool_cancel(pool->pool, id);
        return luaL_error(state, "transport task identifier exceeds Lua integer range");
    }
    lua_pushinteger(state, (lua_Integer)id);
    return 1;
}

static int transport_pool_cancel(lua_State *state)
{
    lua_transport_pool *pool = check_pool(state, 1);
    lua_Integer id = luaL_checkinteger(state, 2);
    if (id <= 0) {
        return luaL_argerror(state, 2, "task identifier must be positive");
    }

    aither_transport_pool_status status = aither_transport_pool_cancel(
        pool->pool,
        (uint64_t)id
    );
    if (status == AITHER_POOL_OK) {
        lua_pushboolean(state, 1);
        return 1;
    }
    lua_pushboolean(state, 0);
    lua_pushstring(state, status == AITHER_POOL_NOT_FOUND ? "NOT_FOUND" : "CLOSED");
    return 2;
}

static int transport_pool_stats(lua_State *state)
{
    lua_transport_pool *pool = check_pool(state, 1);
    aither_transport_pool_stats stats;
    if (!aither_transport_pool_get_stats(pool->pool, &stats)) {
        return luaL_error(state, "could not read transport worker pool statistics");
    }

    lua_createtable(state, 0, 4);
    lua_pushinteger(state, (lua_Integer)stats.workers_busy);
    lua_setfield(state, -2, "workers_busy");
    lua_pushinteger(state, (lua_Integer)stats.pool_queued);
    lua_setfield(state, -2, "pool_queued");
    lua_createtable(state, 0, 3);
    lua_pushnumber(state, stats.queue_wait_average_ms);
    lua_setfield(state, -2, "average");
    lua_pushnumber(state, (lua_Number)stats.queue_wait_max_ms);
    lua_setfield(state, -2, "maximum");
    lua_pushnumber(state, (lua_Number)stats.queue_wait_samples);
    lua_setfield(state, -2, "samples");
    lua_setfield(state, -2, "queue_wait_ms");
    return 1;
}

static const char *pool_event_type_name(aither_transport_pool_event_type type)
{
    switch (type) {
    case AITHER_POOL_EVENT_DATA:
        return "data";
    case AITHER_POOL_EVENT_COMPLETED:
        return "completed";
    case AITHER_POOL_EVENT_FAILED:
        return "failed";
    case AITHER_POOL_EVENT_CANCELLED:
        return "cancelled";
    default:
        return "unknown";
    }
}

static int transport_pool_poll(lua_State *state)
{
    lua_transport_pool *pool = check_pool(state, 1);
    lua_Integer event_limit = luaL_optinteger(
        state,
        2,
        DEFAULT_POLL_EVENT_LIMIT
    );
    if (event_limit <= 0 || event_limit > 65536) {
        return luaL_argerror(state, 2, "event_limit must be between 1 and 65536");
    }

    lua_createtable(state, (int)event_limit, 0);
    int result_index = lua_gettop(state);
    for (lua_Integer index = 1; index <= event_limit; index++) {
        aither_transport_pool_event event;
        memset(&event, 0, sizeof(event));
        if (!aither_transport_pool_poll(pool->pool, &event)) {
            break;
        }
        if (event.id > (uint64_t)LUA_MAXINTEGER) {
            aither_transport_pool_event_dispose(&event);
            return luaL_error(state, "transport task identifier exceeds Lua integer range");
        }

        lua_createtable(state, 0, 4);
        lua_pushinteger(state, (lua_Integer)event.id);
        lua_setfield(state, -2, "id");
        lua_pushstring(state, pool_event_type_name(event.type));
        lua_setfield(state, -2, "type");
        if (event.type == AITHER_POOL_EVENT_DATA) {
            lua_pushlstring(state, (const char *)event.data, event.data_size);
            lua_setfield(state, -2, "data");
        } else if (event.type == AITHER_POOL_EVENT_FAILED) {
            lua_pushstring(state, aither_transport_status_name(event.status));
            lua_setfield(state, -2, "error");
        }
        lua_rawseti(state, result_index, (lua_Integer)index);
        aither_transport_pool_event_dispose(&event);
    }
    return 1;
}

static int transport_pool_wait(lua_State *state)
{
    lua_transport_pool *pool = check_pool(state, 1);
    lua_Integer timeout_ms = luaL_checkinteger(state, 2);
    if (timeout_ms < 0 || (uintmax_t)timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 2,
            "timeout must be a non-negative 32-bit integer");
    }
    lua_pushboolean(
        state,
        aither_transport_pool_wait(pool->pool, (uint32_t)timeout_ms)
    );
    return 1;
}

static int transport_pool_close(lua_State *state)
{
    lua_transport_pool *pool = (lua_transport_pool *)luaL_checkudata(
        state,
        1,
        POOL_METATABLE
    );
    if (pool->pool != NULL) {
        aither_transport_pool_destroy(pool->pool);
        pool->pool = NULL;
    }
    return 0;
}

static int transport_pool_gc(lua_State *state)
{
    lua_transport_pool *pool = (lua_transport_pool *)lua_touserdata(state, 1);
    if (pool != NULL && pool->pool != NULL) {
        aither_transport_pool_destroy(pool->pool);
        pool->pool = NULL;
    }
    return 0;
}

/*
 * Crypto primitives for protocol authentication (for example PostgreSQL
 * SCRAM-SHA-256 and MD5 password authentication). Inputs and outputs
 * are binary strings; empty inputs are valid where the algorithm
 * allows them.
 */

static int transport_crypto_digest(
    lua_State *state,
    const EVP_MD *digest,
    const char *name
)
{
    size_t data_size = 0;
    const char *data = check_string_argument(state, 1, &data_size);

    unsigned char output[EVP_MAX_MD_SIZE];
    unsigned int output_size = 0;
    if (EVP_Digest(data, data_size, output, &output_size, digest, NULL)
        != 1) {
        return luaL_error(state, "%s digest failed", name);
    }
    lua_pushlstring(state, (const char *)output, output_size);
    return 1;
}

static int transport_crypto_sha256(lua_State *state)
{
    return transport_crypto_digest(state, EVP_sha256(), "SHA-256");
}

static int transport_crypto_md5(lua_State *state)
{
    return transport_crypto_digest(state, EVP_md5(), "MD5");
}

static int transport_crypto_hmac_sha256(lua_State *state)
{
    size_t key_size = 0;
    const char *key = check_string_argument(state, 1, &key_size);
    size_t data_size = 0;
    const char *data = check_string_argument(state, 2, &data_size);
    if (key_size > (size_t)INT_MAX) {
        return luaL_argerror(state, 1, "key is too large");
    }

    unsigned char output[EVP_MAX_MD_SIZE];
    size_t output_size = 0;
#if OPENSSL_VERSION_NUMBER >= 0x30000000L
    EVP_MAC *mac = EVP_MAC_fetch(NULL, "HMAC", NULL);
    EVP_MAC_CTX *context = mac == NULL ? NULL : EVP_MAC_CTX_new(mac);
    char digest_name[] = "SHA256";
    OSSL_PARAM parameters[2];
    parameters[0] = OSSL_PARAM_construct_utf8_string(
        OSSL_MAC_PARAM_DIGEST,
        digest_name,
        0
    );
    parameters[1] = OSSL_PARAM_construct_end();
    int success = context != NULL
        && EVP_MAC_init(
            context,
            (const unsigned char *)key,
            key_size,
            parameters
        ) == 1
        && EVP_MAC_update(
            context,
            (const unsigned char *)data,
            data_size
        ) == 1
        && EVP_MAC_final(
            context,
            output,
            &output_size,
            sizeof(output)
        ) == 1;
    if (context != NULL) {
        EVP_MAC_CTX_free(context);
    }
    if (mac != NULL) {
        EVP_MAC_free(mac);
    }
#else
    unsigned int hmac_size = 0;
    int success = HMAC(
        EVP_sha256(),
        key,
        (int)key_size,
        (const unsigned char *)data,
        data_size,
        output,
        &hmac_size
    ) != NULL;
    output_size = hmac_size;
#endif
    if (!success) {
        return luaL_error(state, "HMAC-SHA-256 failed");
    }
    lua_pushlstring(state, (const char *)output, output_size);
    return 1;
}

static int transport_crypto_pbkdf2_sha256(lua_State *state)
{
    size_t password_size = 0;
    const char *password = check_string_argument(state, 1, &password_size);
    size_t salt_size = 0;
    const char *salt = check_string_argument(state, 2, &salt_size);
    lua_Integer iterations = luaL_checkinteger(state, 3);
    lua_Integer key_length = luaL_checkinteger(state, 4);
    if (password_size > (size_t)INT_MAX) {
        return luaL_argerror(state, 1, "password is too large");
    }
    if (salt_size > (size_t)INT_MAX) {
        return luaL_argerror(state, 2, "salt is too large");
    }
    if (iterations <= 0 || iterations > CRYPTO_MAX_PBKDF2_ITERATIONS) {
        return luaL_argerror(state, 3,
            "iterations must be between 1 and 10000000");
    }
    if (key_length <= 0 || key_length > CRYPTO_MAX_PBKDF2_KEY_LENGTH) {
        return luaL_argerror(state, 4,
            "key_length must be between 1 and 1024");
    }

    unsigned char *output = (unsigned char *)malloc((size_t)key_length);
    if (output == NULL) {
        return luaL_error(state, "could not allocate derived key buffer");
    }

#if OPENSSL_VERSION_NUMBER >= 0x30000000L
    EVP_KDF *kdf = EVP_KDF_fetch(NULL, "PBKDF2", NULL);
    EVP_KDF_CTX *context = kdf == NULL ? NULL : EVP_KDF_CTX_new(kdf);
    char digest_name[] = "SHA256";
    unsigned int iteration_count = (unsigned int)iterations;
    OSSL_PARAM parameters[5];
    parameters[0] = OSSL_PARAM_construct_utf8_string(
        OSSL_KDF_PARAM_DIGEST,
        digest_name,
        0
    );
    parameters[1] = OSSL_PARAM_construct_octet_string(
        OSSL_KDF_PARAM_PASSWORD,
        (void *)password,
        password_size
    );
    parameters[2] = OSSL_PARAM_construct_octet_string(
        OSSL_KDF_PARAM_SALT,
        (void *)salt,
        salt_size
    );
    parameters[3] = OSSL_PARAM_construct_uint(
        OSSL_KDF_PARAM_ITER,
        &iteration_count
    );
    parameters[4] = OSSL_PARAM_construct_end();
    int success = context != NULL
        && EVP_KDF_derive(
            context,
            output,
            (size_t)key_length,
            parameters
        ) == 1;
    if (context != NULL) {
        EVP_KDF_CTX_free(context);
    }
    if (kdf != NULL) {
        EVP_KDF_free(kdf);
    }
#else
    int success = PKCS5_PBKDF2_HMAC(
        password,
        (int)password_size,
        (const unsigned char *)salt,
        (int)salt_size,
        (int)iterations,
        EVP_sha256(),
        (int)key_length,
        output
    ) == 1;
#endif
    if (!success) {
        OPENSSL_cleanse(output, (size_t)key_length);
        free(output);
        return luaL_error(state, "PBKDF2-HMAC-SHA-256 failed");
    }
    lua_pushlstring(state, (const char *)output, (size_t)key_length);
    OPENSSL_cleanse(output, (size_t)key_length);
    free(output);
    return 1;
}

static int transport_crypto_random_bytes(lua_State *state)
{
    lua_Integer count = luaL_checkinteger(state, 1);
    if (count <= 0 || count > CRYPTO_MAX_RANDOM_BYTES) {
        return luaL_argerror(state, 1,
            "count must be between 1 and 65536");
    }

    unsigned char *output = (unsigned char *)malloc((size_t)count);
    if (output == NULL) {
        return luaL_error(state, "could not allocate random bytes buffer");
    }
    if (RAND_bytes(output, (int)count) != 1) {
        OPENSSL_cleanse(output, (size_t)count);
        free(output);
        return luaL_error(state, "secure random generation failed");
    }
    lua_pushlstring(state, (const char *)output, (size_t)count);
    OPENSSL_cleanse(output, (size_t)count);
    free(output);
    return 1;
}

static const luaL_Reg channel_methods[] = {
    { "send", transport_channel_send },
    { "receive", transport_channel_receive },
    { "try_receive", transport_channel_try_receive },
    { "start_tls", transport_channel_start_tls },
    { "tls_channel_binding", transport_channel_tls_channel_binding },
    { "close", transport_channel_close },
    { NULL, NULL }
};

static const luaL_Reg listener_methods[] = {
    { "accept", transport_listener_accept },
    { "port", transport_listener_port },
    { "close", transport_listener_close },
    { NULL, NULL }
};

static const luaL_Reg pool_methods[] = {
    { "submit", transport_pool_submit },
    { "cancel", transport_pool_cancel },
    { "poll", transport_pool_poll },
    { "wait", transport_pool_wait },
    { "stats", transport_pool_stats },
    { "close", transport_pool_close },
    { NULL, NULL }
};

static const luaL_Reg native_functions[] = {
    { "open_tcp", transport_open_tcp },
    { "open_tls", transport_open_tls },
    { "register_cancel_token", transport_register_cancel_token },
    { "unregister_cancel_token", transport_unregister_cancel_token },
    { "cancel_token_cancelled", transport_cancel_token_cancelled },
    { "listen_tcp", transport_listen_tcp },
    { "new_worker_pool", transport_pool_new },
    { "monotonic_ms", transport_monotonic_ms },
    { "sleep_ms", transport_sleep_ms },
    { "install_shutdown_handlers", transport_install_shutdown_handlers },
    { "shutdown_requested", transport_shutdown_requested },
    { "sha256", transport_crypto_sha256 },
    { "md5", transport_crypto_md5 },
    { "hmac_sha256", transport_crypto_hmac_sha256 },
    { "pbkdf2_sha256", transport_crypto_pbkdf2_sha256 },
    { "random_bytes", transport_crypto_random_bytes },
    { NULL, NULL }
};

static void ensure_cancel_token_registry(lua_State *state)
{
    lua_rawgetp(state, LUA_REGISTRYINDEX, &cancellation_tokens_registry_key);
    if (!lua_istable(state, -1)) {
        lua_pop(state, 1);
        lua_newtable(state);
        lua_rawsetp(state, LUA_REGISTRYINDEX, &cancellation_tokens_registry_key);
    } else {
        lua_pop(state, 1);
    }
}

#ifdef _WIN32
__declspec(dllexport)
#endif
int luaopen_aither_transport__native(lua_State *state)
{
    luaL_checkversion(state);
    ensure_cancel_token_registry(state);

    luaL_newmetatable(state, CHANNEL_METATABLE);
    luaL_setfuncs(state, channel_methods, 0);
    lua_pushvalue(state, -1);
    lua_setfield(state, -2, "__index");
    lua_pushcfunction(state, transport_channel_gc);
    lua_setfield(state, -2, "__gc");
    lua_pop(state, 1);

    luaL_newmetatable(state, LISTENER_METATABLE);
    luaL_setfuncs(state, listener_methods, 0);
    lua_pushvalue(state, -1);
    lua_setfield(state, -2, "__index");
    lua_pushcfunction(state, transport_listener_gc);
    lua_setfield(state, -2, "__gc");
    lua_pop(state, 1);

    luaL_newmetatable(state, POOL_METATABLE);
    luaL_setfuncs(state, pool_methods, 0);
    lua_pushvalue(state, -1);
    lua_setfield(state, -2, "__index");
    lua_pushcfunction(state, transport_pool_gc);
    lua_setfield(state, -2, "__gc");
    lua_pop(state, 1);

    luaL_newlib(state, native_functions);
    lua_pushboolean(state, 1);
    lua_setfield(state, -2, "supports_cancellation");
    return 1;
}
