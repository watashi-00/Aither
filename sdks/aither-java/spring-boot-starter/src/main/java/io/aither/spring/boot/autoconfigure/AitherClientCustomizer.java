package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.client.AitherClient;

/**
 * Customizes the Aither client builder after properties have been applied.
 */
@FunctionalInterface
public interface AitherClientCustomizer {
    /**
     * Applies additional settings to the service client builder.
     *
     * @param builder builder configured from {@link AitherProperties}
     */
    void customize(AitherClient.Builder builder);
}
