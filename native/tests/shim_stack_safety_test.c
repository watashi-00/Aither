#include "shim_test_api.h"

#include <float.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define TEST_NESTING_DEPTH 64
#define TEST_ARGUMENT_COUNT 512

typedef struct {
    int fail_allocations;
} failing_allocator_state;

static void *test_allocator(
    void *userdata,
    void *pointer,
    size_t old_size,
    size_t new_size
)
{
    (void)old_size;
    failing_allocator_state *state = (failing_allocator_state *)userdata;
    if (new_size == 0) {
        free(pointer);
        return NULL;
    }
    if (state->fail_allocations) {
        return NULL;
    }
    return realloc(pointer, new_size);
}

static void fail_allocations_after_enter(void *userdata)
{
    failing_allocator_state *state = (failing_allocator_state *)userdata;
    state->fail_allocations = 1;
}

static int check_nested_number(const aither_shim_value *value, double expected)
{
    for (size_t depth = 0; depth < TEST_NESTING_DEPTH; depth++) {
        if (value->type != AITHER_SHIM_VALUE_ARRAY
            || value->as.array.count != 1
            || value->as.array.values == NULL) {
            return 0;
        }
        value = &value->as.array.values[0];
    }
    return value->type == AITHER_SHIM_VALUE_NUMBER
        && value->as.number == expected;
}

static int invoke_expect_oom(
    aither_shim *shim,
    const char *method,
    const aither_shim_value *arguments,
    aither_shim_value *result,
    aither_shim_error *error
)
{
    return aither_shim_invoke(shim, method, arguments, result, error)
            == AITHER_SHIM_OUT_OF_MEMORY
        && error->code == AITHER_SHIM_OUT_OF_MEMORY;
}

static int invoke_number_round_trip(
    aither_shim *shim,
    double number,
    aither_shim_error *error
)
{
    aither_shim_value argument = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = number }
    };
    aither_shim_value arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &argument, 1 } }
    };
    aither_shim_value result = { 0 };

    aither_shim_status status = aither_shim_invoke(
        shim,
        "echo",
        &arguments,
        &result,
        error
    );
    int matches = status == AITHER_SHIM_OK
        && result.type == AITHER_SHIM_VALUE_NUMBER
        && result.as.number == number
        && (number != 0.0 || signbit(result.as.number) == signbit(number));
    if (!matches) {
        fprintf(
            stderr,
            "Numeric boundary round-trip failed for %.17g: %s\n",
            number,
            error->message == NULL ? "unexpected result" : error->message
        );
    }

    aither_shim_value_clear(&result);
    return matches;
}

static int invoke_expect_invalid_number(
    aither_shim *shim,
    double number,
    aither_shim_error *error
)
{
    aither_shim_value argument = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = number }
    };
    aither_shim_value arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &argument, 1 } }
    };
    aither_shim_value result = { 0 };

    aither_shim_status status = aither_shim_invoke(
        shim,
        "echo",
        &arguments,
        &result,
        error
    );
    int rejected = status == AITHER_SHIM_INVALID_ARGUMENT
        && error->code == AITHER_SHIM_INVALID_ARGUMENT;
    if (!rejected) {
        fprintf(stderr, "Shim accepted a non-finite numeric input\n");
    }

    aither_shim_value_clear(&result);
    aither_shim_error_clear(error);
    return rejected;
}

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "Expected path to the Shim test bootstrap\n");
        return 2;
    }

    int passed = 0;
    aither_shim *shim = NULL;
    aither_shim_error error = { 0 };
    aither_shim_value result = { 0 };
    failing_allocator_state allocator_state = { 0 };
    const aither_shim_options options = {
        sizeof(aither_shim_options),
        argv[1],
        NULL,
        NULL,
        NULL
    };

    allocator_state.fail_allocations = 1;
    if (aither_shim_test_create(
            &options,
            &shim,
            &error,
            test_allocator,
            &allocator_state,
            NULL,
            NULL
        ) != AITHER_SHIM_OUT_OF_MEMORY
        || shim != NULL
        || error.code != AITHER_SHIM_OUT_OF_MEMORY) {
        fprintf(stderr, "Shim did not report Lua state allocation failure\n");
        goto cleanup;
    }
    aither_shim_error_clear(&error);

    allocator_state.fail_allocations = 0;
    if (aither_shim_test_create(
            &options,
            &shim,
            &error,
            test_allocator,
            &allocator_state,
            fail_allocations_after_enter,
            &allocator_state
        ) != AITHER_SHIM_OUT_OF_MEMORY
        || shim != NULL
        || error.code != AITHER_SHIM_OUT_OF_MEMORY) {
        fprintf(stderr, "Shim did not protect Lua initialization from OOM\n");
        goto cleanup;
    }
    aither_shim_error_clear(&error);

    allocator_state.fail_allocations = 0;
    if (aither_shim_test_create(
            &options,
            &shim,
            &error,
            test_allocator,
            &allocator_state,
            NULL,
            NULL
        ) != AITHER_SHIM_OK
        || shim == NULL) {
        fprintf(stderr, "Could not create Shim for stack safety tests\n");
        goto cleanup;
    }
    aither_shim_error_clear(&error);

    const double boundary_numbers[] = {
        DBL_MAX,
        -DBL_MAX,
        DBL_MIN,
        -DBL_MIN,
        DBL_MIN * DBL_EPSILON,
        -0.0
    };
    for (size_t index = 0;
        index < sizeof(boundary_numbers) / sizeof(boundary_numbers[0]);
        index++) {
        if (!invoke_number_round_trip(shim, boundary_numbers[index], &error)) {
            goto cleanup;
        }
        aither_shim_error_clear(&error);
    }
    if (!invoke_expect_invalid_number(shim, NAN, &error)
        || !invoke_expect_invalid_number(shim, INFINITY, &error)
        || !invoke_expect_invalid_number(shim, -INFINITY, &error)) {
        goto cleanup;
    }

    if (aither_shim_invoke(shim, "deep_result", NULL, NULL, &error) != AITHER_SHIM_OK) {
        fprintf(
            stderr,
            "Could not prime deep result method: %s\n",
            error.message == NULL ? "no error message" : error.message
        );
        goto cleanup;
    }

    allocator_state.fail_allocations = 1;
    if (!invoke_expect_oom(shim, "deep_result", NULL, &result, &error)) {
        fprintf(stderr, "Lua result conversion did not report stack allocation failure\n");
        goto cleanup;
    }
    allocator_state.fail_allocations = 0;
    aither_shim_value_clear(&result);
    aither_shim_error_clear(&error);

    aither_shim_value warmup_argument = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = 1 }
    };
    aither_shim_value warmup_arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &warmup_argument, 1 } }
    };
    if (aither_shim_invoke(
            shim,
            "echo",
            &warmup_arguments,
            NULL,
            &error
        ) != AITHER_SHIM_OK) {
        fprintf(stderr, "Could not prime host value conversion\n");
        goto cleanup;
    }

    aither_shim_value table_element = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = 2 }
    };
    aither_shim_value table_argument = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &table_element, 1 } }
    };
    aither_shim_value table_arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &table_argument, 1 } }
    };
    allocator_state.fail_allocations = 1;
    if (!invoke_expect_oom(
            shim,
            "echo",
            &table_arguments,
            NULL,
            &error
        )) {
        fprintf(stderr, "Host value conversion did not protect Lua allocation failure\n");
        goto cleanup;
    }
    allocator_state.fail_allocations = 0;
    aither_shim_error_clear(&error);

    aither_shim_value nested_values[TEST_NESTING_DEPTH + 1] = { 0 };
    for (size_t depth = 0; depth < TEST_NESTING_DEPTH; depth++) {
        nested_values[depth].type = AITHER_SHIM_VALUE_ARRAY;
        nested_values[depth].as.array.values = &nested_values[depth + 1];
        nested_values[depth].as.array.count = 1;
    }
    nested_values[TEST_NESTING_DEPTH].type = AITHER_SHIM_VALUE_NUMBER;
    nested_values[TEST_NESTING_DEPTH].as.number = 42;
    aither_shim_value nested_arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &nested_values[0], 1 } }
    };
    if (aither_shim_invoke(
            shim,
            "echo",
            &nested_arguments,
            &result,
            &error
        ) != AITHER_SHIM_OK
        || !check_nested_number(&result, 42)) {
        fprintf(stderr, "64-level host and Lua value conversion failed\n");
        goto cleanup;
    }
    aither_shim_value_clear(&result);

    aither_shim_value many_arguments[TEST_ARGUMENT_COUNT] = { 0 };
    for (size_t index = 0; index < TEST_ARGUMENT_COUNT; index++) {
        many_arguments[index].type = AITHER_SHIM_VALUE_NUMBER;
        many_arguments[index].as.number = (double)index;
    }
    aither_shim_value argument_array = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { many_arguments, TEST_ARGUMENT_COUNT } }
    };
    if (aither_shim_invoke(
            shim,
            "count",
            &argument_array,
            &result,
            &error
        ) != AITHER_SHIM_OK
        || result.type != AITHER_SHIM_VALUE_NUMBER
        || result.as.number != TEST_ARGUMENT_COUNT) {
        fprintf(stderr, "Shim did not handle hundreds of method arguments\n");
        goto cleanup;
    }
    aither_shim_value_clear(&result);

    if (aither_shim_invoke(
            shim,
            "error_object",
            NULL,
            NULL,
            &error
        ) != AITHER_SHIM_LUA_ERROR
        || error.message == NULL
        || strcmp(error.message, "error_object: structured Lua error") != 0) {
        fprintf(stderr, "Shim did not stringify a structured Lua error\n");
        goto cleanup;
    }
    aither_shim_error_clear(&error);

    if (aither_shim_invoke(
            shim,
            "deep_result",
            NULL,
            &result,
            &error
        ) != AITHER_SHIM_OK
        || !check_nested_number(&result, 42)) {
        fprintf(stderr, "64-level Lua result conversion failed\n");
        goto cleanup;
    }

    aither_shim_value_clear(&result);

    /* A table referenced twice converts both times with equal content
       and single ownership per copy; clearing must not double-free. */
    if (aither_shim_invoke(
            shim, "shared_result", NULL, &result, &error) != AITHER_SHIM_OK
        || result.type != AITHER_SHIM_VALUE_OBJECT
        || result.as.object.count != 2) {
        fprintf(stderr, "Shared table result conversion failed\n");
        goto cleanup;
    }
    for (size_t index = 0; index < result.as.object.count; index++) {
        const aither_shim_value *shared = result.as.object.entries[index].value;
        if (shared->type != AITHER_SHIM_VALUE_OBJECT
            || shared->as.object.count != 2) {
            fprintf(stderr, "Shared table copy has wrong shape\n");
            goto cleanup;
        }
    }
    aither_shim_value_clear(&result);

    /* A cyclic table is rejected explicitly, not by depth exhaustion. */
    if (aither_shim_invoke(
            shim, "cyclic_result", NULL, &result, &error)
            != AITHER_SHIM_INVALID_RESPONSE
        || error.message == NULL
        || strstr(error.message, "cyclic") == NULL) {
        fprintf(stderr, "Cyclic table was not rejected as cyclic\n");
        goto cleanup;
    }
    aither_shim_error_clear(&error);
    aither_shim_value_clear(&result);

    passed = 1;

cleanup:
    allocator_state.fail_allocations = 0;
    aither_shim_value_clear(&result);
    if (shim != NULL) {
        aither_shim_destroy(shim);
    }
    aither_shim_error_clear(&error);
    if (passed) {
        puts("Shim stack safety tests passed");
    }
    return passed ? 0 : 1;
}
