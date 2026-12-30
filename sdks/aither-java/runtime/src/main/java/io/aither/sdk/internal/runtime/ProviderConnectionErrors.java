package io.aither.sdk.internal.runtime;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.net.URI;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * Names the configured provider host in a connection error.
 *
 * <p>The Runtime error that crosses the JNI boundary says only
 * {@code transport: connection failed}: no provider, no host, no next
 * step. The SDK knows the host configuration, so it keeps the provider
 * endpoints from it and appends where the connection was headed and
 * what to check, mirroring the JavaScript SDK.</p>
 */
public final class ProviderConnectionErrors {
    // Default provider endpoints, mirroring the bundled provider
    // adapters. Only used when the host configuration does not set
    // base_url explicitly.
    private static final Map<String, String> DEFAULT_HOSTS = Map.of(
        "anthropic", "api.anthropic.com",
        "openai", "api.openai.com",
        "postgres", "127.0.0.1:5432",
        "qdrant", "127.0.0.1:6333"
    );

    private ProviderConnectionErrors() {
    }

    /**
     * Provider endpoints named by a host configuration, as
     * {@code "<provider> at <host>"} labels.
     */
    public static List<String> endpointsFrom(Map<String, ?> hostConfiguration) {
        List<String> endpoints = new ArrayList<>();
        Set<String> seen = new LinkedHashSet<>();
        if (hostConfiguration == null) {
            return endpoints;
        }
        for (String slot : List.of(
            "chat", "embedding", "vector_store", "session_store")) {
            collect(hostConfiguration.get(slot), endpoints, seen);
        }
        if (hostConfiguration.get("chat_providers") instanceof Map<?, ?> named) {
            for (Object configuration : named.values()) {
                collect(configuration, endpoints, seen);
            }
        }
        return List.copyOf(endpoints);
    }

    /**
     * Returns the error unchanged unless it is a provider connection
     * failure, in which case the returned error names the configured
     * provider host and the next step, with the original as cause.
     */
    public static RuntimeException enrich(
        RuntimeException error,
        List<String> endpoints
    ) {
        String message = error.getMessage();
        boolean connectionFailure = error instanceof AitherException typed
            ? typed.code() == AitherErrorCode.PROVIDER_CONNECTION_FAILED
            : message != null && isConnectionFailure(message);
        if (!connectionFailure) {
            return error;
        }
        String target;
        if (endpoints.size() == 1) {
            target = " to provider " + endpoints.get(0);
        } else if (endpoints.size() > 1) {
            target = " to a configured provider ("
                + String.join(", ", endpoints) + ")";
        } else {
            target = " to the configured provider";
        }
        return new AitherException(
            AitherErrorCode.PROVIDER_CONNECTION_FAILED,
            message + ". Could not connect" + target
                + ". Check that the provider is running and reachable, "
                + "and that base_url in the host configuration points "
                + "at it, then retry.",
            error
        );
    }

    private static boolean isConnectionFailure(String message) {
        String normalized = message.toLowerCase(Locale.ROOT);
        return normalized.contains("connection failed")
            || normalized.contains("name resolution failed");
    }

    private static void collect(
        Object value,
        List<String> endpoints,
        Set<String> seen
    ) {
        if (!(value instanceof Map<?, ?> configuration)) {
            return;
        }
        if (!(configuration.get("provider") instanceof String provider)
            || provider.isBlank()) {
            return;
        }
        String host = null;
        if (configuration.get("base_url") instanceof String baseUrl) {
            host = hostOf(baseUrl);
        }
        if (host == null
            && configuration.get("host") instanceof String configuredHost
            && !configuredHost.isBlank()) {
            host = configuration.get("port") instanceof Number port
                ? configuredHost + ":" + port.intValue()
                : configuredHost;
        }
        if (host == null && provider.equals("ollama")) {
            boolean cloud = "cloud".equals(configuration.get("mode"))
                || (configuration.get("base_url") instanceof String baseUrl
                    && baseUrl.startsWith("https://"));
            host = cloud ? "ollama.com" : "127.0.0.1:11434";
        }
        if (host == null) {
            host = DEFAULT_HOSTS.get(provider);
        }
        if (host != null) {
            String label = provider + " at " + host;
            if (seen.add(label)) {
                endpoints.add(label);
            }
        }
        if (configuration.get("fallbacks") instanceof List<?> fallbacks) {
            for (Object fallback : fallbacks) {
                collect(fallback, endpoints, seen);
            }
        }
    }

    private static String hostOf(String baseUrl) {
        try {
            URI uri = URI.create(baseUrl);
            String host = uri.getHost();
            if (host == null || host.isBlank()) {
                return null;
            }
            // Host and port only: credentials, path, and query from a
            // base_url never leak into an error message.
            return uri.getPort() >= 0 ? host + ":" + uri.getPort() : host;
        } catch (IllegalArgumentException error) {
            return null;
        }
    }
}
