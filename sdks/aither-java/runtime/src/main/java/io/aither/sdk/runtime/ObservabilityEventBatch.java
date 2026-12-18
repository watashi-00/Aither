package io.aither.sdk.runtime;

import java.util.List;

/**
 * One drained batch of observability events.
 *
 * @param events events in emission order
 * @param dropped events lost to bounded-buffer overflow since the
 *                previous drain
 */
public record ObservabilityEventBatch(
    List<ObservabilityEvent> events,
    long dropped
) {
    /** Copies the event list. */
    public ObservabilityEventBatch {
        events = events == null ? List.of() : List.copyOf(events);
    }
}
