package io.aither.spring.boot.autoconfigure;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;

final class AitherConfigurationException extends AitherException {
    enum Reason {
        NATIVE_RUNTIME_UNAVAILABLE,
        PROVIDER_OR_MODEL_MISSING,
        SERVICE_URI_REQUIRED,
        INSECURE_BEARER_TRANSPORT,
        SSL_BUNDLE_REQUIRES_HTTPS,
        SSL_BUNDLE_UNAVAILABLE
    }

    private final Reason reason;

    private AitherConfigurationException(
        Reason reason,
        String message,
        Throwable cause
    ) {
        super(AitherErrorCode.INVALID_CONFIGURATION, message, cause);
        this.reason = reason;
    }

    static AitherConfigurationException nativeRuntimeUnavailable(
        String message,
        LinkageError cause
    ) {
        return new AitherConfigurationException(
            Reason.NATIVE_RUNTIME_UNAVAILABLE,
            message,
            cause
        );
    }

    static AitherConfigurationException providerOrModelMissing(String message) {
        return new AitherConfigurationException(
            Reason.PROVIDER_OR_MODEL_MISSING,
            message,
            null
        );
    }

    static AitherConfigurationException serviceUriRequired() {
        return new AitherConfigurationException(
            Reason.SERVICE_URI_REQUIRED,
            "aither.service.uri is required when aither.transport=service",
            null
        );
    }

    static AitherConfigurationException insecureBearerTransport(Throwable cause) {
        return new AitherConfigurationException(
            Reason.INSECURE_BEARER_TRANSPORT,
            "Bearer tokens may only be sent over HTTPS or loopback HTTP",
            cause
        );
    }

    static AitherConfigurationException sslBundleUnavailable(Throwable cause) {
        return new AitherConfigurationException(
            Reason.SSL_BUNDLE_UNAVAILABLE,
            "The Spring SSL bundle configured by aither.service.ssl.bundle is unavailable",
            cause
        );
    }

    static AitherConfigurationException sslBundleRequiresHttps() {
        return new AitherConfigurationException(
            Reason.SSL_BUNDLE_REQUIRES_HTTPS,
            "aither.service.ssl.bundle requires an HTTPS aither.service.uri",
            null
        );
    }

    Reason reason() {
        return reason;
    }
}
