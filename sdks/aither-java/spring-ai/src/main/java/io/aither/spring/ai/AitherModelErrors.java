package io.aither.spring.ai;

import io.aither.sdk.client.AitherClient;
import io.aither.sdk.error.AitherException;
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
        // Embedded failures carry the structured code and retryable
        // flag across the native boundary, so classification branches
        // on the code instead of parsing the message.
        if (failure instanceof AitherException typed && typed.retryable()) {
            return new TransientAiException(
                "Aither model request failed", failure);
        }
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
