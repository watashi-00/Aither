package io.aither.spring.ai;

import io.aither.sdk.client.AitherClient;
import org.springframework.ai.retry.NonTransientAiException;
import org.springframework.ai.retry.TransientAiException;

final class AitherModelErrors {
    private AitherModelErrors() {}

    static RuntimeException map(RuntimeException failure) {
        if (failure instanceof TransientAiException
            || failure instanceof NonTransientAiException) {
            return failure;
        }
        if (failure instanceof AitherClient.ServiceException serviceFailure) {
            return mapServiceStatus(serviceFailure.statusCode(), failure);
        }
        // Embedded failures carry no structured status/code across the
        // native boundary yet (the Lua error table with status/retryable is
        // stringified by the shim), so a provider HTTP 429 here is
        // classified non-transient rather than parsed from the message.
        // Only service-path failures expose a status code to classify.
        return new NonTransientAiException("Aither model request failed", failure);
    }

    static RuntimeException mapServiceStatus(int status, RuntimeException failure) {
        String message = "Aither service request failed with HTTP " + status;
        if (status == 408 || status == 429 || status == 502 || status == 503) {
            return new TransientAiException(message, failure);
        }
        return new NonTransientAiException(message, failure);
    }
}
