package io.aither.sdk.internal.runtime;

import io.aither.sdk.AitherRuntime;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/** Internal conversions between native Runtime values and SDK result types. */
public final class RuntimeValueMapper {
    private RuntimeValueMapper() {}

    /**
     * Converts a native chat stream event to its public SDK representation.
     *
     * @param value native event value
     * @return converted SDK event
     */
    public static AitherRuntime.ChatStreamEvent readChatStreamEvent(Object value) {
        Map<?, ?> event = requireMap(value, "chat stream event");
        String type = requireString(event.get("type"), "chat stream event type");
        if (type.equals("delta")) {
            return new AitherRuntime.ChatStreamEvent(
                type,
                requireString(event.get("content"), "chat stream delta"),
                null
            );
        }
        if (type.equals("completed")) {
            return new AitherRuntime.ChatStreamEvent(
                type,
                null,
                readChatResponse(event.get("response"))
            );
        }
        throw new IllegalStateException("Unsupported chat stream event type: " + type);
    }

    /**
     * Converts a native chat response to its public SDK representation.
     *
     * @param result native response value
     * @return converted SDK response
     */
    public static AitherRuntime.ChatResponse readChatResponse(Object result) {
        Map<?, ?> response = requireMap(result, "chat response");
        Map<?, ?> message = requireMap(response.get("message"), "chat message");
        String role = requireString(message.get("role"), "chat message role");
        Object content = message.get("content");
        if (content == null) {
            throw new IllegalStateException("Chat response is missing message content");
        }

        Object rawUsage = response.get("usage");
        AitherRuntime.ChatUsage usage = rawUsage == null ? null : readUsage(rawUsage);
        return new AitherRuntime.ChatResponse(
            new AitherRuntime.ChatMessage(role, content),
            requireString(response.get("model"), "chat model"),
            optionalString(response.get("finish_reason"), "finish reason"),
            usage
        );
    }

    /**
     * Converts a native embedding response to its public SDK representation.
     *
     * @param result native embedding value
     * @return converted SDK embedding
     */
    public static AitherRuntime.Embedding readEmbedding(Object result) {
        Map<?, ?> response = requireMap(result, "embedding response");
        Object rawVector = response.get("vector");
        if (!(rawVector instanceof List<?> values)) {
            throw new IllegalStateException("Embedding response is missing its vector");
        }

        List<Double> vector = new ArrayList<>(values.size());
        for (Object value : values) {
            if (!(value instanceof Number number)) {
                throw new IllegalStateException("Embedding vector contains a non-number value");
            }
            vector.add(number.doubleValue());
        }
        return new AitherRuntime.Embedding(
            requireString(response.get("model"), "embedding model"),
            vector
        );
    }

    /**
     * Converts a native embedding batch to its public SDK representation.
     *
     * @param result native embedding batch value
     * @return converted embeddings in provider order
     */
    public static List<AitherRuntime.Embedding> readEmbeddings(Object result) {
        if (!(result instanceof List<?> values)) {
            throw new IllegalStateException("Embedding batch response must be a list");
        }

        List<AitherRuntime.Embedding> embeddings = new ArrayList<>(values.size());
        for (Object value : values) {
            embeddings.add(readEmbedding(value));
        }
        return List.copyOf(embeddings);
    }

    /**
     * Converts a native VectorStore search response to its public SDK representation.
     *
     * @param result native ordered search results
     * @return immutable search results in adapter order
     */
    public static List<AitherRuntime.VectorSearchResult> readVectorSearchResults(
        Object result
    ) {
        if (!(result instanceof List<?> values)) {
            throw new IllegalStateException("VectorStore search response must be a list");
        }

        List<AitherRuntime.VectorSearchResult> results = new ArrayList<>(values.size());
        for (Object value : values) {
            Map<?, ?> entry = requireMap(value, "VectorStore search result");
            AitherRuntime.Document document = readDocument(entry.get("document"));
            Object rawScore = entry.get("score");
            if (!(rawScore instanceof Number number) || !Double.isFinite(number.doubleValue())) {
                throw new IllegalStateException("VectorStore search score must be finite");
            }
            results.add(new AitherRuntime.VectorSearchResult(document, number.doubleValue()));
        }
        return List.copyOf(results);
    }

    /**
     * Validates and converts a positive integer returned by the native Runtime.
     *
     * @param value native value
     * @param description field description for validation errors
     * @return validated positive integer
     */
    public static long requirePositiveLong(Object value, String description) {
        if (value instanceof Number number) {
            double numericValue = number.doubleValue();
            if (Double.isFinite(numericValue)
                && numericValue > 0
                && numericValue <= Long.MAX_VALUE
                && numericValue == Math.rint(numericValue)) {
                return (long)numericValue;
            }
        }
        throw new IllegalStateException("Expected a positive integer for " + description);
    }

    /**
     * Validates and converts a non-negative integer returned by the native Runtime.
     *
     * @param value native value
     * @param description field description for validation errors
     * @return validated non-negative integer
     */
    public static long requireNonNegativeLong(Object value, String description) {
        if (value instanceof Number number) {
            double numericValue = number.doubleValue();
            if (Double.isFinite(numericValue)
                && numericValue >= 0
                && numericValue <= Long.MAX_VALUE
                && numericValue == Math.rint(numericValue)) {
                return (long)numericValue;
            }
        }
        throw new IllegalStateException("Expected a non-negative integer for " + description);
    }

    private static AitherRuntime.Document readDocument(Object value) {
        Map<?, ?> document = requireMap(value, "document");
        Object rawMetadata = document.get("metadata");
        Map<String, Object> metadata = null;
        if (rawMetadata != null) {
            Map<?, ?> values = requireMap(rawMetadata, "document metadata");
            metadata = new java.util.LinkedHashMap<>();
            for (Map.Entry<?, ?> entry : values.entrySet()) {
                if (!(entry.getKey() instanceof String key)) {
                    throw new IllegalStateException(
                        "Document metadata keys must be strings"
                    );
                }
                metadata.put(key, entry.getValue());
            }
        }
        return new AitherRuntime.Document(
            requireString(document.get("id"), "document id"),
            requireString(document.get("text"), "document text"),
            metadata
        );
    }

    private static Map<?, ?> requireMap(Object value, String description) {
        if (value instanceof Map<?, ?> map) {
            return map;
        }
        throw new IllegalStateException("Expected a map for " + description);
    }

    private static String requireString(Object value, String description) {
        if (value instanceof String string && !string.isBlank()) {
            return string;
        }
        throw new IllegalStateException("Expected a non-empty string for " + description);
    }

    private static String optionalString(Object value, String description) {
        if (value == null) {
            return null;
        }
        if (value instanceof String string) {
            return string;
        }
        throw new IllegalStateException("Expected a string for " + description);
    }

    private static AitherRuntime.ChatUsage readUsage(Object value) {
        Map<?, ?> usage = requireMap(value, "chat usage");
        return new AitherRuntime.ChatUsage(
            optionalLong(usage.get("prompt_tokens"), "prompt token count"),
            optionalLong(usage.get("completion_tokens"), "completion token count"),
            optionalLong(usage.get("total_tokens"), "total token count")
        );
    }

    private static Long optionalLong(Object value, String description) {
        if (value == null) {
            return null;
        }
        if (value instanceof Number number) {
            double numericValue = number.doubleValue();
            if (Double.isFinite(numericValue)
                && numericValue >= 0
                && numericValue <= Long.MAX_VALUE
                && numericValue == Math.rint(numericValue)) {
                return (long)numericValue;
            }
        }
        throw new IllegalStateException("Expected a non-negative integer for " + description);
    }
}
