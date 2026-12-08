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
static void timer_initialize(void) { QueryPerformanceFrequency(&timer_frequency); }
static double timer_seconds(void) {
    LARGE_INTEGER timestamp;
    QueryPerformanceCounter(&timestamp);
    return (double)timestamp.QuadPart / (double)timer_frequency.QuadPart;
}
#else
#include <time.h>
static void timer_initialize(void) {}
static double timer_seconds(void) {
    struct timespec timestamp;
    if (clock_gettime(CLOCK_MONOTONIC, &timestamp) != 0) return -1.0;
    return (double)timestamp.tv_sec + (double)timestamp.tv_nsec / 1e9;
}
#endif

#define MAX_INPUT_LINE 65536

static const char *g_profile = "empty";
static int g_scale = 0;
static int g_batch_size = 1000;
static int g_validate_sample = 300;

static const aither_shim_value *object_get(
    const aither_shim_value *object, const char *key) {
    if (object == NULL || object->type != AITHER_SHIM_VALUE_OBJECT) return NULL;
    for (size_t index = 0; index < object->as.object.count; index++) {
        if (strcmp(object->as.object.entries[index].key, key) == 0) {
            return object->as.object.entries[index].value;
        }
    }
    return NULL;
}

static int invoke(aither_shim *shim, const char *method,
                  const aither_shim_value *arguments, aither_shim_value *result,
                  aither_shim_error *error) {
    aither_shim_status status = aither_shim_invoke(shim, method, arguments,
                                                   result, error);
    if (status == AITHER_SHIM_OK) return 1;
    fprintf(stderr, "%s failed (%s)", method, aither_shim_status_name(status));
    if (error->message != NULL) fprintf(stderr, ": %s", error->message);
    fputc('\n', stderr);
    return 0;
}

static int parse_integer(const char *value, long minimum, long maximum,
                         long *out) {
    char *end = NULL;
    errno = 0;
    long parsed = strtol(value, &end, 10);
    if (errno != 0 || end == value || *end != '\0' || parsed < minimum ||
        parsed > maximum) {
        return 0;
    }
    *out = parsed;
    return 1;
}

/* Build a create_aitheron config object: {name=..., instructions=...?}. */
static int create_aitheron(aither_shim *shim, int index,
                           int with_instructions, int *out_id,
                           aither_shim_error *error) {
    char name[64];
    snprintf(name, sizeof(name), "resident-%d", index);
    char instructions[256] = { 0 };
    int have_instructions = 0;
    if (with_instructions) {
        have_instructions = 1;
        snprintf(instructions, sizeof(instructions),
                 "Benchmark instructions for resident %d. "
                 "Unique instruction payload. Unique instruction payload. "
                 "Unique instruction payload. Unique instruction payload. "
                 "Unique instruction payload. Unique instruction payload. "
                 "Unique instruction payload. Unique instruction payload.",
                 index);
    }

    /* Build the config object inline so all pointers remain valid during the
       invoke call. */
    static aither_shim_value name_value;
    static aither_shim_value instr_value;
    static aither_shim_entry entries[2];
    name_value = (aither_shim_value){
        AITHER_SHIM_VALUE_STRING, { .string = { name, strlen(name) } }
    };
    entries[0] = (aither_shim_entry){ "name", &name_value };
    size_t entry_count = 1;
    if (have_instructions) {
        instr_value = (aither_shim_value){
            AITHER_SHIM_VALUE_STRING,
            { .string = { instructions, strlen(instructions) } }
        };
        entries[1] = (aither_shim_entry){ "instructions", &instr_value };
        entry_count = 2;
    }
    aither_shim_value config = {
        AITHER_SHIM_VALUE_OBJECT,
        { .object = { entries, entry_count } }
    };
    aither_shim_value arguments = {
        AITHER_SHIM_VALUE_ARRAY, { .array = { &config, 1 } }
    };
    aither_shim_value result = { 0 };
    int ok = invoke(shim, "create_aitheron", &arguments, &result, error);
    if (!ok || result.type != AITHER_SHIM_VALUE_NUMBER) {
        aither_shim_value_clear(&result);
        return 0;
    }
    *out_id = (int)result.as.number;
    aither_shim_value_clear(&result);
    return 1;
}

/* Create multiple residents through a single ABI call. Each config entry gets
   its own result: {id=...} on success or {error=...} on failure. */
static int create_aitherons_batch(aither_shim *shim, int count,
                                  int with_instructions, int *out_ids,
                                  long *out_successes, long *out_failures,
                                  long *out_rejections,
                                  aither_shim_error *error) {
    /* Static storage so string pointers remain valid during the invoke call.
       Process in chunks of BATCH_CHUNK to avoid fixed-size limits. */
    #define BATCH_CHUNK 1024
    static aither_shim_value configs[BATCH_CHUNK];
    static aither_shim_value names[BATCH_CHUNK];
    static aither_shim_value instrs[BATCH_CHUNK];
    static aither_shim_entry entries[BATCH_CHUNK][2];
    static char name_bufs[BATCH_CHUNK][64];
    static char instr_bufs[BATCH_CHUNK][256];

    long successes = 0, failures = 0, rejections = 0;
    int total_created = 0;

    for (int chunk_start = 0; chunk_start < count; chunk_start += BATCH_CHUNK) {
        int chunk_count = count - chunk_start;
        if (chunk_count > BATCH_CHUNK) chunk_count = BATCH_CHUNK;

        for (int index = 0; index < chunk_count; index++) {
            int resident_index = chunk_start + index + 1;
            snprintf(name_bufs[index], sizeof(name_bufs[index]),
                     "resident-%d", resident_index);
            snprintf(instr_bufs[index], sizeof(instr_bufs[index]),
                     "Benchmark instructions for resident %d. "
                     "Unique instruction payload. Unique instruction payload. "
                     "Unique instruction payload. Unique instruction payload. "
                     "Unique instruction payload. Unique instruction payload. "
                     "Unique instruction payload. Unique instruction payload.",
                     resident_index);

            names[index] = (aither_shim_value){
                AITHER_SHIM_VALUE_STRING,
                { .string = { name_bufs[index], strlen(name_bufs[index]) } }
            };
            entries[index][0] = (aither_shim_entry){ "name", &names[index] };
            size_t entry_count = 1;
            if (with_instructions) {
                instrs[index] = (aither_shim_value){
                    AITHER_SHIM_VALUE_STRING,
                    { .string = { instr_bufs[index], strlen(instr_bufs[index]) } }
                };
                entries[index][1] = (aither_shim_entry){ "instructions", &instrs[index] };
                entry_count = 2;
            }
            configs[index] = (aither_shim_value){
                AITHER_SHIM_VALUE_OBJECT,
                { .object = { entries[index], entry_count } }
            };
        }

        aither_shim_value arguments = {
            AITHER_SHIM_VALUE_ARRAY, { .array = { configs, chunk_count } }
        };
        aither_shim_value result = { 0 };
        int ok = invoke(shim, "create_aitherons_batch", &arguments, &result, error);
        if (!ok || result.type != AITHER_SHIM_VALUE_ARRAY) {
            aither_shim_value_clear(&result);
            return 0;
        }

        size_t result_count = result.as.array.count;
        fprintf(stderr, "DEBUG: result array count=%zu\n", result_count);
        for (size_t i = 0; i < result_count; i++) {
            aither_shim_value *item = &result.as.array.values[i];
            if (item->type == AITHER_SHIM_VALUE_NUMBER) {
                out_ids[chunk_start + i] = (int)item->as.number;
                successes++;
                total_created++;
            } else if (item->type == AITHER_SHIM_VALUE_OBJECT) {
                const aither_shim_value *err = object_get(item, "error");
                const char *msg = err ? err->as.string.data : "unknown error";
                if (strstr(msg, "Maximum number of resident Aitherons")) {
                    rejections++;
                } else {
                    failures++;
                }
                out_ids[chunk_start + i] = 0;
            } else {
                failures++;
                out_ids[chunk_start + i] = 0;
            }
        }

        aither_shim_value_clear(&result);
    }

    *out_successes = successes;
    *out_failures = failures;
    *out_rejections = rejections;
    return 1;
}

static int aitheron_chat(aither_shim *shim, int id, const char *content,
                         aither_shim_error *error) {
    aither_shim_value role = {
        AITHER_SHIM_VALUE_STRING, { .string = { "user", sizeof("user") - 1 } }
    };
    aither_shim_value content_value = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { content, strlen(content) } }
    };
    aither_shim_entry message_entries[2] = {
        { "role", &role }, { "content", &content_value }
    };
    aither_shim_value message = {
        AITHER_SHIM_VALUE_OBJECT, { .object = { message_entries, 2 } }
    };
    /* Runtime:aitheron_chat(id, message, options) */
    aither_shim_value id_value = {
        AITHER_SHIM_VALUE_NUMBER, { .number = (double)id }
    };
    aither_shim_value call_args[2] = { id_value, message };
    aither_shim_value all_args = {
        AITHER_SHIM_VALUE_ARRAY, { .array = { call_args, 2 } }
    };
    aither_shim_value result = { 0 };
    int ok = invoke(shim, "aitheron_chat", &all_args, &result, error);
    aither_shim_value_clear(&result);
    return ok;
}

static int destroy_aitheron(aither_shim *shim, int id, aither_shim_error *error) {
    aither_shim_value id_value = {
        AITHER_SHIM_VALUE_NUMBER, { .number = (double)id }
    };
    aither_shim_value arguments = {
        AITHER_SHIM_VALUE_ARRAY, { .array = { &id_value, 1 } }
    };
    aither_shim_value result = { 0 };
    int ok = invoke(shim, "destroy_aitheron", &arguments, &result, error);
    aither_shim_value_clear(&result);
    return ok;
}

/* Measure the fixed cost of a single ABI round-trip: create + destroy one
   resident through the Shim. This isolates the per-invoke overhead (argument
   conversion, stack construction, result parsing) from the per-resident work
   that scales with the number of residents. */
static int abi_overhead_test(aither_shim *shim, int with_instructions,
                             double *out_elapsed, aither_shim_error *error) {
    int id = 0;
    double started = timer_seconds();
    if (!create_aitheron(shim, 1, with_instructions, &id, error)) {
        return 0;
    }
    if (!destroy_aitheron(shim, id, error)) {
        return 0;
    }
    *out_elapsed = timer_seconds() - started;
    return 1;
}

/* Measure a single create_aitheron invoke through the ABI. */
static int abi_create_single(aither_shim *shim, int with_instructions,
                             int *out_id, double *out_elapsed,
                             aither_shim_error *error) {
    double started = timer_seconds();
    int ok = create_aitheron(shim, 1, with_instructions, out_id, error);
    *out_elapsed = timer_seconds() - started;
    return ok;
}

/* Measure a single destroy_aitheron invoke through the ABI. */
static int abi_destroy_single(aither_shim *shim, int id,
                              double *out_elapsed, aither_shim_error *error) {
    double started = timer_seconds();
    int ok = destroy_aitheron(shim, id, error);
    *out_elapsed = timer_seconds() - started;
    return ok;
}

/* Measure a single aitheron_chat invoke through the ABI. */
static int abi_chat_single(aither_shim *shim, int id,
                           double *out_elapsed, aither_shim_error *error) {
    double started = timer_seconds();
    int ok = aitheron_chat(shim, id, "abi-chat-single", error);
    *out_elapsed = timer_seconds() - started;
    return ok;
}

static int create_shim(const char *model, aither_shim **out_shim) {
    aither_shim_value provider_name = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { "synthetic-benchmark", sizeof("synthetic-benchmark") - 1 } }
    };
    aither_shim_value local_mode = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { "local", sizeof("local") - 1 } }
    };
    aither_shim_value model_value = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { model, strlen(model) } }
    };
    aither_shim_value module_path_value = {
        AITHER_SHIM_VALUE_STRING,
        { .string = { "benchmarks/aither/fixtures/lua/synthetic_chat_provider.lua",
                      sizeof("benchmarks/aither/fixtures/lua/synthetic_chat_provider.lua") - 1 } }
    };
    aither_shim_entry chat_entries[4] = {
        { "provider", &provider_name },
        { "mode", &local_mode },
        { "model", &model_value },
        { "module_path", &module_path_value }
    };
    aither_shim_value chat = {
        AITHER_SHIM_VALUE_OBJECT, { .object = { chat_entries, 4 } }
    };
    aither_shim_value debug_mode = {
        AITHER_SHIM_VALUE_BOOLEAN, { .boolean = 0 }
    };
    aither_shim_value timeout = {
        AITHER_SHIM_VALUE_NUMBER, { .number = 5 }
    };
    aither_shim_value aitherons_enabled = {
        AITHER_SHIM_VALUE_BOOLEAN, { .boolean = 1 }
    };
    aither_shim_value max_resident = {
        AITHER_SHIM_VALUE_NUMBER, { .number = (double)g_scale }
    };
    aither_shim_entry config_entries[5] = {
        { "chat", &chat },
        { "debug", &debug_mode },
        { "timeout", &timeout },
        { "aitherons_enabled", &aitherons_enabled },
        { "max_resident_aitherons", &max_resident }
    };
    aither_shim_value host_config = {
        AITHER_SHIM_VALUE_OBJECT, { .object = { config_entries, 5 } }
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
    aither_shim_status status =
        aither_shim_create(&options, out_shim, &error);
    if (status != AITHER_SHIM_OK) {
        fprintf(stderr, "Runtime creation failed (%s)",
                aither_shim_status_name(status));
        if (error.message != NULL) fprintf(stderr, ": %s", error.message);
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

static double percentile(double *values, int count, double percentage) {
    if (count <= 0) return 0.0;
    /* Copy and sort. */
    double *copy = (double *)malloc((size_t)count * sizeof(double));
    if (!copy) return 0.0;
    for (int i = 0; i < count; i++) copy[i] = values[i];
    for (int i = 0; i < count - 1; i++) {
        for (int j = i + 1; j < count; j++) {
            if (copy[j] < copy[i]) {
                double tmp = copy[i];
                copy[i] = copy[j];
                copy[j] = tmp;
            }
        }
    }
    int idx = (int)ceil((double)count * percentage / 100.0);
    if (idx < 1) idx = 1;
    if (idx > count) idx = count;
    double value = copy[idx - 1];
    free(copy);
    return value;
}

static void print_csv_row(const char *phase, int scale, const char *profile,
                          int count, double elapsed, double ops_per_sec,
                          long successes, long failures, long rejections,
                          long completed, double p50_ms, double p95_ms,
                          double p99_ms) {
    printf("%s,%d,%s,cshim,%d,%.6f,%.6f,%ld,%ld,%ld,%ld,%.6f,%.6f,%.6f\n",
           phase, scale, profile, count, elapsed, ops_per_sec,
           successes, failures, rejections, completed, p50_ms, p95_ms, p99_ms);
    fflush(stdout);
}

static void print_csv_header(void) {
    printf(
        "phase,scale,profile,path,count,elapsed_seconds,ops_per_second,"
        "success_count,failed_count,rejected_count,completed_count,"
        "p50_ms,p95_ms,p99_ms\n");
    fflush(stdout);
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fprintf(stderr,
                "Usage: resident_capacity_host <scale> <profile> <batch-size>\n");
        return 2;
    }
    long scale = 0, batch_size = 0;
    if (!parse_integer(argv[1], 1, 2000000, &scale) ||
        !parse_integer(argv[3], 1, 100000, &batch_size)) {
        fprintf(stderr, "Invalid scale or batch-size\n");
        return 2;
    }
    g_profile = argv[2];
    g_scale = (int)scale;
    g_batch_size = (int)batch_size;

    int with_instructions = 0;
    if (strcmp(g_profile, "instructions") == 0) with_instructions = 1;
    else if (strcmp(g_profile, "history_one_turn") == 0) {
    } else if (strcmp(g_profile, "functional") == 0) {
        with_instructions = 1;
    } else if (strcmp(g_profile, "operations") == 0) {
        with_instructions = 1;
    } else if (strcmp(g_profile, "empty") != 0) {
        fprintf(stderr, "Unknown profile: %s\n", g_profile);
        return 2;
    }

    timer_initialize();
    aither_shim *shim = NULL;
    if (!create_shim("synthetic-benchmark-model", &shim)) return 1;

    puts("READY");
    fflush(stdout);

    char line[MAX_INPUT_LINE];
    int exit_code = 0;
    int run_seen = 0;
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
        if ((strcmp(line, "RUN\n") == 0 || strcmp(line, "RUN\r\n") == 0) &&
            !run_seen) {
            run_seen = 1;
            print_csv_header();

            /* Phase: abi_overhead -- fixed cost of a single C->Lua round-trip
               (create + destroy one resident through the Shim). */
            double abi_elapsed = 0.0;
            aither_shim_error abi_error = { 0 };
            int abi_ok = abi_overhead_test(shim, with_instructions,
                                           &abi_elapsed, &abi_error);
            if (!abi_ok) {
                const char *message =
                    abi_error.message ? abi_error.message : "unknown error";
                fprintf(stderr, "ABI overhead test failed: %s\n", message);
                aither_shim_error_clear(&abi_error);
                exit_code = 1;
                break;
            }
            aither_shim_error_clear(&abi_error);
            print_csv_row("abi_overhead", g_scale, g_profile, 1,
                          abi_elapsed,
                          abi_elapsed > 0 ? 1.0 / abi_elapsed : 0.0,
                          abi_ok ? 1 : 0, abi_ok ? 0 : 1, 0, 0,
                          0.0, 0.0, 0.0);

            /* Phase: abi_create_single / abi_destroy_single / abi_chat_single
               Isolate the cost of each individual ABI invoke type. */
            int single_id = 0;
            double abi_create_elapsed = 0.0, abi_destroy_elapsed = 0.0,
                   abi_chat_elapsed = 0.0;
            aither_shim_error single_error = { 0 };
            int create_ok = abi_create_single(shim, with_instructions,
                                              &single_id, &abi_create_elapsed,
                                              &single_error);
            if (!create_ok) {
                const char *message =
                    single_error.message ? single_error.message : "unknown error";
                fprintf(stderr, "ABI create single failed: %s\n", message);
                aither_shim_error_clear(&single_error);
                exit_code = 1;
                break;
            }
            aither_shim_error_clear(&single_error);
            int destroy_ok = abi_destroy_single(shim, single_id,
                                                &abi_destroy_elapsed,
                                                &single_error);
            if (!destroy_ok) {
                const char *message =
                    single_error.message ? single_error.message : "unknown error";
                fprintf(stderr, "ABI destroy single failed: %s\n", message);
                aither_shim_error_clear(&single_error);
                exit_code = 1;
                break;
            }
            aither_shim_error_clear(&single_error);

            /* Re-create for the chat single test. */
            int chat_id = 0;
            int chat_create_ok = abi_create_single(shim, with_instructions,
                                                   &chat_id, &abi_create_elapsed,
                                                   &single_error);
            if (!chat_create_ok) {
                const char *message =
                    single_error.message ? single_error.message : "unknown error";
                fprintf(stderr, "ABI create for chat single failed: %s\n", message);
                aither_shim_error_clear(&single_error);
                exit_code = 1;
                break;
            }
            aither_shim_error_clear(&single_error);
            int chat_ok = abi_chat_single(shim, chat_id,
                                          &abi_chat_elapsed, &single_error);
            if (!chat_ok) {
                const char *message =
                    single_error.message ? single_error.message : "unknown error";
                fprintf(stderr, "ABI chat single failed: %s\n", message);
                aither_shim_error_clear(&single_error);
                exit_code = 1;
                break;
            }
            aither_shim_error_clear(&single_error);
            /* Destroy the chat test resident. */
            int chat_destroy_ok = abi_destroy_single(shim, chat_id,
                                                     &abi_destroy_elapsed,
                                                     &single_error);
            if (!chat_destroy_ok) {
                const char *message =
                    single_error.message ? single_error.message : "unknown error";
                fprintf(stderr, "ABI destroy for chat single failed: %s\n", message);
                aither_shim_error_clear(&single_error);
                exit_code = 1;
                break;
            }
            aither_shim_error_clear(&single_error);

            print_csv_row("abi_create_single", g_scale, g_profile, 1,
                          abi_create_elapsed,
                          abi_create_elapsed > 0 ? 1.0 / abi_create_elapsed : 0.0,
                          create_ok ? 1 : 0, create_ok ? 0 : 1, 0, 0,
                          0.0, 0.0, 0.0);
            print_csv_row("abi_destroy_single", g_scale, g_profile, 1,
                          abi_destroy_elapsed,
                          abi_destroy_elapsed > 0 ? 1.0 / abi_destroy_elapsed : 0.0,
                          destroy_ok ? 1 : 0, destroy_ok ? 0 : 1, 0, 0,
                          0.0, 0.0, 0.0);
            print_csv_row("abi_chat_single", g_scale, g_profile, 1,
                          abi_chat_elapsed,
                          abi_chat_elapsed > 0 ? 1.0 / abi_chat_elapsed : 0.0,
                          chat_ok ? 1 : 0, chat_ok ? 0 : 1, 0, 0,
                          0.0, 0.0, 0.0);

            int *ids = (int *)malloc((size_t)g_scale * sizeof(int));
            if (!ids) {
                fprintf(stderr, "Out of memory allocating resident ids\n");
                exit_code = 1;
                break;
            }

            aither_shim_error error = { 0 };

            /* Phase: create (batch via single ABI call) */
            long create_successes = 0, create_failures = 0,
                 create_rejections = 0;
            int created_count = 0;
            double create_started = timer_seconds();
            if (!create_aitherons_batch(shim, g_scale, with_instructions, ids,
                                        &create_successes, &create_failures,
                                        &create_rejections, &error)) {
                const char *message =
                    error.message ? error.message : "unknown error";
                fprintf(stderr, "create_aitherons_batch failed: %s\n", message);
                aither_shim_error_clear(&error);
                exit_code = 1;
                free(ids);
                break;
            }
            created_count = create_successes;
            double create_elapsed = timer_seconds() - create_started;
            print_csv_row("create", g_scale, g_profile, created_count,
                          create_elapsed,
                          create_elapsed > 0
                              ? (double)create_successes / create_elapsed
                              : 0.0,
                          create_successes, create_failures, create_rejections,
                          0, 0.0, 0.0, 0.0);

            /* Phase: operation (history turns).
               Each operation is one completed synthetic chat turn appended to
               the resident's history. Count: history_one_turn=1, functional=2,
               operations=3; empty/instructions=0. */
            int operation_count = 0;
            if (strcmp(g_profile, "history_one_turn") == 0) operation_count = 1;
            else if (strcmp(g_profile, "functional") == 0) operation_count = 2;
            else if (strcmp(g_profile, "operations") == 0) operation_count = 3;
            long op_successes = 0, op_failures = 0, op_rejections = 0,
                 op_completed = 0;
            double *latencies = NULL;
            int latency_count = 0;
            int latency_capacity = 0;
            if (operation_count > 0) {
                latency_capacity = created_count * operation_count;
                latencies = (double *)malloc(
                    (size_t)latency_capacity * sizeof(double));
                if (!latencies) {
                    fprintf(stderr, "Out of memory allocating latencies\n");
                    exit_code = 1;
                    free(ids);
                    break;
                }
            }
            double op_started = timer_seconds();
            for (int i = 0; i < created_count; i++) {
                int id = ids[i];
                for (int op = 1; op <= operation_count; op++) {
                    double started = timer_seconds();
                    char content[64];
                    snprintf(content, sizeof(content), "op-%d-%d", op, id);
                    aither_shim_error error = { 0 };
                    int ok = aitheron_chat(shim, id, content, &error);
                    double elapsed = timer_seconds() - started;
                    if (latency_count < latency_capacity) {
                        latencies[latency_count++] = elapsed;
                    }
                    if (ok) {
                        op_successes++;
                        op_completed++;
                    } else {
                        const char *message =
                            error.message ? error.message : "unknown error";
                        if (strstr(message, "AGENT_BUSY") ||
                            strstr(message, "queue") ||
                            strstr(message, "Maximum")) {
                            op_rejections++;
                        } else {
                            op_failures++;
                        }
                        aither_shim_error_clear(&error);
                    }
                }
            }
            double op_elapsed = timer_seconds() - op_started;
            double p50 = 0, p95 = 0, p99 = 0;
            if (latency_count > 0) {
                p50 = percentile(latencies, latency_count, 50.0) * 1000.0;
                p95 = percentile(latencies, latency_count, 95.0) * 1000.0;
                p99 = percentile(latencies, latency_count, 99.0) * 1000.0;
            }
            print_csv_row("operation", g_scale, g_profile, created_count,
                          op_elapsed,
                          op_elapsed > 0 ? (double)op_completed / op_elapsed
                                         : 0.0,
                          op_successes, op_failures, op_rejections,
                          op_completed, p50, p95, p99);

            /* Phase: destroy */
            long destroy_successes = 0, destroy_failures = 0;
            double destroy_started = timer_seconds();
            for (int i = 0; i < created_count; i++) {
                aither_shim_error error = { 0 };
                if (destroy_aitheron(shim, ids[i], &error)) {
                    destroy_successes++;
                } else {
                    destroy_failures++;
                    aither_shim_error_clear(&error);
                }
            }
            double destroy_elapsed = timer_seconds() - destroy_started;
            print_csv_row("destroy", g_scale, g_profile, created_count,
                          destroy_elapsed,
                          destroy_elapsed > 0
                              ? (double)destroy_successes / destroy_elapsed
                              : 0.0,
                          destroy_successes, destroy_failures, 0, 0, 0.0, 0.0,
                          0.0);

            free(ids);
            free(latencies);

            /* Phase: validate -- confirm all created residents were destroyed.
               The C Shim does not expose per-Aitheron introspection via the
               generic invoke API, so validation is based on created/destroyed
               counts matching the requested scale. */
            long validate_successes = 0, validate_failures = 0;
            double validate_started = timer_seconds();
            int validate_create_ok = (created_count == g_scale);
            int validate_destroy_ok = (destroy_successes == created_count);
            if (validate_create_ok && validate_destroy_ok) {
                validate_successes = 1;
            } else {
                validate_failures = 1;
            }
            double validate_elapsed = timer_seconds() - validate_started;
            print_csv_row("validate", g_scale, g_profile, 1,
                          validate_elapsed,
                          validate_elapsed > 0 ? 1.0 / validate_elapsed : 0.0,
                          validate_successes, validate_failures, 0, 0,
                          0.0, 0.0, 0.0);
        }
    }

    aither_shim_error error = { 0 };
    if (!invoke(shim, "stop", NULL, NULL, &error)) exit_code = 1;
    else {
        puts("BYE");
        fflush(stdout);
    }
    aither_shim_error_clear(&error);
    aither_shim_destroy(shim);
    return exit_code;
}
