package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.runtime.AitherRuntimeBuilder;

/**
 * Customizes the embedded Runtime builder after properties have been applied.
 */
@FunctionalInterface
public interface AitherRuntimeBuilderCustomizer {
    /**
     * Applies additional settings to the embedded Runtime builder.
     *
     * @param builder builder configured from {@link AitherProperties}
     */
    void customize(AitherRuntimeBuilder builder);
}
