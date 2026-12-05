#include <lauxlib.h>
#include <lua.h>

#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <dirent.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

typedef struct {
    char **paths;
    size_t count;
    size_t capacity;
} extension_manifests;

static char *join_path(const char *directory, const char *path)
{
    size_t directory_length = strlen(directory);
    size_t path_length = strlen(path);
    int has_separator = directory_length > 0
        && (directory[directory_length - 1] == '/'
            || directory[directory_length - 1] == '\\');
    size_t separator_length = has_separator ? 0 : 1;
    if (directory_length > SIZE_MAX - separator_length
        || directory_length + separator_length > SIZE_MAX - path_length
        || directory_length + separator_length + path_length == SIZE_MAX) {
        return NULL;
    }

    size_t length = directory_length + separator_length + path_length;
    char *result = (char *)malloc(length + 1);
    if (result == NULL) {
        return NULL;
    }
    memcpy(result, directory, directory_length);
    if (!has_separator) {
#ifdef _WIN32
        result[directory_length] = '\\';
#else
        result[directory_length] = '/';
#endif
    }
    memcpy(result + directory_length + separator_length, path, path_length);
    result[length] = '\0';
    return result;
}

static int append_manifest(extension_manifests *manifests, const char *path)
{
    if (manifests->count == manifests->capacity) {
        size_t capacity = manifests->capacity == 0 ? 8 : manifests->capacity * 2;
        if (capacity < manifests->capacity
            || capacity > SIZE_MAX / sizeof(*manifests->paths)) {
            return 0;
        }
        char **paths = (char **)realloc(
            manifests->paths,
            capacity * sizeof(*manifests->paths)
        );
        if (paths == NULL) {
            return 0;
        }
        manifests->paths = paths;
        manifests->capacity = capacity;
    }

    size_t length = strlen(path);
    char *copy = (char *)malloc(length + 1);
    if (copy == NULL) {
        return 0;
    }
    memcpy(copy, path, length + 1);
    manifests->paths[manifests->count++] = copy;
    return 1;
}

static void clear_manifests(extension_manifests *manifests)
{
    for (size_t index = 0; index < manifests->count; index++) {
        free(manifests->paths[index]);
    }
    free(manifests->paths);
    manifests->paths = NULL;
    manifests->count = 0;
    manifests->capacity = 0;
}

static int compare_paths(const void *left, const void *right)
{
    const char *const *left_path = (const char *const *)left;
    const char *const *right_path = (const char *const *)right;
    return strcmp(*left_path, *right_path);
}

static int push_manifests(lua_State *state, extension_manifests *manifests)
{
    if (manifests->count > INT_MAX) {
        clear_manifests(manifests);
        return luaL_error(state, "too many extension manifests in directory");
    }

    if (manifests->count > 1) {
        qsort(
            manifests->paths,
            manifests->count,
            sizeof(*manifests->paths),
            compare_paths
        );
    }
    lua_createtable(state, (int)manifests->count, 0);
    lua_createtable(state, 0, 1);
    lua_pushboolean(state, 1);
    lua_setfield(state, -2, "__aither_array");
    lua_setmetatable(state, -2);
    for (size_t index = 0; index < manifests->count; index++) {
        lua_pushstring(state, manifests->paths[index]);
        lua_rawseti(state, -2, (lua_Integer)(index + 1));
    }
    clear_manifests(manifests);
    return 1;
}

#ifdef _WIN32
static int list_manifests(
    lua_State *state,
    const char *root,
    int allow_missing,
    extension_manifests *manifests
)
{
    DWORD root_attributes = GetFileAttributesA(root);
    if (root_attributes == INVALID_FILE_ATTRIBUTES) {
        DWORD error = GetLastError();
        if (allow_missing
            && (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND)) {
            return 1;
        }
        lua_pushfstring(state, "could not access extension directory '%s' (Windows error %d)",
            root, (int)error);
        return 0;
    }
    if ((root_attributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        lua_pushfstring(state, "extension root is not a directory: %s", root);
        return 0;
    }

    char *pattern = join_path(root, "*");
    if (pattern == NULL) {
        lua_pushliteral(state, "could not allocate extension search path");
        return 0;
    }

    WIN32_FIND_DATAA entry;
    HANDLE search = FindFirstFileA(pattern, &entry);
    free(pattern);
    if (search == INVALID_HANDLE_VALUE) {
        DWORD error = GetLastError();
        if (error == ERROR_FILE_NOT_FOUND) {
            return 1;
        }
        lua_pushfstring(state, "could not enumerate extension directory '%s' (Windows error %d)",
            root, (int)error);
        return 0;
    }

    int success = 1;
    do {
        if ((entry.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0
            || strcmp(entry.cFileName, ".") == 0
            || strcmp(entry.cFileName, "..") == 0) {
            continue;
        }

        char *child = join_path(root, entry.cFileName);
        char *manifest = child == NULL ? NULL : join_path(child, "manifest.lua");
        free(child);
        if (manifest == NULL) {
            lua_pushliteral(state, "could not allocate extension manifest path");
            success = 0;
            break;
        }

        DWORD attributes = GetFileAttributesA(manifest);
        if (attributes != INVALID_FILE_ATTRIBUTES
            && (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            if (!append_manifest(manifests, manifest)) {
                lua_pushliteral(state, "could not allocate extension manifest list");
                success = 0;
                free(manifest);
                break;
            }
        } else if (attributes == INVALID_FILE_ATTRIBUTES) {
            DWORD error = GetLastError();
            if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND) {
                lua_pushfstring(state,
                    "could not inspect extension manifest '%s' (Windows error %d)",
                    manifest, (int)error);
                success = 0;
                free(manifest);
                break;
            }
        }
        free(manifest);
    } while (FindNextFileA(search, &entry));

    DWORD search_error = GetLastError();
    FindClose(search);
    if (success && search_error != ERROR_NO_MORE_FILES) {
        lua_pushfstring(state,
            "could not finish enumerating extension directory '%s' (Windows error %d)",
            root, (int)search_error);
        success = 0;
    }
    return success;
}
#else
static int list_manifests(
    lua_State *state,
    const char *root,
    int allow_missing,
    extension_manifests *manifests
)
{
    struct stat root_status;
    if (stat(root, &root_status) != 0) {
        int error = errno;
        if (allow_missing && error == ENOENT) {
            return 1;
        }
        lua_pushfstring(state, "could not access extension directory '%s': %s",
            root, strerror(error));
        return 0;
    }
    if (!S_ISDIR(root_status.st_mode)) {
        lua_pushfstring(state, "extension root is not a directory: %s", root);
        return 0;
    }

    DIR *directory = opendir(root);
    if (directory == NULL) {
        int error = errno;
        lua_pushfstring(state, "could not enumerate extension directory '%s': %s",
            root, strerror(error));
        return 0;
    }

    int success = 1;
    int read_error = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(directory);
        if (entry == NULL) {
            read_error = errno;
            break;
        }
        if (strcmp(entry->d_name, ".") == 0 || strcmp(entry->d_name, "..") == 0) {
            continue;
        }

        char *child = join_path(root, entry->d_name);
        if (child == NULL) {
            lua_pushliteral(state, "could not allocate extension directory path");
            success = 0;
            break;
        }

        struct stat child_status;
        if (stat(child, &child_status) != 0) {
            int error = errno;
            free(child);
            if (error == ENOENT) {
                continue;
            }
            lua_pushfstring(state, "could not inspect extension directory entry: %s",
                strerror(error));
            success = 0;
            break;
        }
        if (!S_ISDIR(child_status.st_mode)) {
            free(child);
            continue;
        }

        char *manifest = join_path(child, "manifest.lua");
        free(child);
        if (manifest == NULL) {
            lua_pushliteral(state, "could not allocate extension manifest path");
            success = 0;
            break;
        }

        struct stat manifest_status;
        if (stat(manifest, &manifest_status) == 0) {
            if (S_ISREG(manifest_status.st_mode)
                && !append_manifest(manifests, manifest)) {
                lua_pushliteral(state, "could not allocate extension manifest list");
                success = 0;
                free(manifest);
                break;
            }
        } else {
            int error = errno;
            if (error != ENOENT) {
                lua_pushfstring(state, "could not inspect extension manifest '%s': %s",
                    manifest, strerror(error));
                success = 0;
                free(manifest);
                break;
            }
        }
        free(manifest);
    }

    closedir(directory);
    if (success && read_error != 0) {
        lua_pushfstring(state, "could not finish enumerating extension directory '%s': %s",
            root, strerror(read_error));
        success = 0;
    }
    return success;
}
#endif

static int filesystem_list_extension_manifests(lua_State *state)
{
    size_t root_length = 0;
    const char *root = luaL_checklstring(state, 1, &root_length);
    if (root_length == 0 || memchr(root, '\0', root_length) != NULL) {
        return luaL_argerror(state, 1, "path must be non-empty and contain no null bytes");
    }

    extension_manifests manifests = { 0 };
    if (!list_manifests(state, root, lua_toboolean(state, 2), &manifests)) {
        clear_manifests(&manifests);
        return lua_error(state);
    }
    return push_manifests(state, &manifests);
}

static const luaL_Reg filesystem_functions[] = {
    { "list_extension_manifests", filesystem_list_extension_manifests },
    { NULL, NULL }
};

#ifdef _WIN32
__declspec(dllexport)
#endif
int luaopen_aither_fs__native(lua_State *state)
{
    luaL_checkversion(state);
    luaL_newlib(state, filesystem_functions);
    return 1;
}
