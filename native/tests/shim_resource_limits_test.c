#include "aither/shim.h"

#include <stdio.h>
#include <string.h>
#include <time.h>

#define TEST_MEMORY_LIMIT_BYTES (8u * 1024u * 1024u)
#define TEST_INSTRUCTION_LIMIT 100000u

static const aither_shim_value debug_mode = {
    AITHER_SHIM_VALUE_BOOLEAN,
    { .boolean = 0 }
};
static const aither_shim_value timeout = {
    AITHER_SHIM_VALUE_NUMBER,
    { .number = 1 }
};
static const aither_shim_value provider_name = {
    AITHER_SHIM_VALUE_STRING,
    { .string = { "resource-limit-test", sizeof("resource-limit-test") - 1 } }
};

static const aither_shim_value *object_get(
    const aither_shim_value *object,
    const char *key
)
{
    if (object == NULL || object->type != AITHER_SHIM_VALUE_OBJECT) {
        return NULL;
    }
    for (size_t index = 0; index < object->as.object.count; index++) {
        const aither_shim_entry *entry = &object->as.object.entries[index];
        if (strcmp(entry->key, key) == 0) {
            return entry->value;
        }
    }
    return NULL;
}

static int create_test_shim(
    const char *bootstrap_path,
    const char *provider_path,
    const char *native_cpath,
    size_t max_memory_bytes,
    double max_instructions,
    aither_shim **out_shim,
    aither_shim_error *error
)
{
    aither_shim_value provider_module_path = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { provider_path, strlen(provider_path) } }
    };
    const aither_shim_entry chat_entries[] = {
        { "provider", &provider_name },
        { "module_path", &provider_module_path }
    };
    const aither_shim_value chat = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { chat_entries, 2 } }
    };
    const aither_shim_value memory_limit = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = (double)max_memory_bytes }
    };
    const aither_shim_value instruction_limit = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = max_instructions }
    };
    const aither_shim_entry limits_entries[] = {
        { "max_memory_bytes", &memory_limit },
        { "max_instructions_per_call", &instruction_limit }
    };
    const aither_shim_value limits = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { limits_entries, 2 } }
    };
    const aither_shim_entry host_entries[] = {
        { "debug", &debug_mode },
        { "timeout", &timeout },
        { "chat", &chat },
        { "limits", &limits }
    };
    const aither_shim_value host_config = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { host_entries, 4 } }
    };
    const aither_shim_options options = {
        sizeof(aither_shim_options),
        bootstrap_path,
        "src/?.lua;src/?/init.lua",
        native_cpath,
        &host_config
    };
    return aither_shim_create(&options, out_shim, error) == AITHER_SHIM_OK;
}

static int invoke_chat(
    aither_shim *shim,
    const char *content,
    aither_shim_value *result,
    aither_shim_error *error
)
{
    const aither_shim_value role = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { "user", sizeof("user") - 1 } }
    };
    const aither_shim_value message_content = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { content, strlen(content) } }
    };
    const aither_shim_entry message_entries[] = {
        { "role", &role },
        { "content", &message_content }
    };
    const aither_shim_value message = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { message_entries, 2 } }
    };
    const aither_shim_value messages = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &message, 1 } }
    };
    const aither_shim_value arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &messages, 1 } }
    };
    return aither_shim_invoke(shim, "chat", &arguments, result, error);
}

static int response_is_healthy(const aither_shim_value *response)
{
    const aither_shim_value *message = object_get(response, "message");
    const aither_shim_value *content = object_get(message, "content");
    return content != NULL
        && content->type == AITHER_SHIM_VALUE_STRING
        && content->as.string.length == sizeof("healthy") - 1
        && memcmp(content->as.string.data, "healthy", sizeof("healthy") - 1) == 0;
}

static int verify_recovery(aither_shim *shim, aither_shim_error *error)
{
    aither_shim_value result = { 0 };
    aither_shim_status status = invoke_chat(shim, "healthy", &result, error);
    int recovered = status == AITHER_SHIM_OK && response_is_healthy(&result);
    if (!recovered) {
        fprintf(
            stderr,
            "Shim did not recover after a limit error: %s\n",
            error->message == NULL ? "unexpected response" : error->message
        );
    }
    aither_shim_value_clear(&result);
    return recovered;
}

static int verify_limit_error(
    aither_shim *shim,
    const char *prompt,
    aither_shim_status expected_status,
    const char *expected_message,
    int check_deadline,
    aither_shim_error *error
)
{
    aither_shim_value result = { 0 };
    clock_t started = clock();
    aither_shim_status status = invoke_chat(shim, prompt, &result, error);
    clock_t elapsed = clock() - started;
    aither_shim_value_clear(&result);

    int passed = status == expected_status
        && error->message != NULL
        && strstr(error->message, expected_message) != NULL
        && (!check_deadline
            || (double)elapsed / CLOCKS_PER_SEC < 1.0);
    if (!passed) {
        fprintf(
            stderr,
            "Expected %s limit error, got status %s after %.3f seconds: %s\n",
            expected_message,
            aither_shim_status_name(status),
            (double)elapsed / CLOCKS_PER_SEC,
            error->message == NULL ? "no error message" : error->message
        );
    }
    aither_shim_error_clear(error);
    return passed;
}

static int verify_limits(
    const char *bootstrap_path,
    const char *provider_path,
    const char *native_cpath,
    size_t max_memory_bytes,
    double max_instructions,
    const char *const *prompts,
    const char *const *expected_messages,
    size_t prompt_count,
    aither_shim_status expected_status,
    int check_deadline
)
{
    aither_shim *shim = NULL;
    aither_shim_error error = { 0 };
    int passed = create_test_shim(
        bootstrap_path,
        provider_path,
        native_cpath,
        max_memory_bytes,
        max_instructions,
        &shim,
        &error
    );
    if (!passed) {
        fprintf(
            stderr,
            "Could not create resource-limit test Shim: %s\n",
            error.message == NULL ? "no error message" : error.message
        );
        goto cleanup;
    }

    if (aither_shim_invoke(shim, "start", NULL, NULL, &error) != AITHER_SHIM_OK) {
        fprintf(
            stderr,
            "Could not start resource-limit test Runtime: %s\n",
            error.message == NULL ? "no error message" : error.message
        );
        passed = 0;
        goto cleanup;
    }
    aither_shim_error_clear(&error);

    for (size_t index = 0; index < prompt_count; index++) {
        if (!verify_limit_error(
                shim,
                prompts[index],
                expected_status,
                expected_messages[index],
                check_deadline,
                &error
            )
            || !verify_recovery(shim, &error)) {
            passed = 0;
            goto cleanup;
        }
    }

cleanup:
    if (shim != NULL) {
        aither_shim_destroy(shim);
    }
    aither_shim_error_clear(&error);
    return passed;
}

int main(int argc, char **argv)
{
    if (argc != 4) {
        fprintf(stderr, "Expected bootstrap, custom provider, and native module paths\n");
        return 2;
    }

    const char *memory_prompts[] = { "memory" };
    const char *memory_errors[] = { "limit_exceeded: memory" };
    const char *instruction_prompts[] = {
        "instructions",
        "coroutine",
        "coroutine_wrap",
        "debug_hook"
    };
    const char *instruction_errors[] = {
        "limit_exceeded: instructions",
        "limit_exceeded: instructions",
        "limit_exceeded: instructions",
        "limit_exceeded: instructions"
    };

    int passed = verify_limits(
        argv[1],
        argv[2],
        argv[3],
        TEST_MEMORY_LIMIT_BYTES,
        10000000,
        memory_prompts,
        memory_errors,
        1,
        AITHER_SHIM_OUT_OF_MEMORY,
        0
    ) && verify_limits(
        argv[1],
        argv[2],
        argv[3],
        64u * 1024u * 1024u,
        TEST_INSTRUCTION_LIMIT,
        instruction_prompts,
        instruction_errors,
        4,
        AITHER_SHIM_LUA_ERROR,
        1
    );

    if (passed) {
        puts("Shim resource limit tests passed");
    }
    return passed ? 0 : 1;
}
