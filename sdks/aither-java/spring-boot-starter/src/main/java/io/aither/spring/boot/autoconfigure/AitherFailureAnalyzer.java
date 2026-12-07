package io.aither.spring.boot.autoconfigure;

import org.springframework.boot.diagnostics.AbstractFailureAnalyzer;
import org.springframework.boot.diagnostics.FailureAnalysis;

/** Provides actionable startup guidance for common Aither configuration failures. */
public final class AitherFailureAnalyzer
    extends AbstractFailureAnalyzer<AitherConfigurationException> {
    /** Creates the analyzer. */
    public AitherFailureAnalyzer() {}

    @Override
    protected FailureAnalysis analyze(
        Throwable failure,
        AitherConfigurationException cause
    ) {
        String description = cause.getMessage();
        String action = switch (cause.reason()) {
            case NATIVE_RUNTIME_UNAVAILABLE ->
                "Use aither.transport=service with aither.service.uri, or run on a supported native platform.";
            case PROVIDER_OR_MODEL_MISSING ->
                "Configure both the provider and model for the selected capability, or remove its partial configuration.";
            case SERVICE_URI_REQUIRED ->
                "Set aither.service.uri to an HTTP or HTTPS service endpoint, or select aither.transport=embedded.";
            case INSECURE_BEARER_TRANSPORT ->
                "Use HTTPS for remote service access, or use loopback HTTP without exposing the bearer token remotely.";
            case SSL_BUNDLE_REQUIRES_HTTPS ->
                "Set aither.service.uri to an HTTPS endpoint, or remove aither.service.ssl.bundle.";
            case SSL_BUNDLE_UNAVAILABLE ->
                "Configure the named Spring SSL bundle under spring.ssl.bundle.* and use it with an HTTPS service URI.";
        };
        return new FailureAnalysis(description, action, cause);
    }
}
