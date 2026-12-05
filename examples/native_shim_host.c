#include "aither/shim.h"

#include <stdio.h>
#include <string.h>

static const aither_shim_value chat_provider = {
    AITHER_SHIM_VALUE_STRING,
    { .string = { "ollama", sizeof("ollama") - 1 } }
};
static const aither_shim_value local_mode = {
    AITHER_SHIM_VALUE_STRING,
    { .string = { "local", sizeof("local") - 1 } }
};
static const aither_shim_value chat_model = {
    AITHER_SHIM_VALUE_STRING,
    { .string = { "llama3.2:latest", sizeof("llama3.2:latest") - 1 } }
};
static const aither_shim_value embedding_model = {
    AITHER_SHIM_VALUE_STRING,
    { .string = { "nomic-embed-text:latest", sizeof("nomic-embed-text:latest") - 1 } }
};
static const aither_shim_value chat_config = {
    AITHER_SHIM_VALUE_OBJECT,
    { .object = {
        (const aither_shim_entry[]) {
            { "provider", &chat_provider },
            { "mode", &local_mode },
            { "model", &chat_model }
        },
        3
    } }
};
static const aither_shim_value embedding_config = {
    AITHER_SHIM_VALUE_OBJECT,
    { .object = {
        (const aither_shim_entry[]) {
            { "provider", &chat_provider },
            { "mode", &local_mode },
            { "model", &embedding_model }
        },
        3
    } }
};
static const aither_shim_value max_agents = {
    AITHER_SHIM_VALUE_NUMBER,
    { .number = 1 }
};
static const aither_shim_value debug_mode = {
    AITHER_SHIM_VALUE_BOOLEAN,
    { .boolean = 0 }
};
static const aither_shim_value timeout = {
    AITHER_SHIM_VALUE_NUMBER,
    { .number = 90 }
};
static const aither_shim_value host_config = {
    AITHER_SHIM_VALUE_OBJECT,
    { .object = {
        (const aither_shim_entry[]) {
            { "chat", &chat_config },
            { "embedding", &embedding_config },
            { "max_agents", &max_agents },
            { "debug", &debug_mode },
            { "timeout", &timeout }
        },
        5
    } }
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

static int report_error(const char *operation, const aither_shim_error *error)
{
    fprintf(stderr, "%s failed (%s)", operation, aither_shim_status_name(error->code));
    if (error->message != NULL) {
        fprintf(stderr, ": %s", error->message);
    }
    fputc('\n', stderr);
    return 1;
}

static int invoke(
    aither_shim *shim,
    const char *method,
    const aither_shim_value *arguments,
    aither_shim_value *result,
    aither_shim_error *error
)
{
    aither_shim_status status = aither_shim_invoke(
        shim,
        method,
        arguments,
        result,
        error
    );
    if (status != AITHER_SHIM_OK) {
        report_error(method, error);
        return 0;
    }
    return 1;
}

int main(int argc, char **argv)
{
    int embedding_mode = argc > 1 && strcmp(argv[1], "embed") == 0;
    int extension_mode = argc > 1 && strcmp(argv[1], "extension") == 0;
    int input_index = embedding_mode || extension_mode ? 2 : 1;
    const char *input = argc > input_index
        ? argv[input_index]
        : "Reply with a short greeting.";
    aither_shim_options options = {
        sizeof(aither_shim_options),
        "src\\aither\\host\\bootstrap.lua",
        "src\\?.lua;src\\?\\init.lua",
        "build\\native\\lua\\?.dll",
        &host_config
    };
    aither_shim_error error = { 0 };
    aither_shim *shim = NULL;

    if (aither_shim_create(&options, &shim, &error) != AITHER_SHIM_OK) {
        int result = report_error("create", &error);
        aither_shim_error_clear(&error);
        return result;
    }

    aither_shim_value state = { 0 };
    if (!invoke(shim, "status", NULL, &state, &error)) {
        aither_shim_destroy(shim);
        aither_shim_error_clear(&error);
        return 1;
    }
    printf("Initial Runtime state: %s\n", state.as.string.data);
    aither_shim_value_clear(&state);

    if (!invoke(shim, "start", NULL, NULL, &error)) {
        aither_shim_destroy(shim);
        aither_shim_error_clear(&error);
        return 1;
    }

    aither_shim_value response = { 0 };
    if (extension_mode) {
        static const char extension_manifest_path[] =
            "examples\\extensions\\echo\\manifest.lua";
        aither_shim_value path_value = {
            AITHER_SHIM_VALUE_STRING,
            { .string = {
                extension_manifest_path,
                sizeof(extension_manifest_path) - 1
            } }
        };
        aither_shim_value load_arguments = {
            AITHER_SHIM_VALUE_ARRAY,
            { .array = { &path_value, 1 } }
        };
        aither_shim_value extension_info = { 0 };
        if (!invoke(shim, "load_extension", &load_arguments, &extension_info, &error)) {
            aither_shim_invoke(shim, "stop", NULL, NULL, NULL);
            aither_shim_destroy(shim);
            aither_shim_error_clear(&error);
            return 1;
        }
        aither_shim_value_clear(&extension_info);

        aither_shim_value extension_name = {
            AITHER_SHIM_VALUE_STRING,
            { .string = { "example.echo", sizeof("example.echo") - 1 } }
        };
        aither_shim_value method_name = {
            AITHER_SHIM_VALUE_STRING,
            { .string = { "echo", sizeof("echo") - 1 } }
        };
        aither_shim_value message_value = {
            AITHER_SHIM_VALUE_STRING,
            { .string = { input, strlen(input) } }
        };
        aither_shim_entry request_entries[] = {
            { "message", &message_value }
        };
        aither_shim_value request = {
            AITHER_SHIM_VALUE_OBJECT,
            { .object = { request_entries, 1 } }
        };
        aither_shim_value call_values[] = {
            extension_name,
            method_name,
            request
        };
        aither_shim_value call_arguments = {
            AITHER_SHIM_VALUE_ARRAY,
            { .array = { call_values, 3 } }
        };
        if (!invoke(shim, "invoke_extension", &call_arguments, &response, &error)) {
            aither_shim_invoke(shim, "stop", NULL, NULL, NULL);
            aither_shim_destroy(shim);
            aither_shim_error_clear(&error);
            return 1;
        }

        const aither_shim_value *message = object_get(&response, "message");
        if (message == NULL || message->type != AITHER_SHIM_VALUE_STRING) {
            fprintf(stderr, "extension returned an unexpected result shape\n");
            aither_shim_value_clear(&response);
            aither_shim_invoke(shim, "stop", NULL, NULL, NULL);
            aither_shim_destroy(shim);
            aither_shim_error_clear(&error);
            return 1;
        }
        printf("Extension result: %s\n", message->as.string.data);
    } else if (embedding_mode) {
        aither_shim_value argument = {
            AITHER_SHIM_VALUE_STRING,
            { .string = { input, strlen(input) } }
        };
        aither_shim_value args = {
            AITHER_SHIM_VALUE_ARRAY,
            { .array = { &argument, 1 } }
        };
        if (!invoke(shim, "embed", &args, &response, &error)) {
            aither_shim_invoke(shim, "stop", NULL, NULL, NULL);
            aither_shim_destroy(shim);
            aither_shim_error_clear(&error);
            return 1;
        }

        const aither_shim_value *model = object_get(&response, "model");
        const aither_shim_value *vector = object_get(&response, "vector");
        if (model == NULL || vector == NULL
            || model->type != AITHER_SHIM_VALUE_STRING
            || vector->type != AITHER_SHIM_VALUE_ARRAY) {
            fprintf(stderr, "embed returned an unexpected result shape\n");
            aither_shim_value_clear(&response);
            aither_shim_invoke(shim, "stop", NULL, NULL, NULL);
            aither_shim_destroy(shim);
            aither_shim_error_clear(&error);
            return 1;
        }
        printf("Model: %s\nDimensions: %zu\n", model->as.string.data, vector->as.array.count);
    } else {
        aither_shim_value role = {
            AITHER_SHIM_VALUE_STRING,
            { .string = { "user", sizeof("user") - 1 } }
        };
        aither_shim_value content = {
            AITHER_SHIM_VALUE_STRING,
            { .string = { input, strlen(input) } }
        };
        aither_shim_entry message_entries[] = {
            { "role", &role },
            { "content", &content }
        };
        aither_shim_value message = {
            AITHER_SHIM_VALUE_OBJECT,
            { .object = { message_entries, 2 } }
        };
        aither_shim_value messages = {
            AITHER_SHIM_VALUE_ARRAY,
            { .array = { &message, 1 } }
        };
        aither_shim_value args = {
            AITHER_SHIM_VALUE_ARRAY,
            { .array = { &messages, 1 } }
        };
        if (!invoke(shim, "chat", &args, &response, &error)) {
            aither_shim_invoke(shim, "stop", NULL, NULL, NULL);
            aither_shim_destroy(shim);
            aither_shim_error_clear(&error);
            return 1;
        }

        const aither_shim_value *message_result = object_get(&response, "message");
        const aither_shim_value *model = object_get(&response, "model");
        const aither_shim_value *reply = object_get(message_result, "content");
        if (reply == NULL || model == NULL
            || reply->type != AITHER_SHIM_VALUE_STRING
            || model->type != AITHER_SHIM_VALUE_STRING) {
            fprintf(stderr, "chat returned an unexpected result shape\n");
            aither_shim_value_clear(&response);
            aither_shim_invoke(shim, "stop", NULL, NULL, NULL);
            aither_shim_destroy(shim);
            aither_shim_error_clear(&error);
            return 1;
        }
        printf("%s\nModel: %s\n", reply->as.string.data, model->as.string.data);
    }

    aither_shim_value_clear(&response);
    if (!invoke(shim, "stop", NULL, NULL, &error)) {
        aither_shim_destroy(shim);
        aither_shim_error_clear(&error);
        return 1;
    }
    aither_shim_destroy(shim);
    aither_shim_error_clear(&error);
    return 0;
}
