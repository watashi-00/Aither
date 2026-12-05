#include "aither/shim.h"

#include <errno.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
static LARGE_INTEGER timer_frequency;

static void timer_initialize(void)
{
    QueryPerformanceFrequency(&timer_frequency);
}

static double timer_microseconds(void)
{
    LARGE_INTEGER timestamp;
    QueryPerformanceCounter(&timestamp);
    return (double)timestamp.QuadPart * 1000000.0
        / (double)timer_frequency.QuadPart;
}
#else
#include <time.h>

static void timer_initialize(void)
{
}

static double timer_microseconds(void)
{
    struct timespec timestamp;
    if (clock_gettime(CLOCK_MONOTONIC, &timestamp) != 0) {
        return -1.0;
    }
    return (double)timestamp.tv_sec * 1000000.0
        + (double)timestamp.tv_nsec / 1000.0;
}
#endif

#define MAX_INPUT_LINE 65536

static const aither_shim_value provider_name = {
    AITHER_SHIM_VALUE_STRING,
    { .string = { "ollama", sizeof("ollama") - 1 } }
};
static const aither_shim_value local_mode = {
    AITHER_SHIM_VALUE_STRING,
    { .string = { "local", sizeof("local") - 1 } }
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
    if (status == AITHER_SHIM_OK) {
        return 1;
    }

    fprintf(stderr, "%s failed (%s)", method, aither_shim_status_name(status));
    if (error->message != NULL) {
        fprintf(stderr, ": %s", error->message);
    }
    fputc('\n', stderr);
    return 0;
}

static int create_shim(
    const char *model,
    const char *base_url,
    aither_shim **out_shim
)
{
    aither_shim_value chat_entries_values[4] = {
        provider_name,
        local_mode,
        {
            AITHER_SHIM_VALUE_STRING,
            { .string = { model, strlen(model) } }
        },
        {
            AITHER_SHIM_VALUE_STRING,
            { .string = { base_url, strlen(base_url) } }
        }
    };
    aither_shim_entry chat_entries[4] = {
        { "provider", &chat_entries_values[0] },
        { "mode", &chat_entries_values[1] },
        { "model", &chat_entries_values[2] },
        { "base_url", &chat_entries_values[3] }
    };
    aither_shim_value chat = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { chat_entries, 4 } }
    };
    aither_shim_entry config_entries[4] = {
        { "chat", &chat },
        { "max_agents", &max_agents },
        { "debug", &debug_mode },
        { "timeout", &timeout }
    };
    aither_shim_value host_config = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { config_entries, 4 } }
    };

#ifdef _WIN32
    aither_shim_options options = {
        sizeof(aither_shim_options),
        "src\\aither\\host\\bootstrap.lua",
        "src\\?.lua;src\\?\\init.lua",
        "build\\native\\lua\\?.dll",
        &host_config
    };
#else
    aither_shim_options options = {
        sizeof(aither_shim_options),
        "src/aither/host/bootstrap.lua",
        "src/?.lua;src/?/init.lua",
        "build/native/lua/?.so",
        &host_config
    };
#endif

    aither_shim_error error = { 0 };
    aither_shim_status status = aither_shim_create(
        &options,
        out_shim,
        &error
    );
    if (status != AITHER_SHIM_OK) {
        fprintf(
            stderr,
            "Runtime creation failed (%s)",
            aither_shim_status_name(status)
        );
        if (error.message != NULL) {
            fprintf(stderr, ": %s", error.message);
        }
        fputc('\n', stderr);
        aither_shim_error_clear(&error);
        return 0;
    }

    if (!invoke(*out_shim, "start", NULL, NULL, &error)) {
        aither_shim_destroy(*out_shim);
        *out_shim = NULL;
        aither_shim_error_clear(&error);
        return 0;
    }
    aither_shim_error_clear(&error);
    return 1;
}

static int parse_integer(const char *value, long minimum, long maximum, long *out)
{
    char *end = NULL;
    errno = 0;
    long parsed = strtol(value, &end, 10);
    if (errno != 0 || end == value || *end != '\0'
        || parsed < minimum || parsed > maximum) {
        return 0;
    }
    *out = parsed;
    return 1;
}

static int close_stream(aither_shim *shim, double stream_id)
{
    aither_shim_value id = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = stream_id }
    };
    aither_shim_value arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &id, 1 } }
    };
    aither_shim_error error = { 0 };
    int success = invoke(
        shim,
        "close_chat_stream",
        &arguments,
        NULL,
        &error
    );
    aither_shim_error_clear(&error);
    return success;
}

static int run_chat_sample(aither_shim *shim, char *line)
{
    char *sample_id = line;
    char *seed_text = strchr(sample_id, '\t');
    if (seed_text == NULL) {
        fprintf(stderr, "Input line must contain id<TAB>seed<TAB>max_tokens<TAB>prompt\n");
        return 0;
    }
    *seed_text++ = '\0';
    char *max_tokens_text = strchr(seed_text, '\t');
    if (max_tokens_text == NULL) {
        fprintf(stderr, "Input line must contain id<TAB>seed<TAB>max_tokens<TAB>prompt\n");
        return 0;
    }
    *max_tokens_text++ = '\0';
    char *prompt = strchr(max_tokens_text, '\t');
    if (prompt == NULL) {
        fprintf(stderr, "Input line must contain id<TAB>seed<TAB>max_tokens<TAB>prompt\n");
        return 0;
    }
    *prompt++ = '\0';
    size_t prompt_length = strlen(prompt);
    while (prompt_length > 0
        && (prompt[prompt_length - 1] == '\r'
            || prompt[prompt_length - 1] == '\n')) {
        prompt[--prompt_length] = '\0';
    }

    long seed = 0;
    long max_tokens = 0;
    if (sample_id[0] == '\0'
        || !parse_integer(seed_text, 0, 2147483647, &seed)
        || !parse_integer(max_tokens_text, 1, 4096, &max_tokens)
        || prompt_length == 0) {
        fprintf(stderr, "Invalid chat sample input\n");
        return 0;
    }

    aither_shim_value role = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { "user", sizeof("user") - 1 } }
    };
    aither_shim_value content = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { prompt, prompt_length } }
    };
    aither_shim_entry message_entries[2] = {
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
    aither_shim_value temperature = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = 0.0 }
    };
    aither_shim_value seed_value = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = (double)seed }
    };
    aither_shim_value max_tokens_value = {
        AITHER_SHIM_VALUE_NUMBER,
        { .number = (double)max_tokens }
    };
    aither_shim_entry generation_entries[3] = {
        { "temperature", &temperature },
        { "seed", &seed_value },
        { "num_predict", &max_tokens_value }
    };
    aither_shim_value generation_options = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { generation_entries, 3 } }
    };
    aither_shim_entry provider_options_entries[1] = {
        { "options", &generation_options }
    };
    aither_shim_value provider_options = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { provider_options_entries, 1 } }
    };
    aither_shim_value open_arguments_values[2] = {
        messages,
        provider_options
    };
    aither_shim_value open_arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { open_arguments_values, 2 } }
    };

    aither_shim_error error = { 0 };
    aither_shim_value stream_result = { 0 };
    double started_at = timer_microseconds();
    int success = invoke(
        shim,
        "open_chat_stream",
        &open_arguments,
        &stream_result,
        &error
    );
    double opened_at = timer_microseconds();
    if (!success || stream_result.type != AITHER_SHIM_VALUE_NUMBER
        || stream_result.as.number < 1
        || floor(stream_result.as.number) != stream_result.as.number) {
        if (success) {
            fprintf(stderr, "Runtime returned an invalid chat stream identifier\n");
        }
        aither_shim_error_clear(&error);
        aither_shim_value_clear(&stream_result);
        return 0;
    }
    double stream_id = stream_result.as.number;
    aither_shim_value_clear(&stream_result);
    aither_shim_error_clear(&error);

    double first_delta_us = -1.0;
    double previous_delta_at = -1.0;
    double inter_delta_total_us = 0.0;
    double completed_at = -1.0;
    size_t delta_count = 0;
    char response_model[512] = { 0 };

    for (;;) {
        aither_shim_value id = {
            AITHER_SHIM_VALUE_NUMBER,
            { .number = stream_id }
        };
        aither_shim_value next_arguments = {
            AITHER_SHIM_VALUE_ARRAY,
            { .array = { &id, 1 } }
        };
        aither_shim_value event = { 0 };
        success = invoke(
            shim,
            "next_chat_stream",
            &next_arguments,
            &event,
            &error
        );
        double event_at = timer_microseconds();
        if (!success) {
            aither_shim_error_clear(&error);
            aither_shim_value_clear(&event);
            return 0;
        }

        const aither_shim_value *type = object_get(&event, "type");
        if (type == NULL || type->type != AITHER_SHIM_VALUE_STRING) {
            fprintf(stderr, "Runtime returned a chat event without a type\n");
            aither_shim_value_clear(&event);
            close_stream(shim, stream_id);
            return 0;
        }
        if (strcmp(type->as.string.data, "delta") == 0) {
            const aither_shim_value *delta = object_get(&event, "content");
            if (delta == NULL
                || delta->type != AITHER_SHIM_VALUE_STRING
                || delta->as.string.length == 0) {
                fprintf(stderr, "Runtime returned an invalid chat delta\n");
                aither_shim_value_clear(&event);
                close_stream(shim, stream_id);
                return 0;
            }
            if (delta_count == 0) {
                first_delta_us = event_at - started_at;
            } else {
                inter_delta_total_us += event_at - previous_delta_at;
            }
            previous_delta_at = event_at;
            delta_count++;
        } else if (strcmp(type->as.string.data, "completed") == 0) {
            const aither_shim_value *response = object_get(&event, "response");
            const aither_shim_value *model = object_get(response, "model");
            if (model == NULL || model->type != AITHER_SHIM_VALUE_STRING) {
                fprintf(stderr, "Runtime returned an invalid completed chat response\n");
                aither_shim_value_clear(&event);
                return 0;
            }
            if (model->as.string.length >= sizeof(response_model)) {
                fprintf(stderr, "Runtime returned an oversized model name\n");
                aither_shim_value_clear(&event);
                return 0;
            }
            memcpy(
                response_model,
                model->as.string.data,
                model->as.string.length
            );
            completed_at = event_at;
            aither_shim_value_clear(&event);
            break;
        } else {
            fprintf(stderr, "Runtime returned an unsupported chat event\n");
            aither_shim_value_clear(&event);
            close_stream(shim, stream_id);
            return 0;
        }
        aither_shim_value_clear(&event);
    }

    if (delta_count == 0 || first_delta_us < 0 || completed_at < started_at) {
        fprintf(stderr, "Chat stream completed without measurable deltas\n");
        return 0;
    }
    double mean_inter_delta_us = delta_count > 1
        ? inter_delta_total_us / (double)(delta_count - 1)
        : 0.0;
    printf(
        "%s\t%.3f\t%.3f\t%.3f\t%.3f\t%zu\t%s\n",
        sample_id,
        opened_at - started_at,
        first_delta_us,
        mean_inter_delta_us,
        completed_at - started_at,
        delta_count,
        response_model
    );
    fflush(stdout);
    return 1;
}

int main(int argc, char **argv)
{
    if (argc != 3 || argv[1][0] == '\0' || argv[2][0] == '\0') {
        fprintf(
            stderr,
            "Usage: aither_chat_benchmark_host <ollama-model> <base-url>\n"
        );
        return 2;
    }

    timer_initialize();
    aither_shim *shim = NULL;
    if (!create_shim(argv[1], argv[2], &shim)) {
        return 1;
    }

    puts("READY");
    fflush(stdout);

    char line[MAX_INPUT_LINE];
    int exit_code = 0;
    while (fgets(line, sizeof(line), stdin) != NULL) {
        size_t length = strlen(line);
        if (length == sizeof(line) - 1 && line[length - 1] != '\n') {
            fprintf(stderr, "Input line exceeded the benchmark host limit\n");
            exit_code = 1;
            break;
        }
        if (strcmp(line, "STOP\n") == 0 || strcmp(line, "STOP\r\n") == 0) {
            break;
        }
        if (!run_chat_sample(shim, line)) {
            exit_code = 1;
            break;
        }
    }

    aither_shim_error error = { 0 };
    if (!invoke(shim, "stop", NULL, NULL, &error)) {
        exit_code = 1;
    } else {
        puts("BYE");
        fflush(stdout);
    }
    aither_shim_error_clear(&error);
    aither_shim_destroy(shim);
    return exit_code;
}
