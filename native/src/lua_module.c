#include "aither/transport.h"

#include <lauxlib.h>
#include <lua.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define CHANNEL_METATABLE "aither.transport.channel"
#define DEFAULT_TIMEOUT_MS 5000
#define DEFAULT_RECEIVE_CAPACITY 8192

typedef struct {
    aither_transport_channel *channel;
    uint32_t timeout_ms;
} lua_transport_channel;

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

    aither_transport_status status = aither_transport_channel_send(
        channel->channel,
        (const uint8_t *)data,
        size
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

static int transport_open_tcp(lua_State *state)
{
    size_t host_size = 0;
    const char *host = luaL_checklstring(state, 1, &host_size);
    lua_Integer port = luaL_checkinteger(state, 2);
    lua_Integer timeout_ms = luaL_optinteger(
        state,
        3,
        DEFAULT_TIMEOUT_MS
    );

    if (memchr(host, '\0', host_size) != NULL) {
        return luaL_argerror(state, 1, "host must not contain a null byte");
    }
    if (port <= 0 || port > UINT16_MAX) {
        return luaL_argerror(state, 2, "port must be between 1 and 65535");
    }
    if (timeout_ms <= 0 || (uintmax_t)timeout_ms > UINT32_MAX) {
        return luaL_argerror(state, 3, "timeout must be a positive number of milliseconds");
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

    aither_transport_status status = aither_transport_tcp_open(
        host,
        (uint16_t)port,
        (uint32_t)timeout_ms,
        &channel->channel
    );
    if (status != AITHER_TRANSPORT_OK) {
        lua_pop(state, 1);
        return luaL_error(state, "transport open failed: %s",
            aither_transport_status_name(status));
    }

    return 1;
}

static const luaL_Reg channel_methods[] = {
    { "send", transport_channel_send },
    { "receive", transport_channel_receive },
    { "close", transport_channel_close },
    { NULL, NULL }
};

static const luaL_Reg native_functions[] = {
    { "open_tcp", transport_open_tcp },
    { NULL, NULL }
};

#ifdef _WIN32
__declspec(dllexport)
#endif
int luaopen_aither_transport__native(lua_State *state)
{
    luaL_checkversion(state);

    luaL_newmetatable(state, CHANNEL_METATABLE);
    luaL_setfuncs(state, channel_methods, 0);
    lua_pushvalue(state, -1);
    lua_setfield(state, -2, "__index");
    lua_pushcfunction(state, transport_channel_gc);
    lua_setfield(state, -2, "__gc");
    lua_pop(state, 1);

    luaL_newlib(state, native_functions);
    return 1;
}
