#include "aither_jni_utils.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

struct jni_allocation {
    void *memory;
    struct jni_allocation *next;
};

#define JNI_MAX_VALUE_DEPTH 64

void *aither_jni_arena_allocate(jni_arena *arena, size_t size)
{
    if (size == 0) {
        size = 1;
    }

    void *memory = calloc(1, size);
    if (memory == NULL) {
        arena->out_of_memory = 1;
        return NULL;
    }
    jni_allocation *allocation = (jni_allocation *)malloc(sizeof(*allocation));
    if (allocation == NULL) {
        free(memory);
        arena->out_of_memory = 1;
        return NULL;
    }

    allocation->memory = memory;
    allocation->next = arena->allocations;
    arena->allocations = allocation;
    return memory;
}

void aither_jni_arena_clear(jni_arena *arena)
{
    jni_allocation *allocation = arena->allocations;
    while (allocation != NULL) {
        jni_allocation *next = allocation->next;
        free(allocation->memory);
        free(allocation);
        allocation = next;
    }
    arena->allocations = NULL;
}

int aither_jni_string_to_utf8(
    JNIEnv *env,
    jstring value,
    jni_arena *arena,
    jni_bytes *out_bytes
)
{
    if (value == NULL) {
        return 0;
    }

    jclass string_class = (*env)->FindClass(env, "java/lang/String");
    if (string_class == NULL) {
        return 0;
    }
    jmethodID get_bytes = (*env)->GetMethodID(
        env,
        string_class,
        "getBytes",
        "(Ljava/lang/String;)[B"
    );
    if (get_bytes == NULL) {
        (*env)->DeleteLocalRef(env, string_class);
        return 0;
    }
    jstring charset = (*env)->NewStringUTF(env, "UTF-8");
    if (charset == NULL) {
        (*env)->DeleteLocalRef(env, string_class);
        return 0;
    }
    jbyteArray bytes = (jbyteArray)(*env)->CallObjectMethod(
        env,
        value,
        get_bytes,
        charset
    );
    (*env)->DeleteLocalRef(env, charset);
    (*env)->DeleteLocalRef(env, string_class);
    if (bytes == NULL) {
        return 0;
    }

    jsize length = (*env)->GetArrayLength(env, bytes);
    if (length < 0 || (size_t)length == SIZE_MAX) {
        (*env)->DeleteLocalRef(env, bytes);
        return 0;
    }
    char *data = (char *)aither_jni_arena_allocate(arena, (size_t)length + 1);
    if (data == NULL) {
        (*env)->DeleteLocalRef(env, bytes);
        return 0;
    }
    if (length > 0) {
        (*env)->GetByteArrayRegion(env, bytes, 0, length, (jbyte *)data);
    }
    (*env)->DeleteLocalRef(env, bytes);
    if ((*env)->ExceptionCheck(env)) {
        return 0;
    }

    out_bytes->data = data;
    out_bytes->length = (size_t)length;
    return 1;
}

int aither_jni_bytes_contain_nul(const jni_bytes *bytes)
{
    return bytes->length > 0 && memchr(bytes->data, '\0', bytes->length) != NULL;
}

jstring aither_jni_new_string(JNIEnv *env, const char *data, size_t length)
{
    if (length > INT32_MAX) {
        return NULL;
    }
    jbyteArray bytes = (*env)->NewByteArray(env, (jsize)length);
    if (bytes == NULL) {
        return NULL;
    }
    if (length > 0) {
        (*env)->SetByteArrayRegion(env, bytes, 0, (jsize)length, (const jbyte *)data);
        if ((*env)->ExceptionCheck(env)) {
            (*env)->DeleteLocalRef(env, bytes);
            return NULL;
        }
    }

    jclass string_class = (*env)->FindClass(env, "java/lang/String");
    if (string_class == NULL) {
        (*env)->DeleteLocalRef(env, bytes);
        return NULL;
    }
    jmethodID constructor = (*env)->GetMethodID(
        env,
        string_class,
        "<init>",
        "([BLjava/lang/String;)V"
    );
    jstring charset = (*env)->NewStringUTF(env, "UTF-8");
    if (constructor == NULL || charset == NULL) {
        if (charset != NULL) {
            (*env)->DeleteLocalRef(env, charset);
        }
        (*env)->DeleteLocalRef(env, string_class);
        (*env)->DeleteLocalRef(env, bytes);
        return NULL;
    }
    jstring result = (jstring)(*env)->NewObject(
        env,
        string_class,
        constructor,
        bytes,
        charset
    );
    (*env)->DeleteLocalRef(env, charset);
    (*env)->DeleteLocalRef(env, string_class);
    (*env)->DeleteLocalRef(env, bytes);
    return result;
}

void aither_jni_throw_exception(JNIEnv *env, const char *class_name, const char *message)
{
    jclass exception_class = (*env)->FindClass(env, class_name);
    if (exception_class == NULL) {
        return;
    }
    jstring detail = aither_jni_new_string(env, message, strlen(message));
    if (detail == NULL) {
        (*env)->DeleteLocalRef(env, exception_class);
        return;
    }
    jmethodID constructor = (*env)->GetMethodID(
        env,
        exception_class,
        "<init>",
        "(Ljava/lang/String;)V"
    );
    if (constructor != NULL) {
        jobject exception = (*env)->NewObject(env, exception_class, constructor, detail);
        if (exception != NULL) {
            (*env)->Throw(env, (jthrowable)exception);
            (*env)->DeleteLocalRef(env, exception);
        }
    }
    (*env)->DeleteLocalRef(env, detail);
    (*env)->DeleteLocalRef(env, exception_class);
}


/* Runtime failures cross the boundary as the typed
   io.aither.sdk.error.AitherException, never as a bare
   IllegalStateException with the code only in the message. If the
   exception class cannot be loaded the pending class-loading error
   stands, which is itself the failure to report. */
void aither_jni_throw_aither_error(
    JNIEnv *env,
    const char *raw_code,
    const char *message
)
{
    jclass exception_class =
        (*env)->FindClass(env, "io/aither/sdk/error/AitherException");
    if (exception_class == NULL) {
        return;
    }
    jstring code = aither_jni_new_string(env, raw_code, strlen(raw_code));
    jstring detail = aither_jni_new_string(env, message, strlen(message));
    if (code != NULL && detail != NULL) {
        jmethodID constructor = (*env)->GetMethodID(
            env,
            exception_class,
            "<init>",
            "(Ljava/lang/String;Ljava/lang/String;)V"
        );
        if (constructor != NULL) {
            jobject exception =
                (*env)->NewObject(env, exception_class, constructor, code, detail);
            if (exception != NULL) {
                (*env)->Throw(env, (jthrowable)exception);
                (*env)->DeleteLocalRef(env, exception);
            }
        }
    }
    if (code != NULL) {
        (*env)->DeleteLocalRef(env, code);
    }
    if (detail != NULL) {
        (*env)->DeleteLocalRef(env, detail);
    }
    (*env)->DeleteLocalRef(env, exception_class);
}

/* Converts a Shim failure message ("method: code: detail") through
   AitherException.fromRuntimeMessage so the code, category, and
   retryable flag are structured and internal prefixes are dropped. */
static void aither_jni_throw_runtime_message(JNIEnv *env, const char *message)
{
    jclass exception_class =
        (*env)->FindClass(env, "io/aither/sdk/error/AitherException");
    if (exception_class == NULL) {
        return;
    }
    jstring detail = aither_jni_new_string(env, message, strlen(message));
    if (detail != NULL) {
        jmethodID factory = (*env)->GetStaticMethodID(
            env,
            exception_class,
            "fromRuntimeMessage",
            "(Ljava/lang/String;)Lio/aither/sdk/error/AitherException;"
        );
        if (factory != NULL) {
            jobject exception = (*env)->CallStaticObjectMethod(
                env, exception_class, factory, detail);
            if (exception != NULL && !(*env)->ExceptionCheck(env)) {
                (*env)->Throw(env, (jthrowable)exception);
            }
            if (exception != NULL) {
                (*env)->DeleteLocalRef(env, exception);
            }
        }
        (*env)->DeleteLocalRef(env, detail);
    }
    (*env)->DeleteLocalRef(env, exception_class);
}

void aither_jni_throw_conversion_error(
    JNIEnv *env,
    const jni_arena *arena,
    const char *message
)
{
    aither_jni_throw_exception(
        env,
        arena->out_of_memory
            ? "java/lang/OutOfMemoryError"
            : "java/lang/IllegalArgumentException",
        message
    );
}

/* The Shim already prefixes Lua errors with the internal method name,
   so the operation here is the boundary operation ("create" or
   "invoke"), never the method name. The composed message goes through
   AitherException.fromRuntimeMessage, which extracts the structured
   code and drops the internal prefixes. */
void aither_jni_throw_shim_error(
    JNIEnv *env,
    const char *operation,
    const aither_shim_error *error
)
{
    const char *message = error->message == NULL
        ? aither_shim_status_name(error->code)
        : error->message;
    size_t operation_length = strlen(operation);
    size_t message_length = strlen(message);
    if (operation_length > SIZE_MAX - message_length - 17) {
        aither_jni_throw_exception(env, "java/lang/OutOfMemoryError", "Could not format Shim error");
        return;
    }

    size_t length = operation_length + message_length + 16;
    char *full_message = (char *)malloc(length + 1);
    if (full_message == NULL) {
        aither_jni_throw_exception(env, "java/lang/OutOfMemoryError", "Could not allocate Shim error");
        return;
    }
    memcpy(full_message, "Aither ", 7);
    memcpy(full_message + 7, operation, operation_length);
    memcpy(full_message + 7 + operation_length, " failed: ", 9);
    memcpy(full_message + 16 + operation_length, message, message_length);
    full_message[length] = '\0';
    aither_jni_throw_runtime_message(env, full_message);
    free(full_message);
}

static int aither_jni_is_instance_of(JNIEnv *env, jobject value, const char *class_name)
{
    jclass type = (*env)->FindClass(env, class_name);
    if (type == NULL) {
        return 0;
    }
    int result = (*env)->IsInstanceOf(env, value, type);
    (*env)->DeleteLocalRef(env, type);
    return result;
}

int aither_jni_convert_java_value(
    JNIEnv *env,
    jobject input,
    jni_arena *arena,
    size_t depth,
    aither_shim_value *output
);

static int convert_java_map(
    JNIEnv *env,
    jobject map,
    jni_arena *arena,
    size_t depth,
    aither_shim_value *output
)
{
    jclass map_class = (*env)->FindClass(env, "java/util/Map");
    if (map_class == NULL) {
        return 0;
    }
    jmethodID size_method = (*env)->GetMethodID(env, map_class, "size", "()I");
    jmethodID entry_set_method = (*env)->GetMethodID(
        env,
        map_class,
        "entrySet",
        "()Ljava/util/Set;"
    );
    if (size_method == NULL || entry_set_method == NULL) {
        (*env)->DeleteLocalRef(env, map_class);
        return 0;
    }
    jint count = (*env)->CallIntMethod(env, map, size_method);
    jobject entry_set = (*env)->CallObjectMethod(env, map, entry_set_method);
    (*env)->DeleteLocalRef(env, map_class);
    if ((*env)->ExceptionCheck(env) || count < 0 || entry_set == NULL) {
        if (entry_set != NULL) {
            (*env)->DeleteLocalRef(env, entry_set);
        }
        return 0;
    }
    if ((size_t)count > SIZE_MAX / sizeof(aither_shim_entry)
        || (size_t)count > SIZE_MAX / sizeof(aither_shim_value)) {
        (*env)->DeleteLocalRef(env, entry_set);
        return 0;
    }

    aither_shim_entry *entries = count == 0
        ? NULL
        : (aither_shim_entry *)aither_jni_arena_allocate(
            arena,
            (size_t)count * sizeof(*entries)
        );
    aither_shim_value *values = count == 0
        ? NULL
        : (aither_shim_value *)aither_jni_arena_allocate(
            arena,
            (size_t)count * sizeof(*values)
        );
    if (count > 0 && (entries == NULL || values == NULL)) {
        (*env)->DeleteLocalRef(env, entry_set);
        return 0;
    }

    jclass set_class = (*env)->FindClass(env, "java/util/Set");
    if (set_class == NULL) {
        (*env)->DeleteLocalRef(env, entry_set);
        return 0;
    }
    jmethodID iterator_method = (*env)->GetMethodID(
        env,
        set_class,
        "iterator",
        "()Ljava/util/Iterator;"
    );
    jobject iterator = iterator_method == NULL
        ? NULL
        : (*env)->CallObjectMethod(env, entry_set, iterator_method);
    (*env)->DeleteLocalRef(env, set_class);
    (*env)->DeleteLocalRef(env, entry_set);
    if ((*env)->ExceptionCheck(env) || iterator == NULL) {
        if (iterator != NULL) {
            (*env)->DeleteLocalRef(env, iterator);
        }
        return 0;
    }

    jclass iterator_class = (*env)->FindClass(env, "java/util/Iterator");
    jclass entry_class = (*env)->FindClass(env, "java/util/Map$Entry");
    if (iterator_class == NULL || entry_class == NULL) {
        if (iterator_class != NULL) (*env)->DeleteLocalRef(env, iterator_class);
        if (entry_class != NULL) (*env)->DeleteLocalRef(env, entry_class);
        (*env)->DeleteLocalRef(env, iterator);
        return 0;
    }
    jmethodID has_next_method = (*env)->GetMethodID(
        env,
        iterator_class,
        "hasNext",
        "()Z"
    );
    jmethodID next_method = (*env)->GetMethodID(
        env,
        iterator_class,
        "next",
        "()Ljava/lang/Object;"
    );
    jmethodID get_key_method = (*env)->GetMethodID(
        env,
        entry_class,
        "getKey",
        "()Ljava/lang/Object;"
    );
    jmethodID get_value_method = (*env)->GetMethodID(
        env,
        entry_class,
        "getValue",
        "()Ljava/lang/Object;"
    );
    if (has_next_method == NULL || next_method == NULL
        || get_key_method == NULL || get_value_method == NULL) {
        (*env)->DeleteLocalRef(env, iterator_class);
        (*env)->DeleteLocalRef(env, entry_class);
        (*env)->DeleteLocalRef(env, iterator);
        return 0;
    }

    jint index = 0;
    int valid = 1;
    while ((*env)->CallBooleanMethod(env, iterator, has_next_method)) {
        jobject entry = (*env)->CallObjectMethod(env, iterator, next_method);
        if ((*env)->ExceptionCheck(env) || entry == NULL || index >= count) {
            if (entry != NULL) (*env)->DeleteLocalRef(env, entry);
            valid = 0;
            break;
        }
        jobject key = (*env)->CallObjectMethod(env, entry, get_key_method);
        jobject value = (*env)->CallObjectMethod(env, entry, get_value_method);
        if ((*env)->ExceptionCheck(env) || key == NULL
            || !aither_jni_is_instance_of(env, key, "java/lang/String")) {
            if (key != NULL) (*env)->DeleteLocalRef(env, key);
            if (value != NULL) (*env)->DeleteLocalRef(env, value);
            (*env)->DeleteLocalRef(env, entry);
            valid = 0;
            break;
        }

        jni_bytes key_bytes = { 0 };
        valid = aither_jni_string_to_utf8(env, (jstring)key, arena, &key_bytes)
            && !aither_jni_bytes_contain_nul(&key_bytes)
            && aither_jni_convert_java_value(env, value, arena, depth + 1, &values[index]);
        if (valid) {
            entries[index].key = key_bytes.data;
            entries[index].value = &values[index];
        }
        (*env)->DeleteLocalRef(env, key);
        if (value != NULL) (*env)->DeleteLocalRef(env, value);
        (*env)->DeleteLocalRef(env, entry);
        if (!valid || (*env)->ExceptionCheck(env)) {
            valid = 0;
            break;
        }
        index++;
    }
    valid = valid && !(*env)->ExceptionCheck(env) && index == count;
    (*env)->DeleteLocalRef(env, iterator_class);
    (*env)->DeleteLocalRef(env, entry_class);
    (*env)->DeleteLocalRef(env, iterator);
    if (!valid) {
        return 0;
    }

    output->type = AITHER_SHIM_VALUE_OBJECT;
    output->as.object.entries = entries;
    output->as.object.count = (size_t)count;
    return 1;
}

static int convert_java_list(
    JNIEnv *env,
    jobject list,
    jni_arena *arena,
    size_t depth,
    aither_shim_value *output
)
{
    jclass list_class = (*env)->FindClass(env, "java/util/List");
    if (list_class == NULL) {
        return 0;
    }
    jmethodID size_method = (*env)->GetMethodID(env, list_class, "size", "()I");
    jmethodID get_method = (*env)->GetMethodID(
        env,
        list_class,
        "get",
        "(I)Ljava/lang/Object;"
    );
    if (size_method == NULL || get_method == NULL) {
        (*env)->DeleteLocalRef(env, list_class);
        return 0;
    }
    jint count = (*env)->CallIntMethod(env, list, size_method);
    if ((*env)->ExceptionCheck(env) || count < 0
        || (size_t)count > SIZE_MAX / sizeof(aither_shim_value)) {
        (*env)->DeleteLocalRef(env, list_class);
        return 0;
    }
    aither_shim_value *values = count == 0
        ? NULL
        : (aither_shim_value *)aither_jni_arena_allocate(
            arena,
            (size_t)count * sizeof(*values)
        );
    if (count > 0 && values == NULL) {
        (*env)->DeleteLocalRef(env, list_class);
        return 0;
    }
    for (jint index = 0; index < count; index++) {
        jobject value = (*env)->CallObjectMethod(env, list, get_method, index);
        int converted = !(*env)->ExceptionCheck(env)
            && aither_jni_convert_java_value(env, value, arena, depth + 1, &values[index]);
        if (value != NULL) (*env)->DeleteLocalRef(env, value);
        if (!converted || (*env)->ExceptionCheck(env)) {
            (*env)->DeleteLocalRef(env, list_class);
            return 0;
        }
    }
    (*env)->DeleteLocalRef(env, list_class);

    output->type = AITHER_SHIM_VALUE_ARRAY;
    output->as.array.values = values;
    output->as.array.count = (size_t)count;
    return 1;
}

int aither_jni_convert_java_value(
    JNIEnv *env,
    jobject input,
    jni_arena *arena,
    size_t depth,
    aither_shim_value *output
)
{
    if (depth > JNI_MAX_VALUE_DEPTH) {
        return 0;
    }
    memset(output, 0, sizeof(*output));
    if (input == NULL) {
        output->type = AITHER_SHIM_VALUE_NULL;
        return 1;
    }
    if (aither_jni_is_instance_of(env, input, "java/lang/String")) {
        jni_bytes bytes = { 0 };
        if (!aither_jni_string_to_utf8(env, (jstring)input, arena, &bytes)) {
            return 0;
        }
        output->type = AITHER_SHIM_VALUE_STRING;
        output->as.string.data = bytes.data;
        output->as.string.length = bytes.length;
        return 1;
    }
    if (aither_jni_is_instance_of(env, input, "java/lang/Boolean")) {
        jclass boolean_class = (*env)->FindClass(env, "java/lang/Boolean");
        if (boolean_class == NULL) return 0;
        jmethodID boolean_value = (*env)->GetMethodID(
            env,
            boolean_class,
            "booleanValue",
            "()Z"
        );
        if (boolean_value == NULL) {
            (*env)->DeleteLocalRef(env, boolean_class);
            return 0;
        }
        jboolean value = (*env)->CallBooleanMethod(env, input, boolean_value);
        (*env)->DeleteLocalRef(env, boolean_class);
        if ((*env)->ExceptionCheck(env)) return 0;
        output->type = AITHER_SHIM_VALUE_BOOLEAN;
        output->as.boolean = value ? 1 : 0;
        return 1;
    }
    if (aither_jni_is_instance_of(env, input, "java/lang/Number")) {
        jclass number_class = (*env)->FindClass(env, "java/lang/Number");
        if (number_class == NULL) return 0;
        jmethodID double_value = (*env)->GetMethodID(
            env,
            number_class,
            "doubleValue",
            "()D"
        );
        if (double_value == NULL) {
            (*env)->DeleteLocalRef(env, number_class);
            return 0;
        }
        jdouble value = (*env)->CallDoubleMethod(env, input, double_value);
        (*env)->DeleteLocalRef(env, number_class);
        if ((*env)->ExceptionCheck(env)) return 0;
        output->type = AITHER_SHIM_VALUE_NUMBER;
        output->as.number = value;
        return 1;
    }
    if (aither_jni_is_instance_of(env, input, "java/util/Map")) {
        return convert_java_map(env, input, arena, depth, output);
    }
    if (aither_jni_is_instance_of(env, input, "java/util/List")) {
        return convert_java_list(env, input, arena, depth, output);
    }
    return 0;
}

jobject aither_jni_convert_shim_value(
    JNIEnv *env,
    const aither_shim_value *value,
    size_t depth
)
{
    if (depth > JNI_MAX_VALUE_DEPTH) {
        aither_jni_throw_aither_error(
            env,
            "invalid_runtime_response",
            "Shim result is nested too deeply"
        );
        return NULL;
    }
    switch (value->type) {
    case AITHER_SHIM_VALUE_NULL:
        return NULL;
    case AITHER_SHIM_VALUE_BOOLEAN: {
        jclass boolean_class = (*env)->FindClass(env, "java/lang/Boolean");
        if (boolean_class == NULL) return NULL;
        jmethodID value_of = (*env)->GetStaticMethodID(
            env,
            boolean_class,
            "valueOf",
            "(Z)Ljava/lang/Boolean;"
        );
        jobject result = value_of == NULL
            ? NULL
            : (*env)->CallStaticObjectMethod(
                env,
                boolean_class,
                value_of,
                value->as.boolean ? JNI_TRUE : JNI_FALSE
            );
        (*env)->DeleteLocalRef(env, boolean_class);
        return result;
    }
    case AITHER_SHIM_VALUE_NUMBER: {
        jclass number_class = (*env)->FindClass(env, "java/lang/Double");
        if (number_class == NULL) return NULL;
        jmethodID value_of = (*env)->GetStaticMethodID(
            env,
            number_class,
            "valueOf",
            "(D)Ljava/lang/Double;"
        );
        jobject result = value_of == NULL
            ? NULL
            : (*env)->CallStaticObjectMethod(env, number_class, value_of, value->as.number);
        (*env)->DeleteLocalRef(env, number_class);
        return result;
    }
    case AITHER_SHIM_VALUE_STRING:
        return aither_jni_new_string(
            env,
            value->as.string.data,
            value->as.string.length
        );
    case AITHER_SHIM_VALUE_ARRAY: {
        jclass list_class = (*env)->FindClass(env, "java/util/ArrayList");
        if (list_class == NULL) return NULL;
        jmethodID constructor = (*env)->GetMethodID(env, list_class, "<init>", "()V");
        jmethodID add = (*env)->GetMethodID(
            env,
            list_class,
            "add",
            "(Ljava/lang/Object;)Z"
        );
        jobject result = constructor == NULL
            ? NULL
            : (*env)->NewObject(env, list_class, constructor);
        if (result != NULL && add != NULL) {
            for (size_t index = 0; index < value->as.array.count; index++) {
                jobject item = aither_jni_convert_shim_value(
                    env,
                    &value->as.array.values[index],
                    depth + 1
                );
                if ((*env)->ExceptionCheck(env)) {
                    if (item != NULL) (*env)->DeleteLocalRef(env, item);
                    break;
                }
                (*env)->CallBooleanMethod(env, result, add, item);
                if (item != NULL) (*env)->DeleteLocalRef(env, item);
                if ((*env)->ExceptionCheck(env)) break;
            }
        }
        (*env)->DeleteLocalRef(env, list_class);
        if (add == NULL || (*env)->ExceptionCheck(env)) {
            if (result != NULL) (*env)->DeleteLocalRef(env, result);
            return NULL;
        }
        return result;
    }
    case AITHER_SHIM_VALUE_OBJECT: {
        jclass map_class = (*env)->FindClass(env, "java/util/LinkedHashMap");
        if (map_class == NULL) return NULL;
        jmethodID constructor = (*env)->GetMethodID(env, map_class, "<init>", "()V");
        jmethodID put = (*env)->GetMethodID(
            env,
            map_class,
            "put",
            "(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;"
        );
        jobject result = constructor == NULL
            ? NULL
            : (*env)->NewObject(env, map_class, constructor);
        if (result != NULL && put != NULL) {
            for (size_t index = 0; index < value->as.object.count; index++) {
                const aither_shim_entry *entry = &value->as.object.entries[index];
                jstring key = aither_jni_new_string(env, entry->key, strlen(entry->key));
                jobject item = aither_jni_convert_shim_value(env, entry->value, depth + 1);
                if (key == NULL || (*env)->ExceptionCheck(env)) {
                    if (key != NULL) (*env)->DeleteLocalRef(env, key);
                    if (item != NULL) (*env)->DeleteLocalRef(env, item);
                    break;
                }
                (*env)->CallObjectMethod(env, result, put, key, item);
                (*env)->DeleteLocalRef(env, key);
                if (item != NULL) (*env)->DeleteLocalRef(env, item);
                if ((*env)->ExceptionCheck(env)) break;
            }
        }
        (*env)->DeleteLocalRef(env, map_class);
        if (put == NULL || (*env)->ExceptionCheck(env)) {
            if (result != NULL) (*env)->DeleteLocalRef(env, result);
            return NULL;
        }
        return result;
    }
    default:
        aither_jni_throw_aither_error(
            env,
            "invalid_runtime_response",
            "Shim returned a value with an unsupported type"
        );
        return NULL;
    }
}

