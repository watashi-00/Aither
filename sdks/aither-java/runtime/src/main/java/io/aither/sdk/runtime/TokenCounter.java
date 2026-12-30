package io.aither.sdk.runtime;

import java.util.Map;
import java.util.Objects;
import org.jspecify.annotations.Nullable;

/**
 * Token counter for Aitheron context budgets.
 *
 * <p>A counter is either the name of a counter registered in the Runtime
 * (for example by a Lua extension wrapping a model tokenizer, registered
 * through {@code runtime:register_token_counter} before start) or a fixed
 * bytes-per-token ratio. A Java function cannot cross the native boundary,
 * so exact tokenizers plug in on the Lua side and are selected by name.</p>
 *
 * @param name registered counter name, or {@code null} for a fixed ratio
 * @param bytesPerToken fixed bytes-per-token ratio, or {@code null} for a
 *                      registered counter
 */
public record TokenCounter(String name, @Nullable Double bytesPerToken) {

    /** Validates that exactly one counter form is set. */
    public TokenCounter {
        if ((name == null) == (bytesPerToken == null)) {
            throw new IllegalArgumentException(
                "TokenCounter requires exactly one of name or bytesPerToken"
            );
        }
        if (name != null && name.isBlank()) {
            throw new IllegalArgumentException("TokenCounter name must not be blank");
        }
        if (bytesPerToken != null
            && (!Double.isFinite(bytesPerToken) || bytesPerToken <= 0)) {
            throw new IllegalArgumentException(
                "TokenCounter bytesPerToken must be finite and positive"
            );
        }
    }

    /** Selects a counter registered in the Runtime by name. */
    public static TokenCounter named(String name) {
        return new TokenCounter(Objects.requireNonNull(name, "name"), null);
    }

    /** Counts tokens at a fixed bytes-per-token ratio. */
    public static TokenCounter bytesPerToken(double bytesPerToken) {
        return new TokenCounter(null, bytesPerToken);
    }

    /** Returns the Runtime configuration value for this counter. */
    Object toRuntimeValue() {
        return name != null ? name : Map.of("bytes_per_token", bytesPerToken);
    }
}
