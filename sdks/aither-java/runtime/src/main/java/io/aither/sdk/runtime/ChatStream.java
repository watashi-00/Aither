package io.aither.sdk.runtime;

import io.aither.sdk.chat.ChatEventStream;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.util.Iterator;
import java.util.NoSuchElementException;

/** A pull-based chat stream whose reads can block while waiting for provider output. */
public final class ChatStream implements ChatEventStream {
    private final AitherRuntime runtime;
    private final long streamId;
    private final long cancelToken;
    private final Object stateLock = new Object();
    private ChatStreamEvent next;
    private boolean fetched;
    private boolean completed;
    private boolean reading;
    private volatile boolean closed;

    ChatStream(AitherRuntime runtime, long streamId, long cancelToken) {
        this.runtime = runtime;
        this.streamId = streamId;
        this.cancelToken = cancelToken;
    }

    @Override
    public Iterator<ChatStreamEvent> iterator() {
        return this;
    }

    /**
     * Reads whether another event exists, blocking until output arrives or a deadline expires.
     */
    @Override
    public boolean hasNext() {
        synchronized (stateLock) {
            while (reading && !closed) {
                try {
                    stateLock.wait();
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                    throw new AitherException(AitherErrorCode.CANCELLED, 
                        "Interrupted while waiting for the next chat stream event",
                        error
                    );
                }
            }
            if (closed) {
                return false;
            }
            if (fetched) {
                return true;
            }
            if (completed) {
                return false;
            }
            reading = true;
        }

        Object value;
        ChatStreamEvent event;
        try {
            value = runtime.nextChatStream(streamId);
            while (runtime.dispatchHostToolStreamEvent(streamId, value)) {
                value = runtime.nextChatStream(streamId);
            }
            event = value == null ? null : AitherRuntime.readChatStreamEvent(value);
        } catch (RuntimeException error) {
            synchronized (stateLock) {
                reading = false;
                stateLock.notifyAll();
            }
            try {
                close();
            } catch (RuntimeException closeError) {
                error.addSuppressed(closeError);
            }
            throw error;
        }

        boolean releaseToken = false;
        boolean hasNext;
        synchronized (stateLock) {
            reading = false;
            stateLock.notifyAll();
            if (closed) {
                return false;
            }
            if (value == null) {
                completed = true;
                closed = true;
                releaseToken = true;
                hasNext = false;
            } else {
                next = event;
                completed = next.type() == ChatStreamEvent.Type.COMPLETED;
                fetched = true;
                releaseToken = completed;
                hasNext = true;
            }
        }
        if (releaseToken) {
            runtime.finishStream(cancelToken);
        }
        return hasNext;
    }

    /** Returns the next delta or completion event. */
    @Override
    public ChatStreamEvent next() {
        if (!hasNext()) {
            throw new NoSuchElementException("Chat stream has completed");
        }
        synchronized (stateLock) {
            if (closed || !fetched) {
                throw new NoSuchElementException("Chat stream has completed");
            }
            ChatStreamEvent result = next;
            next = null;
            fetched = false;
            return result;
        }
    }

    /** Cancels any in-progress native read and releases the stream. */
    @Override
    public void close() {
        synchronized (stateLock) {
            if (closed) {
                return;
            }
            closed = true;
            next = null;
            fetched = false;
            stateLock.notifyAll();
        }
        runtime.cancelStream(cancelToken);
        runtime.closeChatStream(streamId, cancelToken);
    }
}
