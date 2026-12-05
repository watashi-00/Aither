#include "aither/shim.h"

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
    aither_shim_value embedding_entries_values[4] = {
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
    aither_shim_entry embedding_entries[4] = {
        { "provider", &embedding_entries_values[0] },
        { "mode", &embedding_entries_values[1] },
        { "model", &embedding_entries_values[2] },
        { "base_url", &embedding_entries_values[3] }
    };
    aither_shim_value embedding = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { embedding_entries, 4 } }
    };
    aither_shim_value debug_mode = {
        AITHER_SHIM_VALUE_BOOLEAN,
        { .boolean = 0 }
    };
    aither_shim_entry config_entries[4] = {
        { "embedding", &embedding },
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
    aither_shim_status status = aither_shim_create(&options, out_shim, &error);
    if (status != AITHER_SHIM_OK) {
        fprintf(stderr, "Runtime creation failed (%s)", aither_shim_status_name(status));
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

static int run_sample(aither_shim *shim, char *line)
{
    char *separator = strchr(line, '\t');
    if (separator == NULL) {
        fprintf(stderr, "Input line must contain sample_id<TAB>text\n");
        return 0;
    }
    *separator = '\0';
    char *sample_id = line;
    char *text = separator + 1;
    size_t text_length = strlen(text);
    while (text_length > 0
        && (text[text_length - 1] == '\r' || text[text_length - 1] == '\n')) {
        text[--text_length] = '\0';
    }

    aither_shim_value argument = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { text, text_length } }
    };
    aither_shim_value arguments = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { &argument, 1 } }
    };
    aither_shim_value response = { 0 };
    aither_shim_error error = { 0 };

    double started_at = timer_microseconds();
    int success = invoke(shim, "embed", &arguments, &response, &error);
    double elapsed_us = timer_microseconds() - started_at;
    if (!success) {
        aither_shim_error_clear(&error);
        aither_shim_value_clear(&response);
        return 0;
    }

    const aither_shim_value *model = object_get(&response, "model");
    const aither_shim_value *vector = object_get(&response, "vector");
    if (model == NULL
        || model->type != AITHER_SHIM_VALUE_STRING
        || vector == NULL
        || vector->type != AITHER_SHIM_VALUE_ARRAY
        || vector->as.array.count == 0) {
        fprintf(stderr, "Embedding returned an invalid response shape\n");
        aither_shim_error_clear(&error);
        aither_shim_value_clear(&response);
        return 0;
    }

    double sum = 0.0;
    double squared_norm = 0.0;
    double weighted_sum = 0.0;
    uint64_t vector_hash = UINT64_C(14695981039346656037);
    for (size_t index = 0; index < vector->as.array.count; index++) {
        const aither_shim_value *value = &vector->as.array.values[index];
        if (value->type != AITHER_SHIM_VALUE_NUMBER
            || !isfinite(value->as.number)) {
            fprintf(stderr, "Embedding returned a non-finite vector value\n");
            aither_shim_error_clear(&error);
            aither_shim_value_clear(&response);
            return 0;
        }
        sum += value->as.number;
        squared_norm += value->as.number * value->as.number;
        weighted_sum += (double)(index + 1) * value->as.number;

        uint64_t bits = 0;
        memcpy(&bits, &value->as.number, sizeof(bits));
        for (unsigned int shift = 0; shift < 64; shift += 8) {
            vector_hash ^= (uint8_t)(bits >> shift);
            vector_hash *= UINT64_C(1099511628211);
        }
    }

    printf(
        "%s\t%.3f\t%zu\t%s\t%.17g\t%.17g\t%.17g\t%016llx\n",
        sample_id,
        elapsed_us,
        vector->as.array.count,
        model->as.string.data,
        sum,
        sqrt(squared_norm),
        weighted_sum,
        (unsigned long long)vector_hash
    );
    fflush(stdout);

    aither_shim_error_clear(&error);
    aither_shim_value_clear(&response);
    return 1;
}

int main(int argc, char **argv)
{
    if (argc != 3 || argv[1][0] == '\0' || argv[2][0] == '\0') {
        fprintf(
            stderr,
            "Usage: aither_embedding_host <ollama-model> <base-url>\n"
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
        if (!run_sample(shim, line)) {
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
