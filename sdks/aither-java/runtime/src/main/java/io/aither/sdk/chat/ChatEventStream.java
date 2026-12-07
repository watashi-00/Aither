package io.aither.sdk.chat;

import java.util.Iterator;

/**
 * Pull-based chat response events.
 *
 * <p>Reading may block while waiting for provider output. Closing the stream
 * requests cancellation and releases its resources.</p>
 */
public interface ChatEventStream extends
    Iterator<ChatStreamEvent>,
    Iterable<ChatStreamEvent>,
    AutoCloseable {
    /** Cancels any in-progress read and releases the stream resources. */
    @Override
    void close();
}
