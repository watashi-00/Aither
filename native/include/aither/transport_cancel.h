#ifndef AITHER_TRANSPORT_CANCEL_H
#define AITHER_TRANSPORT_CANCEL_H

#include <stdint.h>
#include <stdlib.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
typedef SRWLOCK aither_transport_cancel_lock;
#else
#include <pthread.h>
typedef pthread_mutex_t aither_transport_cancel_lock;
#endif

typedef struct aither_transport_cancel_token {
    aither_transport_cancel_lock lock;
    intptr_t socket_handle;
    int cancelled;
} aither_transport_cancel_token;

static inline aither_transport_cancel_token *
aither_transport_cancel_token_create(void)
{
    aither_transport_cancel_token *token =
        (aither_transport_cancel_token *)calloc(1, sizeof(*token));
    if (token == NULL) {
        return NULL;
    }
#ifdef _WIN32
    InitializeSRWLock(&token->lock);
#else
    if (pthread_mutex_init(&token->lock, NULL) != 0) {
        free(token);
        return NULL;
    }
#endif
    token->socket_handle = -1;
    return token;
}

static inline void aither_transport_cancel_token_lock(
    aither_transport_cancel_token *token
)
{
#ifdef _WIN32
    AcquireSRWLockExclusive(&token->lock);
#else
    pthread_mutex_lock(&token->lock);
#endif
}

static inline void aither_transport_cancel_token_unlock(
    aither_transport_cancel_token *token
)
{
#ifdef _WIN32
    ReleaseSRWLockExclusive(&token->lock);
#else
    pthread_mutex_unlock(&token->lock);
#endif
}

static inline void aither_transport_cancel_token_destroy(
    aither_transport_cancel_token *token
)
{
    if (token == NULL) {
        return;
    }
#ifndef _WIN32
    pthread_mutex_destroy(&token->lock);
#endif
    free(token);
}

#endif
