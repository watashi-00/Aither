package io.aither.sdk.internal.runtime;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

final class ProviderConnectionErrorsTest {
    @Test
    void connectionFailureNamesTheDefaultProviderHostAndNextStep() {
        List<String> endpoints = ProviderConnectionErrors.endpointsFrom(
            Map.of("chat", Map.of(
                "provider", "ollama",
                "model", "llama3.2:latest"
            ))
        );
        assertEquals(List.of("ollama at 127.0.0.1:11434"), endpoints);

        RuntimeException failure = AitherException.fromRuntimeMessage(
            "Aither invoke failed: chat: transport: connection failed");
        RuntimeException enriched =
            ProviderConnectionErrors.enrich(failure, endpoints);

        assertTrue(enriched.getMessage().contains(
            "Could not connect to provider ollama at 127.0.0.1:11434"));
        assertTrue(enriched.getMessage().contains(
            "Check that the provider is running"));
        assertTrue(enriched.getMessage().contains("base_url"));
        assertSame(failure, enriched.getCause());
        assertEquals(
            AitherErrorCode.PROVIDER_CONNECTION_FAILED,
            ((AitherException) enriched).code());
        assertTrue(((AitherException) enriched).retryable());
    }

    @Test
    void explicitBaseUrlHostIsNamedWithoutItsCredentials() {
        List<String> endpoints = ProviderConnectionErrors.endpointsFrom(
            Map.of("embedding", Map.of(
                "provider", "openai_compatible",
                "model", "embed",
                "base_url",
                "https://user:secret@embed.example.test:8443/v1?key=secret"
            ))
        );

        assertEquals(
            List.of("openai_compatible at embed.example.test:8443"),
            endpoints
        );
        assertFalse(endpoints.get(0).contains("secret"));
    }

    @Test
    void nonConnectionFailuresPassThroughUnchanged() {
        RuntimeException failure = AitherException.fromRuntimeMessage(
            "chat: provider: model not found");

        assertSame(
            failure,
            ProviderConnectionErrors.enrich(
                failure, List.of("ollama at 127.0.0.1:11434"))
        );
    }
}
