#ifdef _MSC_VER

#define WIN32_LEAN_AND_MEAN

#include <windows.h>
#include <delayimp.h>
#include <string.h>

static FARPROC WINAPI aither_delay_load_hook(
    unsigned int event,
    DelayLoadInfo *info
) {
    HMODULE module;

    if (event != dliNotePreLoadLibrary || info == NULL || info->szDll == NULL) {
        return NULL;
    }
    if (_stricmp(info->szDll, "node.exe") != 0) {
        return NULL;
    }

    module = GetModuleHandleW(L"libnode.dll");
    if (module == NULL) {
        module = GetModuleHandleW(NULL);
    }
    return (FARPROC)module;
}

const PfnDliHook __pfnDliNotifyHook2 = aither_delay_load_hook;

#endif
