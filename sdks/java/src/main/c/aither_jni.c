#include "aither/shim.h"
#include "aither_jni_utils.h"

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#else
#include <sys/socket.h>
#endif

#include <jni.h>

#include <stdint.h>

#include "aither/transport_cancel.h"

static aither_shim *get_shim(JNIEnv *env, jlong handle)
{
    if (handle == 0) {
        aither_jni_throw_exception(env, "java/lang/IllegalStateException", "Runtime is closed");
        return NULL;
    }
    return (aither_shim *)(intptr_t)handle;
}

JNIEXPORT jlong JNICALL Java_io_aither_sdk_AitherRuntime_nativeCreate(
    JNIEnv *env,
    jclass type,
    jstring bootstrap_path,
    jstring lua_path,
    jstring lua_cpath,
    jobject host_configuration
)
{
    (void)type;
    jni_arena arena = { 0 };
    jni_bytes bootstrap = { 0 };
    jni_bytes lua = { 0 };
    jni_bytes cpath = { 0 };
    aither_shim_value config = { 0 };
    aither_shim_options options = { 0 };
    if (!aither_jni_string_to_utf8(env, bootstrap_path, &arena, &bootstrap)
        || !aither_jni_string_to_utf8(env, lua_path, &arena, &lua)
        || !aither_jni_string_to_utf8(env, lua_cpath, &arena, &cpath)
        || aither_jni_bytes_contain_nul(&bootstrap)
        || aither_jni_bytes_contain_nul(&lua)
        || aither_jni_bytes_contain_nul(&cpath)
        || !aither_jni_convert_java_value(env, host_configuration, &arena, 0, &config)
        || config.type != AITHER_SHIM_VALUE_OBJECT) {
        aither_jni_arena_clear(&arena);
        if (!(*env)->ExceptionCheck(env)) {
            aither_jni_throw_conversion_error(
                env,
                &arena,
                "Bootstrap paths must be strings and host configuration must be a string-keyed map"
            );
        }
        return 0;
    }

    options.struct_size = sizeof(options);
    options.bootstrap_path = bootstrap.data;
    options.lua_path = lua.data;
    options.lua_cpath = cpath.data;
    options.host_config = &config;

    aither_shim_error error = { 0 };
    aither_shim *shim = NULL;
    aither_shim_status status = aither_shim_create(&options, &shim, &error);
    aither_jni_arena_clear(&arena);
    if (status != AITHER_SHIM_OK) {
        aither_jni_throw_shim_error(env, "create", &error);
        aither_shim_error_clear(&error);
        return 0;
    }
    aither_shim_error_clear(&error);
    return (jlong)(intptr_t)shim;
}

JNIEXPORT void JNICALL Java_io_aither_sdk_AitherRuntime_nativeDestroy(
    JNIEnv *env,
    jclass type,
    jlong handle
)
{
    (void)env;
    (void)type;
    aither_shim_destroy((aither_shim *)(intptr_t)handle);
}

JNIEXPORT jlong JNICALL Java_io_aither_sdk_AitherRuntime_nativeCreateStreamCancelToken(
    JNIEnv *env,
    jclass type
)
{
    (void)type;
    aither_transport_cancel_token *token =
        aither_transport_cancel_token_create();
    if (token == NULL) {
        aither_jni_throw_exception(
            env,
            "java/lang/OutOfMemoryError",
            "Could not allocate a stream cancellation token"
        );
        return 0;
    }
    return (jlong)(intptr_t)token;
}

JNIEXPORT void JNICALL Java_io_aither_sdk_AitherRuntime_nativeCancelStream(
    JNIEnv *env,
    jclass type,
    jlong handle
)
{
    (void)env;
    (void)type;
    aither_transport_cancel_token *token =
        (aither_transport_cancel_token *)(intptr_t)handle;
    if (token == NULL) {
        return;
    }

    aither_transport_cancel_token_lock(token);
    token->cancelled = 1;
    if (token->socket_handle != -1) {
#ifdef _WIN32
        shutdown((SOCKET)token->socket_handle, SD_BOTH);
#else
        shutdown((int)token->socket_handle, SHUT_RDWR);
#endif
    }
    aither_transport_cancel_token_unlock(token);
}

JNIEXPORT void JNICALL Java_io_aither_sdk_AitherRuntime_nativeDestroyStreamCancelToken(
    JNIEnv *env,
    jclass type,
    jlong handle
)
{
    (void)env;
    (void)type;
    aither_transport_cancel_token_destroy(
        (aither_transport_cancel_token *)(intptr_t)handle
    );
}

JNIEXPORT jobject JNICALL Java_io_aither_sdk_AitherRuntime_nativeInvoke(
    JNIEnv *env,
    jclass type,
    jlong handle,
    jstring method,
    jobjectArray arguments,
    jboolean capture_result
)
{
    (void)type;
    aither_shim *shim = get_shim(env, handle);
    if (shim == NULL) return NULL;
    if (arguments == NULL) {
        aither_jni_throw_exception(env, "java/lang/IllegalArgumentException", "Arguments are required");
        return NULL;
    }

    jni_arena arena = { 0 };
    jni_bytes method_bytes = { 0 };
    if (!aither_jni_string_to_utf8(env, method, &arena, &method_bytes)
        || method_bytes.length == 0
        || aither_jni_bytes_contain_nul(&method_bytes)) {
        aither_jni_arena_clear(&arena);
        if (!(*env)->ExceptionCheck(env)) {
            aither_jni_throw_conversion_error(
                env,
                &arena,
                "Method must be a non-empty string without NUL characters"
            );
        }
        return NULL;
    }

    jsize count = (*env)->GetArrayLength(env, arguments);
    if (count < 0 || (size_t)count > SIZE_MAX / sizeof(aither_shim_value)) {
        aither_jni_arena_clear(&arena);
        aither_jni_throw_exception(env, "java/lang/OutOfMemoryError", "Too many invocation arguments");
        return NULL;
    }
    aither_shim_value *values = count == 0
        ? NULL
        : (aither_shim_value *)aither_jni_arena_allocate(
            &arena,
            (size_t)count * sizeof(*values)
        );
    if (count > 0 && values == NULL) {
        aither_jni_arena_clear(&arena);
        aither_jni_throw_exception(env, "java/lang/OutOfMemoryError", "Could not allocate arguments");
        return NULL;
    }
    int valid = 1;
    for (jsize index = 0; index < count; index++) {
        jobject argument = (*env)->GetObjectArrayElement(env, arguments, index);
        valid = !(*env)->ExceptionCheck(env)
            && aither_jni_convert_java_value(env, argument, &arena, 0, &values[index]);
        if (argument != NULL) (*env)->DeleteLocalRef(env, argument);
        if (!valid || (*env)->ExceptionCheck(env)) {
            valid = 0;
            break;
        }
    }
    if (!valid) {
        aither_jni_arena_clear(&arena);
        if (!(*env)->ExceptionCheck(env)) {
            aither_jni_throw_conversion_error(
                env,
                &arena,
                "Values must be null, strings, numbers, booleans, maps, or lists"
            );
        }
        return NULL;
    }

    aither_shim_value input = {
        AITHER_SHIM_VALUE_ARRAY,
        { .array = { values, (size_t)count } }
    };
    aither_shim_value result = { 0 };
    aither_shim_error error = { 0 };
    aither_shim_status status = aither_shim_invoke(
        shim,
        method_bytes.data,
        &input,
        capture_result == JNI_TRUE ? &result : NULL,
        &error
    );
    if (status != AITHER_SHIM_OK) {
        aither_jni_throw_shim_error(env, method_bytes.data, &error);
        aither_jni_arena_clear(&arena);
        aither_shim_value_clear(&result);
        aither_shim_error_clear(&error);
        return NULL;
    }
    aither_jni_arena_clear(&arena);

    jobject java_result = capture_result == JNI_TRUE
        ? aither_jni_convert_shim_value(env, &result, 0)
        : NULL;
    aither_shim_value_clear(&result);
    aither_shim_error_clear(&error);
    return java_result;
}
