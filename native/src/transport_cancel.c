/*
 * Transport cancellation request, kept in its own translation unit and
 * static library so hosts that only need to cancel an in-flight operation
 * (the Java JNI bridge) do not link the full transport and its OpenSSL
 * dependency. The token state lives in the shared struct from
 * transport_cancel.h; there is no global state here.
 */
#include "aither/transport.h"
#include "aither/transport_cancel.h"

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#else
#include <sys/socket.h>
#endif

void aither_transport_cancel_token_request(
    aither_transport_cancel_token *cancel_token
)
{
    if (cancel_token == NULL) {
        return;
    }

    aither_transport_cancel_token_lock(cancel_token);
    cancel_token->cancelled = 1;
    intptr_t socket_handle = cancel_token->socket_handle;
    if (socket_handle != -1) {
#ifdef _WIN32
        shutdown((SOCKET)socket_handle, SD_BOTH);
#else
        shutdown((int)socket_handle, SHUT_RDWR);
#endif
    }
    aither_transport_cancel_token_unlock(cancel_token);
}

int aither_transport_cancel_token_is_cancelled(
    aither_transport_cancel_token *cancel_token
)
{
    if (cancel_token == NULL) {
        return 0;
    }
    aither_transport_cancel_token_lock(cancel_token);
    int cancelled = cancel_token->cancelled;
    aither_transport_cancel_token_unlock(cancel_token);
    return cancelled;
}
