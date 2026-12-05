package io.aither.sdk;

import java.util.Iterator;
import java.util.NoSuchElementException;

/** A pull-based chat stream whose reads can block while waiting for provider output. */
public final class ChatStream implements
    Iterator<AitherRuntime.ChatStreamEvent>,
    Iterable<AitherRuntime.ChatStreamEvent>,
    AutoCloseable {
    private final AitherRuntime runtime;
    private final long streamId;
    private AitherRuntime.ChatStreamEvent next;
    private boolean fetched;
    private boolean completed;
    private boolean closed;

    ChatStream(AitherRuntime runtime, long streamId) {
        this.runtime = runtime;
        this.streamId = streamId;
    }

    @Override
    public Iterator<AitherRuntime.ChatStreamEvent> iterator() {
        return this;
    }

    /**
     * Reads whether another event exists, blocking until output arrives or the request times out.
     */
    @Override
    public synchronized boolean hasNext() {
        if (closed) {
            return false;
        }
        if (fetched) {
            return true;
        }
        if (completed) {
            return false;
        }

        try {
            Object value = runtime.nextChatStream(streamId);
            if (value == null) {
                closed = true;
                return false;
            }
            next = AitherRuntime.readChatStreamEvent(value);
            completed = next.type().equals("completed");
            fetched = true;
            return true;
        } catch (RuntimeException error) {
            try {
                close();
            } catch (RuntimeException closeError) {
                error.addSuppressed(closeError);
            }
            throw error;
        }
    }

    /** Returns the next delta or completion event. */
    @Override
    public synchronized AitherRuntime.ChatStreamEvent next() {
        if (!hasNext()) {
            throw new NoSuchElementException("Chat stream has completed");
        }
        AitherRuntime.ChatStreamEvent result = next;
        next = null;
        fetched = false;
        return result;
    }

    /** Releases the stream. An in-progress native read is bounded by the configured timeout. */
    @Override
    public synchronized void close() {
        if (closed) {
            return;
        }
        closed = true;
        next = null;
        fetched = false;
        runtime.closeChatStream(streamId);
    }
}
