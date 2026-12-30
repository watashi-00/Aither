package io.aither.sdk.internal.runtime;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.chat.ChatUsage;
import io.aither.sdk.embedding.Embedding;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.EmbeddingIndexStatus;
import io.aither.sdk.retrieval.PruneTombstonesResult;
import io.aither.sdk.retrieval.ReindexEmbeddingsResult;
import io.aither.sdk.retrieval.VectorSearchResult;
import io.aither.sdk.runtime.AgentApprovalRequest;
import io.aither.sdk.runtime.AgentEvent;
import io.aither.sdk.runtime.AgentRunError;
import io.aither.sdk.runtime.AgentRunResult;
import io.aither.sdk.runtime.AgentStopReason;
import io.aither.sdk.runtime.AsyncToolResult;
import io.aither.sdk.runtime.ObservabilityEvent;
import io.aither.sdk.runtime.ObservabilityEventBatch;
import io.aither.sdk.runtime.PersistenceRetryResult;
import io.aither.sdk.runtime.PersistenceStatus;
import java.util.ArrayList;
import java.util.LinkedHashMap;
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
        if (type.equals("delta") || type.equals("reasoning_delta")) {
            // Deltas may be whitespace-only (for example paragraph breaks),
            // so they must not go through the non-blank requireString check.
            String content = optionalString(event.get("content"), "chat stream delta");
            if (content == null) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a string for chat stream delta");
            }
            return new ChatStreamEvent(
                ChatStreamEvent.Type.fromWireName(type), content, null);
        }
        if (type.equals("tool_call_started") || type.equals("tool_call_finished")) {
            // Tool lifecycle events pass through to the stream consumer,
            // matching the JavaScript SDK. They carry no delta content.
            return new ChatStreamEvent(
                ChatStreamEvent.Type.fromWireName(type), null, null);
        }
        if (type.equals("completed")) {
            return new ChatStreamEvent(
                ChatStreamEvent.Type.COMPLETED,
                null,
                readChatResponse(event.get("response"))
            );
        }
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Unsupported chat stream event type: " + type);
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
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Chat response is missing message content");
        }

        Object rawUsage = response.get("usage");
        ChatUsage usage = rawUsage == null ? null : readUsage(rawUsage);
        return new ChatResponse(
            new ChatMessage(readRole(role), content),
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
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Embedding response is missing its vector");
        }

        List<Double> vector = new ArrayList<>(values.size());
        for (Object value : values) {
            if (!(value instanceof Number number)) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Embedding vector contains a non-number value");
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
        List<?> values = requireList(result, "embedding batch response");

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
        List<?> values = requireList(result, "VectorStore search response");

        List<VectorSearchResult> results = new ArrayList<>(values.size());
        for (Object value : values) {
            Map<?, ?> entry = requireMap(value, "VectorStore search result");
            Document document = readDocument(entry.get("document"));
            Object rawScore = entry.get("score");
            if (!(rawScore instanceof Number number) || !Double.isFinite(number.doubleValue())) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, "VectorStore search score must be finite");
            }
            results.add(new VectorSearchResult(document, number.doubleValue()));
        }
        return List.copyOf(results);
    }

    /** Converts an embedding index status returned by the Lua Runtime. */
    public static EmbeddingIndexStatus readEmbeddingIndexStatus(Object value) {
        Map<?, ?> status = requireMap(value, "embedding index status");
        List<EmbeddingIndexStatus.StaleModel> staleModels = new ArrayList<>();
        for (Object entry : requireList(
                status.get("stale_models"), "stale embedding models")) {
            Map<?, ?> staleModel = requireMap(entry, "stale embedding model");
            staleModels.add(new EmbeddingIndexStatus.StaleModel(
                requireString(staleModel.get("model"), "stale embedding model"),
                requirePositiveInt(
                    staleModel.get("dimensions"), "stale embedding dimensions"),
                requirePositiveLong(staleModel.get("count"), "stale entry count")
            ));
        }
        Long storeDimensions = optionalLong(
            status.get("store_dimensions"), "store dimensions");
        if (!(status.get("target_accepts_dimensions") instanceof Boolean accepts)) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Expected a boolean for target_accepts_dimensions"
            );
        }
        return new EmbeddingIndexStatus(
            requireString(status.get("model"), "embedding model"),
            requirePositiveInt(status.get("dimensions"), "embedding dimensions"),
            requireNonNegativeLong(status.get("total"), "total entry count"),
            requireNonNegativeLong(status.get("matching"), "matching entry count"),
            requireNonNegativeLong(status.get("stale"), "stale entry count"),
            requireNonNegativeLong(status.get("tombstones"), "tombstone count"),
            staleModels,
            storeDimensions == null ? null
                : requirePositiveInt(storeDimensions, "store dimensions"),
            accepts
        );
    }

    /** Converts a tombstone prune result returned by the Lua Runtime. */
    public static PruneTombstonesResult readPruneTombstonesResult(
        Object value
    ) {
        Map<?, ?> result = requireMap(value, "prune tombstones result");
        return new PruneTombstonesResult(
            requireNonNegativeLong(result.get("pruned"), "pruned count"),
            requireNonNegativeLong(
                result.get("backfilled"), "backfilled count")
        );
    }

    /** Converts a reindex result returned by the Lua Runtime. */
    public static ReindexEmbeddingsResult readReindexEmbeddingsResult(Object value) {
        Map<?, ?> result = requireMap(value, "reindex embeddings result");
        return new ReindexEmbeddingsResult(
            requireString(result.get("model"), "embedding model"),
            requirePositiveInt(result.get("dimensions"), "embedding dimensions"),
            requireNonNegativeLong(result.get("scanned"), "scanned entry count"),
            requireNonNegativeLong(result.get("reindexed"), "reindexed entry count"),
            requireNonNegativeLong(
                result.get("skipped_matching"), "skipped matching entry count"),
            requireNonNegativeLong(
                result.get("skipped_tombstoned"),
                "skipped tombstoned entry count"),
            requireNonNegativeLong(result.get("deleted_stale"), "deleted stale count")
        );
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
                    optionalString(status.get("last_error"), "persistence last error"),
                    requireNonNegativeLong(status.get("bytes"), "persistence byte size"),
                    optionalLong(status.get("max_bytes"), "maximum persistence bytes")
                )
            );
        }
        return Map.copyOf(statuses);
    }

    /** Converts persistence retry results returned by the Lua Runtime. */
    public static Map<String, PersistenceRetryResult> readPersistenceRetryResults(
        Object value
    ) {
        Map<?, ?> rawResults = requireMap(value, "persistence retry results");
        Map<String, PersistenceRetryResult> results = new java.util.LinkedHashMap<>();
        for (Map.Entry<?, ?> entry : rawResults.entrySet()) {
            String capability = requireString(entry.getKey(), "persistence capability");
            Map<?, ?> result = requireMap(entry.getValue(), "persistence retry result");
            results.put(
                capability,
                new PersistenceRetryResult(
                    requireNonNegativeLong(result.get("attempted"), "attempted count"),
                    requireNonNegativeLong(result.get("delivered"), "delivered count"),
                    requireNonNegativeLong(result.get("remaining"), "remaining count"),
                    optionalString(result.get("last_error"), "persistence last error")
                )
            );
        }
        return Map.copyOf(results);
    }

    /**
     * Converts a native agent stream event to its public SDK representation.
     *
     * @param value native event value
     * @return converted SDK event
     */
    public static AgentEvent readAgentStreamEvent(Object value) {
        Map<?, ?> event = requireMap(value, "agent stream event");
        String type = requireString(event.get("type"), "agent stream event type");
        int step = (int) requireNonNegativeLong(
            event.get("step"), "agent stream event step");
        return switch (type) {
            case "step_started" -> new AgentEvent(
                AgentEvent.Type.fromWireName(type), step, null, null, 0, null, null, null, null, null,
                null, null, null);
            case "step_completed" -> new AgentEvent(
                AgentEvent.Type.fromWireName(type), step, null, null, 0, null, null, null,
                (int) requireNonNegativeLong(
                    event.get("tool_calls"), "agent step tool calls"),
                optionalString(event.get("finish_reason"), "finish reason"),
                null, null, null);
            case "tool_call_started" -> new AgentEvent(
                AgentEvent.Type.fromWireName(type), step,
                requireString(event.get("id"), "tool call id"),
                requireString(event.get("name"), "tool name"),
                (int) requirePositiveLong(event.get("attempt"), "tool attempt"),
                null, null, null, null, null, null, null, null);
            case "tool_call_finished" -> new AgentEvent(
                AgentEvent.Type.fromWireName(type), step,
                requireString(event.get("id"), "tool call id"),
                requireString(event.get("name"), "tool name"),
                (int) requirePositiveLong(event.get("attempt"), "tool attempt"),
                requireBoolean(event.get("ok"), "tool call outcome"),
                requireNonNegativeLong(
                    event.get("duration_ms"), "tool call duration"),
                readErrorCode(event.get("error_code")),
                null, null, null, null, null);
            case "approval_requested" -> new AgentEvent(
                AgentEvent.Type.fromWireName(type), step, null, null, 0, null, null, null, null, null,
                readApprovalRequests(event.get("approvals"), step),
                null, null);
            case "completed" -> new AgentEvent(
                AgentEvent.Type.fromWireName(type), step, null, null, 0, null, null, null, null, null,
                null,
                readChatResponse(event.get("response")),
                readAgentRunResult(event.get("result")));
            case "stopped" -> new AgentEvent(
                AgentEvent.Type.fromWireName(type), step, null, null, 0, null, null, null, null, null,
                null, null, readAgentRunResult(event.get("result")));
            default -> throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Unsupported agent stream event type: " + type);
        };
    }

    /**
     * Converts a native agent run result to its public SDK representation.
     *
     * @param value native result value
     * @return converted SDK result
     */
    public static AgentRunResult readAgentRunResult(Object value) {
        Map<?, ?> result = requireMap(value, "agent run result");
        Object rawError = result.get("error");
        AgentRunError error = null;
        if (rawError != null) {
            Map<?, ?> fields = requireMap(rawError, "agent run error");
            error = new AgentRunError(
                requireString(fields.get("code"), "agent error code"),
                optionalString(fields.get("message"), "agent error message"),
                optionalString(fields.get("tool"), "agent error tool"),
                optionalString(fields.get("call_id"), "agent error call id"));
        }
        Object rawUsage = result.get("usage");
        return new AgentRunResult(
            AgentStopReason.fromWireName(
                requireString(result.get("stop_reason"), "agent stop reason")),
            (int) requireNonNegativeLong(result.get("steps"), "agent steps"),
            (int) requireNonNegativeLong(
                result.get("tool_calls"), "agent tool calls"),
            result.get("response") == null
                ? null : readChatResponse(result.get("response")),
            result.get("last_response") == null
                ? null : readChatResponse(result.get("last_response")),
            readMessageMaps(result.get("tool_messages")),
            readMessageMaps(result.get("messages")),
            rawUsage == null ? null : readUsage(rawUsage),
            error);
    }

    private static List<AgentApprovalRequest> readApprovalRequests(
            Object value, int step) {
        List<AgentApprovalRequest> requests = new ArrayList<>();
        for (Object item : requireList(value, "tool approvals")) {
            Map<?, ?> approval = requireMap(item, "tool approval");
            requests.add(new AgentApprovalRequest(
                requireString(approval.get("id"), "approval call id"),
                requireString(approval.get("name"), "approval tool name"),
                readStringMap(approval.get("arguments"), "approval arguments"),
                step,
                requirePositiveLong(
                    approval.get("timeout_ms"), "approval timeout")));
        }
        return List.copyOf(requests);
    }

    private static List<Map<String, Object>> readMessageMaps(Object value) {
        if (value == null
            || (value instanceof Map<?, ?> map && map.isEmpty())) {
            // An empty Lua table crosses the boundary as an empty map.
            return List.of();
        }
        List<Map<String, Object>> messages = new ArrayList<>();
        for (Object item : requireList(value, "agent messages")) {
            messages.add(readStringMap(item, "agent message"));
        }
        return List.copyOf(messages);
    }

    private static Map<String, Object> readStringMap(
            Object value, String description) {
        Map<?, ?> raw = requireMap(value, description);
        Map<String, Object> result = new java.util.LinkedHashMap<>();
        for (Map.Entry<?, ?> entry : raw.entrySet()) {
            if (!(entry.getKey() instanceof String key)) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    description + " keys must be strings");
            }
            result.put(key, entry.getValue());
        }
        return Map.copyOf(result);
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
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Async tool result state must be a string");
        }
        return switch (state) {
            case "SUCCEEDED" -> AsyncToolResult.AsyncToolState.SUCCEEDED;
            case "FAILED" -> AsyncToolResult.AsyncToolState.FAILED;
            case "TIMED_OUT" -> AsyncToolResult.AsyncToolState.TIMED_OUT;
            case "CANCELLED" -> AsyncToolResult.AsyncToolState.CANCELLED;
            default -> throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Unsupported async tool result state: " + state
            );
        };
    }

    /**
     * Converts a native observability event batch to its public SDK
     * representation. Unknown fields are ignored so newer Runtime events
     * never break older SDKs.
     *
     * @param value native poll_observability_events result
     * @return converted event batch
     */
    public static ObservabilityEventBatch readObservabilityEvents(Object value) {
        Map<?, ?> raw = requireMap(value, "observability events");
        Object eventsRaw = raw.get("events");
        List<ObservabilityEvent> events = new ArrayList<>();
        if (eventsRaw instanceof List<?> list) {
            for (Object item : list) {
                events.add(readObservabilityEvent(
                    requireMap(item, "observability event")));
            }
        }
        long dropped = raw.get("dropped") == null ? 0
            : requireNonNegativeLong(raw.get("dropped"), "dropped events");
        return new ObservabilityEventBatch(events, dropped);
    }

    private static ObservabilityEvent readObservabilityEvent(Map<?, ?> event) {
        ObservabilityEvent.Usage usage = null;
        if (event.get("usage") instanceof Map<?, ?> rawUsage) {
            usage = new ObservabilityEvent.Usage(
                optionalLong(rawUsage.get("prompt_tokens"), "prompt tokens"),
                optionalLong(rawUsage.get("completion_tokens"),
                    "completion tokens"),
                optionalLong(rawUsage.get("total_tokens"), "total tokens"));
        }
        ObservabilityEvent.Cost cost = null;
        if (event.get("cost") instanceof Map<?, ?> rawCost
            && rawCost.get("amount") instanceof Number amount) {
            cost = new ObservabilityEvent.Cost(
                amount.doubleValue(),
                optionalString(rawCost.get("currency"), "cost currency"));
        }
        Map<String, Object> payload = null;
        if (event.get("payload") instanceof Map<?, ?> rawPayload) {
            payload = new LinkedHashMap<>();
            for (Map.Entry<?, ?> entry : rawPayload.entrySet()) {
                if (entry.getKey() instanceof String key) {
                    payload.put(key, entry.getValue());
                }
            }
            payload = Map.copyOf(payload);
        }
        Double durationMs = event.get("duration_ms") instanceof Number number
            ? number.doubleValue() : null;
        return new ObservabilityEvent(
            optionalString(event.get("type"), "event type"),
            optionalString(event.get("operation"), "event operation"),
            optionalString(event.get("id"), "event id"),
            optionalLong(event.get("sequence"), "event sequence"),
            optionalLong(event.get("timestamp"), "event timestamp"),
            optionalString(event.get("trace_id"), "event trace id"),
            optionalString(event.get("span_id"), "event span id"),
            optionalString(event.get("parent_span_id"), "event parent span id"),
            optionalLong(event.get("aitheron_id"), "event aitheron id"),
            optionalLong(event.get("step"), "event step"),
            optionalString(event.get("provider"), "event provider"),
            optionalString(event.get("model"), "event model"),
            optionalString(event.get("tool_name"), "event tool name"),
            durationMs,
            readOutcome(event.get("outcome")),
            readErrorCode(event.get("error_code")),
            optionalLong(event.get("attempt"), "event attempt"),
            optionalString(event.get("finish_reason"), "event finish reason"),
            readStopReason(event.get("stop_reason")),
            optionalLong(event.get("steps"), "event steps"),
            optionalLong(event.get("tool_calls"), "event tool calls"),
            optionalLong(event.get("input_count"), "event input count"),
            optionalLong(event.get("result_count"), "event result count"),
            optionalLong(event.get("document_count"), "event document count"),
            optionalLong(event.get("dimensions"), "event dimensions"),
            usage,
            cost,
            payload);
    }


    private static ChatMessage.Role readRole(String role) {
        try {
            return ChatMessage.Role.fromWireName(role);
        } catch (IllegalArgumentException unknown) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE,
                "Unsupported chat message role: " + role,
                unknown);
        }
    }

    private static AitherErrorCode readErrorCode(Object value) {
        String rawCode = optionalString(value, "error code");
        return rawCode == null
            ? null : AitherErrorCode.fromWireName(rawCode);
    }

    private static ObservabilityEvent.Outcome readOutcome(Object value) {
        String outcome = optionalString(value, "event outcome");
        return outcome == null
            ? null : ObservabilityEvent.Outcome.fromWireName(outcome);
    }

    private static AgentStopReason readStopReason(Object value) {
        String stopReason = optionalString(value, "event stop reason");
        return stopReason == null
            ? null : AgentStopReason.fromWireName(stopReason);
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
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a boolean for " + description);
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
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a positive integer for " + description);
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
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a non-negative integer for " + description);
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
                    throw new AitherException(
                        AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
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
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a map for " + description);
    }

    private static List<?> requireList(Object value, String description) {
        if (value instanceof List<?> list) {
            return list;
        }
        // An empty Lua table crosses the native boundary as an empty map,
        // so an empty result list arrives here as Map.of().
        if (value instanceof Map<?, ?> map && map.isEmpty()) {
            return List.of();
        }
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a list for " + description);
    }

    private static String requireString(Object value, String description) {
        if (value instanceof String string && !string.isBlank()) {
            return string;
        }
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a non-empty string for " + description);
    }

    private static String optionalString(Object value, String description) {
        if (value == null) {
            return null;
        }
        if (value instanceof String string) {
            return string;
        }
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a string for " + description);
    }

    private static ChatUsage readUsage(Object value) {
        Map<?, ?> usage = requireMap(value, "chat usage");
        return new ChatUsage(
            optionalLong(usage.get("prompt_tokens"), "prompt token count"),
            optionalLong(usage.get("completion_tokens"), "completion token count"),
            optionalLong(usage.get("total_tokens"), "total token count")
        );
    }

    // Dimensions cross into int-typed records; a long outside the int
    // range must fail instead of truncating into a plausible value.
    private static int requirePositiveInt(Object value, String description) {
        long number = requirePositiveLong(value, description);
        if (number > Integer.MAX_VALUE) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Expected " + description + " no greater than "
                    + Integer.MAX_VALUE + " but got " + number
            );
        }
        return (int) number;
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
        throw new AitherException(
            AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Expected a non-negative integer for " + description);
    }
}
