package io.aither.sdk.internal.runtime;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.chat.ChatUsage;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.VectorSearchResult;
import io.aither.sdk.runtime.AsyncToolResult;
import io.aither.sdk.runtime.PersistenceStatus;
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
    public static ChatStreamEvent readChatStreamEvent(Object value) {
        Map<?, ?> event = requireMap(value, "chat stream event");
        String type = requireString(event.get("type"), "chat stream event type");
        if (type.equals("delta")) {
            // Deltas may be whitespace-only (for example paragraph breaks),
            // so they must not go through the non-blank requireString check.
            String content = optionalString(event.get("content"), "chat stream delta");
            if (content == null) {
                throw new IllegalStateException("Expected a string for chat stream delta");
            }
            return new ChatStreamEvent(type, content, null);
        }
        if (type.equals("tool_call_started") || type.equals("tool_call_finished")) {
            // Tool lifecycle events pass through to the stream consumer,
            // matching the JavaScript SDK. They carry no delta content.
            return new ChatStreamEvent(type, null, null);
        }
        if (type.equals("completed")) {
            return new ChatStreamEvent(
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
    public static ChatResponse readChatResponse(Object result) {
        Map<?, ?> response = requireMap(result, "chat response");
        Map<?, ?> message = requireMap(response.get("message"), "chat message");
        String role = requireString(message.get("role"), "chat message role");
        Object content = message.get("content");
        if (content == null) {
            throw new IllegalStateException("Chat response is missing message content");
        }

        Object rawUsage = response.get("usage");
        ChatUsage usage = rawUsage == null ? null : readUsage(rawUsage);
        return new ChatResponse(
            new ChatMessage(role, content),
            requireString(response.get("model"), "chat model"),
            optionalString(response.get("finish_reason"), "finish reason"),
            usage,
            response.get("parsed")
        );
    }

    /**
     * Converts a native embedding response to its public SDK representation.
     *
     * @param result native embedding value
     * @return converted SDK embedding
     */
    public static Embedding readEmbedding(Object result) {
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
        return new Embedding(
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
    public static List<Embedding> readEmbeddings(Object result) {
        if (!(result instanceof List<?> values)) {
            throw new IllegalStateException("Embedding batch response must be a list");
        }

        List<Embedding> embeddings = new ArrayList<>(values.size());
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
    public static List<VectorSearchResult> readVectorSearchResults(
        Object result
    ) {
        if (!(result instanceof List<?> values)) {
            throw new IllegalStateException("VectorStore search response must be a list");
        }

        List<VectorSearchResult> results = new ArrayList<>(values.size());
        for (Object value : values) {
            Map<?, ?> entry = requireMap(value, "VectorStore search result");
            Document document = readDocument(entry.get("document"));
            Object rawScore = entry.get("score");
            if (!(rawScore instanceof Number number) || !Double.isFinite(number.doubleValue())) {
                throw new IllegalStateException("VectorStore search score must be finite");
            }
            results.add(new VectorSearchResult(document, number.doubleValue()));
        }
        return List.copyOf(results);
    }

    /** Converts persistence status maps returned by the Lua Runtime. */
    public static Map<String, PersistenceStatus> readPersistenceStatuses(Object value) {
        Map<?, ?> rawStatuses = requireMap(value, "persistence statuses");
        Map<String, PersistenceStatus> statuses = new java.util.LinkedHashMap<>();
        for (Map.Entry<?, ?> entry : rawStatuses.entrySet()) {
            String capability = requireString(entry.getKey(), "persistence capability");
            Map<?, ?> status = requireMap(entry.getValue(), "persistence status");
            statuses.put(
                capability,
                new PersistenceStatus(
                    requireNonNegativeLong(status.get("pending"), "pending count"),
                    requireNonNegativeLong(status.get("failed"), "failed count"),
                    optionalLong(
                        status.get("oldest_pending_sequence"),
                        "oldest pending sequence"
                    ),
                    requireNonNegativeLong(status.get("bytes"), "persistence byte size"),
                    optionalLong(status.get("max_bytes"), "maximum persistence bytes")
                )
            );
        }
        return Map.copyOf(statuses);
    }

    /** Converts retry result maps while validating their public string-keyed shape. */
    public static Map<String, Map<String, Object>> readPersistenceRetryResults(
        Object value
    ) {
        Map<?, ?> rawResults = requireMap(value, "persistence retry results");
        Map<String, Map<String, Object>> results = new java.util.LinkedHashMap<>();
        for (Map.Entry<?, ?> entry : rawResults.entrySet()) {
            String capability = requireString(entry.getKey(), "persistence capability");
            Map<?, ?> rawResult = requireMap(entry.getValue(), "persistence retry result");
            Map<String, Object> fields = new java.util.LinkedHashMap<>();
            for (Map.Entry<?, ?> field : rawResult.entrySet()) {
                fields.put(
                    requireString(field.getKey(), "persistence retry result field"),
                    field.getValue()
                );
            }
            results.put(capability, Map.copyOf(fields));
        }
        return Map.copyOf(results);
    }

    /**
     * Converts native async tool results to their public SDK representation.
     *
     * @param value native poll_async_tools result (a list of completion maps)
     * @return immutable list of async tool results
     */
    public static List<AsyncToolResult> readAsyncToolResults(Object value) {
        Map<?, ?> raw = requireMap(value, "async tool results");
        Object completionsRaw = raw.get("completions");
        List<?> completions;
        if (completionsRaw == null || !(completionsRaw instanceof List<?>)) {
            completions = List.of();
        } else {
            completions = (List<?>) completionsRaw;
        }
        List<AsyncToolResult> results = new ArrayList<>(completions.size());
        for (Object item : completions) {
            Map<?, ?> rawItem = requireMap(item, "async tool result");
            long id = requirePositiveLong(rawItem.get("id"), "async tool result id");
            String name = optionalString(rawItem.get("name"), "async tool result name");
            String capability = optionalString(rawItem.get("capability"), "async tool result capability");
            AsyncToolResult.AsyncToolState state = requireAsyncToolState(rawItem.get("state"));
            Object result = rawItem.get("result");
            results.add(new AsyncToolResult(id, name, capability, state, result));
        }
        return List.copyOf(results);
    }

    private static AsyncToolResult.AsyncToolState requireAsyncToolState(Object value) {
        if (!(value instanceof String state)) {
            throw new IllegalStateException("Async tool result state must be a string");
        }
        return switch (state) {
            case "SUCCEEDED" -> AsyncToolResult.AsyncToolState.SUCCEEDED;
            case "FAILED" -> AsyncToolResult.AsyncToolState.FAILED;
            case "TIMED_OUT" -> AsyncToolResult.AsyncToolState.TIMED_OUT;
            case "CANCELLED" -> AsyncToolResult.AsyncToolState.CANCELLED;
            default -> throw new IllegalStateException(
                "Unsupported async tool result state: " + state
            );
        };
    }

    /**
     * Validates and converts a boolean returned by the native Runtime.
     *
     * @param value native value
     * @param description field description for validation errors
     * @return validated boolean
     */
    public static boolean requireBoolean(Object value, String description) {
        if (value instanceof Boolean booleanValue) {
            return booleanValue;
        }
        throw new IllegalStateException("Expected a boolean for " + description);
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

    private static Document readDocument(Object value) {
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
        return new Document(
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

    private static List<?> requireList(Object value, String description) {
        if (value instanceof List<?> list) {
            return list;
        }
        throw new IllegalStateException("Expected a list for " + description);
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

    private static ChatUsage readUsage(Object value) {
        Map<?, ?> usage = requireMap(value, "chat usage");
        return new ChatUsage(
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
