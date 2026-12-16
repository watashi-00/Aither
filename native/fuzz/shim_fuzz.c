/*
 * libFuzzer harness for shim value-tree conversion (host values -> Lua
 * tables -> host values) through the echo method of the shim test
 * bootstrap.
 *
 * Input is a compact typed-value encoding, one tag byte per node:
 *   0 null | 1 boolean + 1 byte | 2 number + 8 bytes (double)
 *   3 string + 1 length byte + bytes
 *   4 array + 1 count byte + children
 *   5 object + 1 count byte + (1 key-length byte + key + child)*
 *   6 light userdata sentinel | any other tag: invalid value type
 *
 * Invalid booleans, non-finite numbers, duplicate keys, over-deep trees
 * (the decoder allows depth 80, the shim limit is 64) and invalid types
 * are all reachable. Resource assertions: input capped at 64 KiB, decoded
 * tree capped at 512 nodes, and any successful result must respect the
 * shim depth limit and a bounded node/string total before it is cleared.
 *
 * Without libFuzzer (AITHER_FUZZ_STANDALONE), the same binary replays seed
 * corpus files named on the command line for CTest.
 */
#include "aither/shim.h"

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef AITHER_FUZZ_BOOTSTRAP_PATH
#define AITHER_FUZZ_BOOTSTRAP_PATH "native/tests/shim_test_bootstrap.lua"
#endif
#ifndef AITHER_FUZZ_SRC_DIR
#define AITHER_FUZZ_SRC_DIR "src"
#endif

#define MAX_INPUT_BYTES (64u * 1024u)
#define MAX_DECODE_DEPTH 80
#define MAX_NODES 512
#define MAX_RESULT_DEPTH 64
#define MAX_RESULT_NODES 4096

typedef struct allocation {
    void *pointer;
    struct allocation *next;
} allocation;

typedef struct {
    const uint8_t *data;
    size_t size;
    size_t position;
    size_t nodes;
    allocation *allocations;
    int failed;
} decoder;

static void *track(decoder *state, void *pointer)
{
    if (pointer == NULL) {
        state->failed = 1;
        return NULL;
    }
    allocation *node = (allocation *)malloc(sizeof(*node));
    if (node == NULL) {
        free(pointer);
        state->failed = 1;
        return NULL;
    }
    node->pointer = pointer;
    node->next = state->allocations;
    state->allocations = node;
    return pointer;
}

static void free_allocations(decoder *state)
{
    allocation *node = state->allocations;
    while (node != NULL) {
        allocation *next = node->next;
        free(node->pointer);
        free(node);
        node = next;
    }
    state->allocations = NULL;
}

static int take_byte(decoder *state, uint8_t *out)
{
    if (state->position >= state->size) {
        return 0;
    }
    *out = state->data[state->position++];
    return 1;
}

static int take_bytes(decoder *state, size_t count, const uint8_t **out)
{
    if (count > state->size - state->position) {
        return 0;
    }
    *out = state->data + state->position;
    state->position += count;
    return 1;
}

static aither_shim_value *decode_value(decoder *state, size_t depth);

static aither_shim_value *new_value(decoder *state)
{
    if (state->nodes >= MAX_NODES) {
        state->failed = 1;
        return NULL;
    }
    state->nodes++;
    aither_shim_value *value = (aither_shim_value *)track(
        state,
        calloc(1, sizeof(*value))
    );
    return value;
}

static aither_shim_value *decode_value(decoder *state, size_t depth)
{
    if (depth > MAX_DECODE_DEPTH) {
        state->failed = 1;
        return NULL;
    }
    uint8_t tag = 0;
    if (!take_byte(state, &tag)) {
        /* Truncated input decodes as null so prefixes stay interesting. */
        aither_shim_value *value = new_value(state);
        if (value != NULL) {
            value->type = AITHER_SHIM_VALUE_NULL;
        }
        return value;
    }

    aither_shim_value *value = new_value(state);
    if (value == NULL) {
        return NULL;
    }

    switch (tag) {
    case 0:
        value->type = AITHER_SHIM_VALUE_NULL;
        return value;
    case 1: {
        uint8_t boolean = 0;
        take_byte(state, &boolean);
        value->type = AITHER_SHIM_VALUE_BOOLEAN;
        value->as.boolean = boolean;
        return value;
    }
    case 2: {
        const uint8_t *bytes = NULL;
        double number = 0;
        if (take_bytes(state, sizeof(number), &bytes)) {
            memcpy(&number, bytes, sizeof(number));
        }
        value->type = AITHER_SHIM_VALUE_NUMBER;
        value->as.number = number;
        return value;
    }
    case 3: {
        uint8_t length = 0;
        const uint8_t *bytes = NULL;
        take_byte(state, &length);
        if (!take_bytes(state, length, &bytes)) {
            length = (uint8_t)(state->size - state->position);
            bytes = state->data + state->position;
            state->position = state->size;
        }
        char *copy = (char *)track(state, malloc((size_t)length + 1));
        if (copy == NULL) {
            return NULL;
        }
        memcpy(copy, bytes, length);
        copy[length] = '\0';
        value->type = AITHER_SHIM_VALUE_STRING;
        value->as.string.data = copy;
        value->as.string.length = length;
        return value;
    }
    case 4: {
        uint8_t count = 0;
        take_byte(state, &count);
        aither_shim_value *values = count == 0
            ? NULL
            : (aither_shim_value *)track(
                state,
                calloc(count, sizeof(*values))
            );
        if (count > 0 && values == NULL) {
            return NULL;
        }
        value->type = AITHER_SHIM_VALUE_ARRAY;
        value->as.array.values = values;
        value->as.array.count = count;
        for (size_t index = 0; index < count; index++) {
            aither_shim_value *child = decode_value(state, depth + 1);
            if (child == NULL) {
                return NULL;
            }
            values[index] = *child;
        }
        return value;
    }
    case 5: {
        uint8_t count = 0;
        take_byte(state, &count);
        aither_shim_entry *entries = count == 0
            ? NULL
            : (aither_shim_entry *)track(
                state,
                calloc(count, sizeof(*entries))
            );
        if (count > 0 && entries == NULL) {
            return NULL;
        }
        value->type = AITHER_SHIM_VALUE_OBJECT;
        value->as.object.entries = entries;
        value->as.object.count = count;
        for (size_t index = 0; index < count; index++) {
            uint8_t key_length = 0;
            const uint8_t *key_bytes = NULL;
            take_byte(state, &key_length);
            if (!take_bytes(state, key_length, &key_bytes)) {
                key_length = (uint8_t)(state->size - state->position);
                key_bytes = state->data + state->position;
                state->position = state->size;
            }
            char *key = (char *)track(
                state,
                malloc((size_t)key_length + 1)
            );
            if (key == NULL) {
                return NULL;
            }
            memcpy(key, key_bytes, key_length);
            key[key_length] = '\0';
            aither_shim_value *child = decode_value(state, depth + 1);
            if (child == NULL) {
                return NULL;
            }
            entries[index].key = key;
            entries[index].value = child;
        }
        return value;
    }
    case 6:
        value->type = AITHER_SHIM_VALUE_LIGHTUSERDATA;
        value->as.lightuserdata = (void *)(uintptr_t)0xA17E;
        return value;
    default:
        value->type = (aither_shim_value_type)tag;
        return value;
    }
}

static int validate_result(
    const aither_shim_value *value,
    size_t depth,
    size_t *nodes,
    size_t *string_bytes
)
{
    if (value == NULL || depth > MAX_RESULT_DEPTH) {
        return 0;
    }
    *nodes += 1;
    if (*nodes > MAX_RESULT_NODES) {
        return 0;
    }
    switch (value->type) {
    case AITHER_SHIM_VALUE_NULL:
    case AITHER_SHIM_VALUE_BOOLEAN:
    case AITHER_SHIM_VALUE_NUMBER:
        return 1;
    case AITHER_SHIM_VALUE_STRING:
        if (value->as.string.data == NULL
            && value->as.string.length != 0) {
            return 0;
        }
        *string_bytes += value->as.string.length;
        return *string_bytes <= MAX_INPUT_BYTES;
    case AITHER_SHIM_VALUE_ARRAY:
        if (value->as.array.count > 0 && value->as.array.values == NULL) {
            return 0;
        }
        for (size_t index = 0; index < value->as.array.count; index++) {
            if (!validate_result(
                    &value->as.array.values[index],
                    depth + 1,
                    nodes,
                    string_bytes
                )) {
                return 0;
            }
        }
        return 1;
    case AITHER_SHIM_VALUE_OBJECT:
        if (value->as.object.count > 0 && value->as.object.entries == NULL) {
            return 0;
        }
        for (size_t index = 0; index < value->as.object.count; index++) {
            const aither_shim_entry *entry = &value->as.object.entries[index];
            if (entry->key == NULL || entry->value == NULL) {
                return 0;
            }
            *string_bytes += strlen(entry->key);
            if (!validate_result(
                    entry->value,
                    depth + 1,
                    nodes,
                    string_bytes
                )) {
                return 0;
            }
        }
        return 1;
    default:
        return 0;
    }
}

static aither_shim *fuzz_shim = NULL;

static int initialize_shim(void)
{
    const aither_shim_options options = {
        sizeof(aither_shim_options),
        AITHER_FUZZ_BOOTSTRAP_PATH,
        AITHER_FUZZ_SRC_DIR "/?.lua;" AITHER_FUZZ_SRC_DIR "/?/init.lua",
        NULL,
        NULL
    };
    aither_shim_error error = { 0 };
    aither_shim_status status =
        aither_shim_create(&options, &fuzz_shim, &error);
    if (status != AITHER_SHIM_OK) {
        fprintf(
            stderr,
            "fuzz shim failed to initialize: %s\n",
            error.message == NULL ? aither_shim_status_name(status)
                                  : error.message
        );
        aither_shim_error_clear(&error);
        return 0;
    }
    return 1;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
    if (size > MAX_INPUT_BYTES) {
        return 0;
    }
    if (fuzz_shim == NULL && !initialize_shim()) {
        abort();
    }

    decoder state = { data, size, 0, 0, NULL, 0 };
    aither_shim_value *decoded = decode_value(&state, 0);
    if (decoded == NULL || state.failed) {
        free_allocations(&state);
        return 0;
    }

    aither_shim_value arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { decoded, 1 } }
    };
    aither_shim_value result = { 0 };
    aither_shim_error error = { 0 };
    aither_shim_status status = aither_shim_invoke(
        fuzz_shim,
        "echo",
        &arguments,
        &result,
        &error
    );

    int valid = 1;
    if (status == AITHER_SHIM_OK) {
        size_t nodes = 0;
        size_t string_bytes = 0;
        valid = error.message == NULL
            && validate_result(&result, 0, &nodes, &string_bytes);
    } else {
        valid = (status == AITHER_SHIM_INVALID_ARGUMENT
                || status == AITHER_SHIM_LUA_ERROR
                || status == AITHER_SHIM_INVALID_RESPONSE
                || status == AITHER_SHIM_OUT_OF_MEMORY)
            && error.message != NULL;
    }
    aither_shim_value_clear(&result);
    aither_shim_error_clear(&error);
    free_allocations(&state);
    if (!valid) {
        fprintf(stderr, "fuzz shim result violated its contract\n");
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
