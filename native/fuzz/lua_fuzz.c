/*
 * libFuzzer harness for the Lua HTTP request parser and JSON codec.
 *
 * Build with -DAITHER_FUZZ_TARGET_HTTP or -DAITHER_FUZZ_TARGET_JSON.
 * Without libFuzzer (AITHER_FUZZ_STANDALONE), the same binary replays seed
 * corpus files named on the command line, which is how CTest exercises the
 * committed corpus under the regular sanitizer build.
 *
 * Resource assertions, not only crash-freedom:
 * - input is capped at 64 KiB before it reaches Lua;
 * - the Lua allocator is capped at 32 MiB for the whole process;
 * - an instruction hook aborts a single input after 2,000,000 VM
 *   instructions;
 * - HTTP results must respect header/body limits;
 * - JSON results must respect the codec depth limit and re-encode to a
 *   bounded size.
 */
#include <lauxlib.h>
#include <lua.h>
#include <lualib.h>

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef AITHER_FUZZ_SRC_DIR
#define AITHER_FUZZ_SRC_DIR "src"
#endif

#define MAX_INPUT_BYTES (64u * 1024u)
#define MAX_LUA_MEMORY_BYTES ((size_t)32 * 1024 * 1024)
#define MAX_INSTRUCTIONS 2000000
#define INSTRUCTION_INTERVAL 10000

typedef struct {
    size_t bytes_in_use;
} memory_limit;

static void *bounded_allocator(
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
    size_t retained = old_size <= limit->bytes_in_use
        ? limit->bytes_in_use - old_size
        : 0;
    if (new_size == 0) {
        free(pointer);
        limit->bytes_in_use = retained;
        return NULL;
    }
    if (retained > MAX_LUA_MEMORY_BYTES
        || new_size > MAX_LUA_MEMORY_BYTES - retained) {
        return NULL;
    }
    void *allocation = realloc(pointer, new_size);
    if (allocation != NULL) {
        limit->bytes_in_use = retained + new_size;
    }
    return allocation;
}

static int instruction_budget = 0;

static void instruction_hook(lua_State *state, lua_Debug *debug)
{
    (void)debug;
    instruction_budget -= INSTRUCTION_INTERVAL;
    if (instruction_budget <= 0) {
        luaL_error(state, "fuzz instruction budget exceeded");
    }
}

#if defined(AITHER_FUZZ_TARGET_HTTP)
static const char *const TARGET_CHUNK =
    "local Parser = require('aither.service.http_parser')\n"
    "return function(input)\n"
    "  local request, status = Parser.parse_request(input, 8080, {\n"
    "    max_header_bytes = 16384,\n"
    "    max_request_bytes = 1048576,\n"
    "    max_headers = 100,\n"
    "  })\n"
    "  if request == nil then\n"
    "    assert(status == 400 or status == 413 or status == 431,\n"
    "      'unexpected parser status ' .. tostring(status))\n"
    "    return\n"
    "  end\n"
    "  assert(type(request.method) == 'string' and #request.method <= 32)\n"
    "  assert(request.path:sub(1, 1) == '/')\n"
    "  assert(request.version == '1.0' or request.version == '1.1')\n"
    "  assert(#request.body == request.content_length)\n"
    "  assert(request.content_length <= 1048576)\n"
    "  local headers = 0\n"
    "  for name, value in pairs(request.headers) do\n"
    "    headers = headers + 1\n"
    "    assert(name == name:lower())\n"
    "    assert(not value:find('[%z\\1-\\8\\11\\12\\14-\\31\\127]'))\n"
    "  end\n"
    "  assert(headers <= 100)\n"
    "end\n";
#elif defined(AITHER_FUZZ_TARGET_JSON)
static const char *const TARGET_CHUNK =
    "local JSON = require('aither.codecs.json')\n"
    "return function(input)\n"
    "  local ok, value = pcall(JSON.decode, input)\n"
    "  if not ok then\n"
    "    assert(type(value) == 'string')\n"
    "    assert(value:find('^JSON decode error at byte %d+: '),\n"
    "      'unexpected JSON error: ' .. tostring(value))\n"
    "    return\n"
    "  end\n"
    "  local encoded = JSON.encode(value)\n"
    "  assert(#encoded <= 8 * #input + 64,\n"
    "    'JSON re-encode expanded beyond the bound')\n"
    "  local ok_again, failure = pcall(JSON.decode, encoded)\n"
    "  assert(ok_again, 're-encoded JSON did not decode: ' .. tostring(failure))\n"
    "end\n";
#else
#error "Define AITHER_FUZZ_TARGET_HTTP or AITHER_FUZZ_TARGET_JSON"
#endif

static lua_State *fuzz_state = NULL;
static memory_limit fuzz_memory = { 0 };

static int initialize_state(void)
{
    fuzz_state = lua_newstate(bounded_allocator, &fuzz_memory, 0u);
    if (fuzz_state == NULL) {
        return 0;
    }
    luaL_openlibs(fuzz_state);

    lua_getglobal(fuzz_state, "package");
    lua_pushstring(
        fuzz_state,
        AITHER_FUZZ_SRC_DIR "/?.lua;" AITHER_FUZZ_SRC_DIR "/?/init.lua"
    );
    lua_setfield(fuzz_state, -2, "path");
    lua_pop(fuzz_state, 1);

    if (luaL_loadstring(fuzz_state, TARGET_CHUNK) != LUA_OK
        || lua_pcall(fuzz_state, 0, 1, 0) != LUA_OK
        || lua_type(fuzz_state, -1) != LUA_TFUNCTION) {
        fprintf(
            stderr,
            "fuzz target failed to load: %s\n",
            lua_tostring(fuzz_state, -1)
        );
        return 0;
    }
    return 1;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    if (size > MAX_INPUT_BYTES) {
        return 0;
    }
    if (fuzz_state == NULL && !initialize_state()) {
        abort();
    }

    lua_pushvalue(fuzz_state, -1);
    lua_pushlstring(fuzz_state, (const char *)data, size);
    instruction_budget = MAX_INSTRUCTIONS;
    lua_sethook(
        fuzz_state,
        instruction_hook,
        LUA_MASKCOUNT,
        INSTRUCTION_INTERVAL
    );
    int status = lua_pcall(fuzz_state, 1, 0, 0);
    lua_sethook(fuzz_state, NULL, 0, 0);
    if (status != LUA_OK) {
        const char *message = lua_tostring(fuzz_state, -1);
        fprintf(
            stderr,
            "fuzz target assertion failed: %s\n",
            message == NULL ? "(non-string error)" : message
        );
        lua_pop(fuzz_state, 1);
        abort();
    }
    return 0;
}

#ifdef AITHER_FUZZ_STANDALONE
static int replay_file(const char *path)
{
    FILE *file = fopen(path, "rb");
    if (file == NULL) {
        fprintf(stderr, "cannot open corpus file: %s\n", path);
        return 0;
    }
    uint8_t *buffer = (uint8_t *)malloc(MAX_INPUT_BYTES + 1);
    if (buffer == NULL) {
        fclose(file);
        return 0;
    }
    size_t size = fread(buffer, 1, MAX_INPUT_BYTES + 1, file);
    int read_failed = ferror(file);
    fclose(file);
    if (read_failed) {
        fprintf(stderr, "cannot read corpus file: %s\n", path);
        free(buffer);
        return 0;
    }
    LLVMFuzzerTestOneInput(buffer, size);
    free(buffer);
    return 1;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s <corpus-file>...\n", argv[0]);
        return 2;
    }
    for (int index = 1; index < argc; index++) {
        if (!replay_file(argv[index])) {
            return 1;
        }
    }
    printf("replayed %d corpus files\n", argc - 1);
    return 0;
}
#endif
