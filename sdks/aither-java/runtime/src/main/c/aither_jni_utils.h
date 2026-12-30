#ifndef AITHER_JNI_UTILS_H
#define AITHER_JNI_UTILS_H

#include "aither/shim.h"

#include <jni.h>

typedef struct jni_allocation jni_allocation;

typedef struct {
    jni_allocation *allocations;
    int out_of_memory;
} jni_arena;

typedef struct {
    char *data;
    size_t length;
} jni_bytes;

void *aither_jni_arena_allocate(jni_arena *arena, size_t size);
void aither_jni_arena_clear(jni_arena *arena);
int aither_jni_string_to_utf8(
    JNIEnv *env,
    jstring value,
    jni_arena *arena,
    jni_bytes *out_bytes
);
int aither_jni_bytes_contain_nul(const jni_bytes *bytes);
jstring aither_jni_new_string(JNIEnv *env, const char *data, size_t length);
void aither_jni_throw_exception(
    JNIEnv *env,
    const char *class_name,
    const char *message
);
/* Throws io.aither.sdk.error.AitherException with a structured code. */
void aither_jni_throw_aither_error(
    JNIEnv *env,
    const char *raw_code,
    const char *message
);
void aither_jni_throw_conversion_error(
    JNIEnv *env,
    const jni_arena *arena,
    const char *message
);
void aither_jni_throw_shim_error(
    JNIEnv *env,
    const char *operation,
    const aither_shim_error *error
);
int aither_jni_convert_java_value(
    JNIEnv *env,
    jobject input,
    jni_arena *arena,
    size_t depth,
    aither_shim_value *output
);
jobject aither_jni_convert_shim_value(
    JNIEnv *env,
    const aither_shim_value *value,
    size_t depth
);

#endif
