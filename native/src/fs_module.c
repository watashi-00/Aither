#include <lauxlib.h>
#include <lua.h>

#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <io.h>
#else
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

typedef struct {
#ifdef _WIN32
    HANDLE handle;
#else
    int descriptor;
#endif
} filesystem_lock;

static const char *LOCK_METATABLE = "aither.fs.lock";

static int filesystem_lock_close(lua_State *state)
{
    filesystem_lock *lock = (filesystem_lock *)luaL_checkudata(
        state,
        1,
        LOCK_METATABLE
    );
#ifdef _WIN32
    if (lock->handle != INVALID_HANDLE_VALUE) {
        CloseHandle(lock->handle);
        lock->handle = INVALID_HANDLE_VALUE;
    }
#else
    if (lock->descriptor >= 0) {
        flock(lock->descriptor, LOCK_UN);
        close(lock->descriptor);
        lock->descriptor = -1;
    }
#endif
    lua_pushboolean(state, 1);
    return 1;
}

static int filesystem_acquire_lock(lua_State *state)
{
    size_t path_length = 0;
    const char *path = luaL_checklstring(state, 1, &path_length);
    if (path_length == 0 || memchr(path, '\0', path_length) != NULL) {
        return luaL_argerror(state, 1, "path must be non-empty and contain no null bytes");
    }

    filesystem_lock *lock = (filesystem_lock *)lua_newuserdata(
        state,
        sizeof(*lock)
    );
#ifdef _WIN32
    lock->handle = CreateFileA(
        path,
        GENERIC_READ | GENERIC_WRITE,
        0,
        NULL,
        OPEN_ALWAYS,
        FILE_ATTRIBUTE_NORMAL,
        NULL
    );
    if (lock->handle == INVALID_HANDLE_VALUE) {
        DWORD error = GetLastError();
        lua_pop(state, 1);
        if (error == ERROR_SHARING_VIOLATION || error == ERROR_LOCK_VIOLATION) {
            lua_pushnil(state);
            lua_pushliteral(state, "filesystem path is already locked");
        } else {
            lua_pushnil(state);
            lua_pushfstring(state, "could not acquire filesystem lock (Windows error %d)",
                (int)error);
        }
        return 2;
    }
#else
    lock->descriptor = open(path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR);
    if (lock->descriptor < 0) {
        int error = errno;
        lua_pop(state, 1);
        lua_pushnil(state);
        lua_pushfstring(state, "could not open filesystem lock: %s", strerror(error));
        return 2;
    }
    if (flock(lock->descriptor, LOCK_EX | LOCK_NB) != 0) {
        int error = errno;
        close(lock->descriptor);
        lock->descriptor = -1;
        lua_pop(state, 1);
        lua_pushnil(state);
        if (error == EWOULDBLOCK || error == EAGAIN) {
            lua_pushliteral(state, "filesystem path is already locked");
        } else {
            lua_pushfstring(state, "could not acquire filesystem lock: %s",
                strerror(error));
        }
        return 2;
    }
#endif
    luaL_setmetatable(state, LOCK_METATABLE);
    return 1;
}

static int filesystem_write_atomic(lua_State *state)
{
    size_t path_length = 0;
    size_t data_length = 0;
    const char *path = luaL_checklstring(state, 1, &path_length);
    const char *data = luaL_checklstring(state, 2, &data_length);
    if (path_length == 0 || memchr(path, '\0', path_length) != NULL) {
        return luaL_argerror(state, 1, "path must be non-empty and contain no null bytes");
    }

#ifdef _WIN32
    char *directory = (char *)malloc(path_length + 1);
    if (directory == NULL) {
        lua_pushnil(state);
        lua_pushliteral(state, "could not allocate atomic-write path");
        return 2;
    }
    memcpy(directory, path, path_length);
    directory[path_length] = '\0';
    char *separator = strrchr(directory, '\\');
    char *forward_separator = strrchr(directory, '/');
    if (forward_separator != NULL
        && (separator == NULL || forward_separator > separator)) {
        separator = forward_separator;
    }
    if (separator == NULL) {
        directory[0] = '.';
        directory[1] = '\0';
    } else if (separator == directory
        || (separator == directory + 2 && directory[1] == ':')) {
        separator[1] = '\0';
    } else {
        *separator = '\0';
    }

    char temporary[MAX_PATH];
    if (GetTempFileNameA(directory, "ath", 0, temporary) == 0) {
        DWORD error = GetLastError();
        free(directory);
        lua_pushnil(state);
        lua_pushfstring(state, "could not create atomic-write temporary file (Windows error %d)",
            (int)error);
        return 2;
    }
    free(directory);

    HANDLE file = CreateFileA(
        temporary,
        GENERIC_WRITE,
        0,
        NULL,
        TRUNCATE_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        NULL
    );
    if (file == INVALID_HANDLE_VALUE) {
        DWORD error = GetLastError();
        DeleteFileA(temporary);
        lua_pushnil(state);
        lua_pushfstring(state, "could not open atomic-write temporary file (Windows error %d)",
            (int)error);
        return 2;
    }

    size_t offset = 0;
    int success = 1;
    DWORD write_error = ERROR_SUCCESS;
    while (offset < data_length) {
        DWORD chunk = data_length - offset > MAXDWORD
            ? MAXDWORD
            : (DWORD)(data_length - offset);
        DWORD written = 0;
        BOOL write_ok = WriteFile(file, data + offset, chunk, &written, NULL);
        if (!write_ok || written == 0) {
            write_error = write_ok ? ERROR_WRITE_FAULT : GetLastError();
            success = 0;
            break;
        }
        offset += written;
    }
    if (success && !FlushFileBuffers(file)) {
        write_error = GetLastError();
        success = 0;
    }
    if (!CloseHandle(file) && success) {
        write_error = GetLastError();
        success = 0;
    }
    if (success && !MoveFileExA(
            temporary,
            path,
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        write_error = GetLastError();
        success = 0;
    }
    if (!success) {
        DeleteFileA(temporary);
        lua_pushnil(state);
        lua_pushfstring(state, "atomic file write failed (Windows error %d)",
            (int)write_error);
        return 2;
    }
#else
    if (path_length > SIZE_MAX - sizeof(".tmp.XXXXXX")) {
        lua_pushnil(state);
        lua_pushliteral(state, "atomic-write path is too long");
        return 2;
    }
    char *temporary = (char *)malloc(path_length + sizeof(".tmp.XXXXXX"));
    if (temporary == NULL) {
        lua_pushnil(state);
        lua_pushliteral(state, "could not allocate atomic-write path");
        return 2;
    }
    memcpy(temporary, path, path_length);
    memcpy(temporary + path_length, ".tmp.XXXXXX", sizeof(".tmp.XXXXXX"));

    int descriptor = mkstemp(temporary);
    if (descriptor < 0) {
        int error = errno;
        free(temporary);
        lua_pushnil(state);
        lua_pushfstring(state, "could not create atomic-write temporary file: %s",
            strerror(error));
        return 2;
    }
    fchmod(descriptor, S_IRUSR | S_IWUSR);
    size_t offset = 0;
    int success = 1;
    int write_error = 0;
    while (offset < data_length) {
        ssize_t written = write(descriptor, data + offset, data_length - offset);
        if (written < 0) {
            if (errno == EINTR) {
                continue;
            }
            write_error = errno;
            success = 0;
            break;
        }
        if (written == 0) {
            write_error = EIO;
            success = 0;
            break;
        }
        offset += (size_t)written;
    }
    if (success && fsync(descriptor) != 0) {
        write_error = errno;
        success = 0;
    }
    if (close(descriptor) != 0 && success) {
        write_error = errno;
        success = 0;
    }

    if (success && rename(temporary, path) != 0) {
        write_error = errno;
        success = 0;
    }
    if (success) {
        char *directory = (char *)malloc(path_length + 1);
        if (directory == NULL) {
            write_error = ENOMEM;
            success = 0;
        } else {
            memcpy(directory, path, path_length);
            directory[path_length] = '\0';
            char *separator = strrchr(directory, '/');
            if (separator == NULL) {
                directory[0] = '.';
                directory[1] = '\0';
            } else if (separator == directory) {
                separator[1] = '\0';
            } else {
                *separator = '\0';
            }
            int directory_fd = open(directory, O_RDONLY);
            free(directory);
            if (directory_fd < 0 || fsync(directory_fd) != 0) {
                write_error = errno;
                success = 0;
            }
            if (directory_fd >= 0) {
                close(directory_fd);
            }
        }
    }

    if (!success) {
        unlink(temporary);
        free(temporary);
        lua_pushnil(state);
        lua_pushfstring(state, "atomic file write failed: %s", strerror(write_error));
        return 2;
    }
    free(temporary);
#endif
    lua_pushboolean(state, 1);
    return 1;
}

static int filesystem_read_file(lua_State *state)
{
    size_t path_length = 0;
    const char *path = luaL_checklstring(state, 1, &path_length);
    lua_Integer maximum_size = luaL_checkinteger(state, 2);
    if (path_length == 0 || memchr(path, '\0', path_length) != NULL) {
        return luaL_argerror(state, 1, "path must be non-empty and contain no null bytes");
    }
    if (maximum_size < 0 || (uint64_t)maximum_size > SIZE_MAX - 1) {
        return luaL_argerror(state, 2, "maximum size must be a non-negative integer");
    }

#ifdef _WIN32
    HANDLE file = CreateFileA(
        path,
        GENERIC_READ,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        NULL,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        NULL
    );
    if (file == INVALID_HANDLE_VALUE) {
        DWORD error = GetLastError();
        lua_pushnil(state);
        if (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND) {
            lua_pushliteral(state, "not_found");
        } else {
            lua_pushfstring(state, "could not open file (Windows error %d)", (int)error);
        }
        return 2;
    }

    LARGE_INTEGER size;
    size.QuadPart = -1;
    if (!GetFileSizeEx(file, &size) || size.QuadPart < 0
        || (uint64_t)size.QuadPart > (uint64_t)maximum_size) {
        DWORD error = GetLastError();
        CloseHandle(file);
        lua_pushnil(state);
        if (size.QuadPart >= 0
            && (uint64_t)size.QuadPart > (uint64_t)maximum_size) {
            lua_pushliteral(state, "file exceeds configured maximum size");
        } else {
            lua_pushfstring(state, "could not inspect file size (Windows error %d)",
                (int)error);
        }
        return 2;
    }

    size_t length = (size_t)size.QuadPart;
    char *contents = (char *)malloc(length == 0 ? 1 : length);
    if (contents == NULL) {
        CloseHandle(file);
        lua_pushnil(state);
        lua_pushliteral(state, "could not allocate file contents");
        return 2;
    }
    size_t offset = 0;
    int success = 1;
    DWORD read_error = ERROR_SUCCESS;
    while (offset < length) {
        DWORD chunk = length - offset > MAXDWORD
            ? MAXDWORD
            : (DWORD)(length - offset);
        DWORD bytes_read = 0;
        BOOL read_ok = ReadFile(file, contents + offset, chunk, &bytes_read, NULL);
        if (!read_ok || bytes_read == 0) {
            read_error = read_ok ? ERROR_HANDLE_EOF : GetLastError();
            success = 0;
            break;
        }
        offset += bytes_read;
    }
    CloseHandle(file);
    if (!success) {
        free(contents);
        lua_pushnil(state);
        lua_pushfstring(state, "could not read file (Windows error %d)",
            (int)read_error);
        return 2;
    }
    lua_pushlstring(state, contents, length);
    free(contents);
#else
    int descriptor = open(path, O_RDONLY);
    if (descriptor < 0) {
        int error = errno;
        lua_pushnil(state);
        if (error == ENOENT) {
            lua_pushliteral(state, "not_found");
        } else {
            lua_pushfstring(state, "could not open file: %s", strerror(error));
        }
        return 2;
    }
    struct stat status;
    memset(&status, 0, sizeof(status));
    if (fstat(descriptor, &status) != 0 || !S_ISREG(status.st_mode)
        || status.st_size < 0 || (uint64_t)status.st_size > (uint64_t)maximum_size) {
        int error = errno;
        int too_large = status.st_size >= 0
            && (uint64_t)status.st_size > (uint64_t)maximum_size;
        close(descriptor);
        lua_pushnil(state);
        if (too_large) {
            lua_pushliteral(state, "file exceeds configured maximum size");
        } else {
            lua_pushfstring(state, "could not inspect file: %s",
                strerror(error == 0 ? EINVAL : error));
        }
        return 2;
    }

    size_t length = (size_t)status.st_size;
    char *contents = (char *)malloc(length == 0 ? 1 : length);
    if (contents == NULL) {
        close(descriptor);
        lua_pushnil(state);
        lua_pushliteral(state, "could not allocate file contents");
        return 2;
    }
    size_t offset = 0;
    int success = 1;
    int read_error = 0;
    while (offset < length) {
        ssize_t bytes_read = read(descriptor, contents + offset, length - offset);
        if (bytes_read < 0) {
            if (errno == EINTR) {
                continue;
            }
            read_error = errno;
            success = 0;
            break;
        }
        if (bytes_read == 0) {
            read_error = EIO;
            success = 0;
            break;
        }
        offset += (size_t)bytes_read;
    }
    close(descriptor);
    if (!success) {
        free(contents);
        lua_pushnil(state);
        lua_pushfstring(state, "could not read file: %s", strerror(read_error));
        return 2;
    }
    lua_pushlstring(state, contents, length);
    free(contents);
#endif
    return 1;
}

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

/* Shared array metatable per Lua state, as in the shim: the marker
   is a shape tag, not per-array state. */
static const char array_metatable_registry_key;

static void push_array_metatable(lua_State *state)
{
    lua_rawgetp(state, LUA_REGISTRYINDEX, &array_metatable_registry_key);
    if (lua_istable(state, -1)) {
        return;
    }
    lua_pop(state, 1);
    lua_createtable(state, 0, 1);
    lua_pushboolean(state, 1);
    lua_setfield(state, -2, "__aither_array");
    lua_pushvalue(state, -1);
    lua_rawsetp(state, LUA_REGISTRYINDEX, &array_metatable_registry_key);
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
    push_array_metatable(state);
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
    { "acquire_lock", filesystem_acquire_lock },
    { "write_atomic", filesystem_write_atomic },
    { "read_file", filesystem_read_file },
    { NULL, NULL }
};

static const luaL_Reg filesystem_lock_functions[] = {
    { "close", filesystem_lock_close },
    { NULL, NULL }
};

#ifdef _WIN32
__declspec(dllexport)
#endif
int luaopen_aither_fs__native(lua_State *state)
{
    luaL_checkversion(state);
    luaL_newmetatable(state, LOCK_METATABLE);
    lua_newtable(state);
    luaL_setfuncs(state, filesystem_lock_functions, 0);
    lua_setfield(state, -2, "__index");
    lua_pushcfunction(state, filesystem_lock_close);
    lua_setfield(state, -2, "__gc");
    lua_pop(state, 1);
    luaL_newlib(state, filesystem_functions);
    return 1;
}
