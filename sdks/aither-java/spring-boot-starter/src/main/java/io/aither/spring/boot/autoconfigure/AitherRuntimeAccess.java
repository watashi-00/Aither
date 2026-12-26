package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.runtime.AitherRuntime;
import java.util.Optional;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Provides borrowed access to the Runtime selected for the context's AitherClient.
 * The Runtime remains owned and closed by the application context or client.
 */
public final class AitherRuntimeAccess {
    private final AtomicReference<AitherRuntime> runtime = new AtomicReference<>();

    /** Creates the Runtime access handle. */
    public AitherRuntimeAccess() {}

    /** Returns the selected embedded Runtime, or empty when service transport is active. */
    public Optional<AitherRuntime> runtime() {
        AitherRuntime selectedRuntime = runtime.get();
        return selectedRuntime == null || selectedRuntime.isClosed()
            ? Optional.empty()
            : Optional.of(selectedRuntime);
    }

    void setRuntime(AitherRuntime selectedRuntime) {
        if (!selectedRuntime.isStarted() || selectedRuntime.isClosed()) {
            throw new AitherException(
                AitherErrorCode.RUNTIME_NOT_STARTED, "Only a started AitherRuntime can be exposed");
        }
        runtime.set(selectedRuntime);
    }

    void clear() {
        runtime.set(null);
    }
}
