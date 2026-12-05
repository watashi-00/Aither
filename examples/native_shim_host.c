#include "aither/shim.h"

#include <stdio.h>
#include <string.h>

static int report_error(const char *operation, const aither_shim_error *error)
{
    fprintf(stderr, "%s failed (%s)", operation, aither_shim_status_name(error->code));
    if (error->message.data != NULL) {
        fprintf(stderr, ": %s", error->message.data);
    }
    fputc('\n', stderr);
    return 1;
}

static int check_state(
    aither_shim *shim,
    aither_runtime_state expected,
    const char *operation,
    aither_shim_error *error
)
{
    aither_runtime_state actual;
    aither_shim_status status = aither_shim_get_state(shim, &actual, error);
    if (status != AITHER_SHIM_OK) {
        return report_error(operation, error);
    }
    if (actual != expected) {
        fprintf(stderr, "%s returned an unexpected Runtime state\n", operation);
        return 1;
    }
    return 0;
}

int main(int argc, char **argv)
{
    int embedding_mode = argc > 1 && strcmp(argv[1], "embed") == 0;
    int input_index = embedding_mode ? 2 : 1;
    const char *input = argc > input_index
        ? argv[input_index]
        : "Reply with a short greeting.";
    aither_shim_options options = {
        sizeof(aither_shim_options),
        "examples\\native_shim_bootstrap.lua",
        "src\\?.lua;src\\?\\init.lua",
        "build\\native\\lua\\?.dll"
    };
    aither_shim_error error = { 0 };
    aither_shim *shim = NULL;

    aither_shim_status status = aither_shim_create(&options, &shim, &error);
    if (status != AITHER_SHIM_OK) {
        int result = report_error("create", &error);
        aither_shim_error_clear(&error);
        return result;
    }

    if (check_state(shim, AITHER_RUNTIME_CREATED, "initial status", &error)) {
        aither_shim_destroy(shim);
        aither_shim_error_clear(&error);
        return 1;
    }
    status = aither_shim_start(shim, &error);
    if (status != AITHER_SHIM_OK) {
        int result = report_error("start", &error);
        aither_shim_destroy(shim);
        aither_shim_error_clear(&error);
        return result;
    }
    if (check_state(shim, AITHER_RUNTIME_RUNNING, "started status", &error)) {
        aither_shim_stop(shim, NULL);
        aither_shim_destroy(shim);
        aither_shim_error_clear(&error);
        return 1;
    }

    if (embedding_mode) {
        aither_shim_embedding embedding = { 0 };
        status = aither_shim_embed(
            shim,
            input,
            strlen(input),
            &embedding,
            &error
        );
        if (status != AITHER_SHIM_OK) {
            int result = report_error("embed", &error);
            aither_shim_embedding_clear(&embedding);
            aither_shim_stop(shim, NULL);
            aither_shim_destroy(shim);
            aither_shim_error_clear(&error);
            return result;
        }

        printf("Model: %s\nDimensions: %zu\n", embedding.model.data, embedding.dimensions);
        aither_shim_embedding_clear(&embedding);
    } else {
        aither_shim_message message = {
            "user",
            input,
            strlen(input)
        };
        aither_shim_chat_response response = { 0 };
        status = aither_shim_chat(shim, &message, 1, &response, &error);
        if (status != AITHER_SHIM_OK) {
            int result = report_error("chat", &error);
            aither_shim_chat_response_clear(&response);
            aither_shim_stop(shim, NULL);
            aither_shim_destroy(shim);
            aither_shim_error_clear(&error);
            return result;
        }

        fwrite(response.content.data, 1, response.content.length, stdout);
        fputs("\nModel: ", stdout);
        fwrite(response.model.data, 1, response.model.length, stdout);
        fputc('\n', stdout);
        aither_shim_chat_response_clear(&response);
    }
    aither_shim_error_clear(&error);
    status = aither_shim_stop(shim, &error);
    if (status != AITHER_SHIM_OK) {
        int result = report_error("stop", &error);
        aither_shim_destroy(shim);
        aither_shim_error_clear(&error);
        return result;
    }
    if (check_state(shim, AITHER_RUNTIME_STOPPED, "stopped status", &error)) {
        aither_shim_destroy(shim);
        aither_shim_error_clear(&error);
        return 1;
    }

    aither_shim_destroy(shim);
    aither_shim_error_clear(&error);
    return 0;
}
