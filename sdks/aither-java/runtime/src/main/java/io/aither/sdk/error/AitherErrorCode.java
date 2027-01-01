package io.aither.sdk.error;

import java.util.Map;
import org.jspecify.annotations.Nullable;

/**
 * Closed registry of stable error codes crossing the Java SDK public
 * boundary. Every {@link AitherException} carries one of these codes;
 * hosts branch on {@link #category()} and {@link #retryable()} and log
 * {@link #wireName()} instead of matching message text.
 *
 * <p>The wire name is the string the Lua Runtime, the standalone
 * service, and the other SDKs use for the same failure, so a code means
 * the same thing on every surface. Wire names never change in 1.x.
 * A wire name this SDK version does not know resolves to
 * {@link #UNKNOWN} through {@link #fromWireName(String)} and the
 * original string stays available as
 * {@link AitherException#rawCode()}, so a newer Runtime degrades to a
 * documented category instead of a secondary failure.</p>
 *
 * <p>Some Runtime error kinds predate this registry
 * ({@code transport}, {@code upstream_http}, {@code provider},
 * {@code runtime_error}, {@code vector_store},
 * {@code invalid_arguments}). They resolve to the canonical code for
 * the same failure, with the original kind preserved as the raw code.</p>
 */
public enum AitherErrorCode {
    /** Caller argument rejected by validation. */
    INVALID_INPUT("invalid_input", AitherErrorCategory.INVALID_INPUT, false),
    /** Agent run options rejected by validation. */
    INVALID_AGENT_OPTIONS(
        "invalid_agent_options", AitherErrorCategory.INVALID_INPUT, false),
    /** Chat content the provider or Runtime does not support. */
    UNSUPPORTED_CONTENT(
        "unsupported_content", AitherErrorCategory.INVALID_INPUT, false),
    /** Chat content that is malformed for its declared type. */
    INVALID_CONTENT("invalid_content", AitherErrorCategory.INVALID_INPUT, false),
    /** Structured output that does not match the requested schema. */
    INVALID_STRUCTURED_OUTPUT(
        "invalid_structured_output", AitherErrorCategory.INVALID_INPUT, false),
    /** Host configuration is missing or inconsistent. */
    INVALID_CONFIGURATION(
        "invalid_configuration", AitherErrorCategory.CONFIGURATION, false),
    /** A provider factory entry is not a valid provider definition. */
    PROVIDER_FACTORY_INVALID_ENTRY(
        "provider_factory_invalid_entry",
        AitherErrorCategory.CONFIGURATION, false),
    /** A registry entry duplicates an existing registration. */
    REGISTRY_DUPLICATE(
        "registry_duplicate", AitherErrorCategory.CONFIGURATION, false),
    /** A frozen registry rejected a late registration. */
    REGISTRY_FROZEN(
        "registry_frozen", AitherErrorCategory.CONFIGURATION, false),
    /** A registry entry is malformed. */
    REGISTRY_INVALID_ENTRY(
        "registry_invalid_entry", AitherErrorCategory.CONFIGURATION, false),
    /** A registry name is malformed. */
    REGISTRY_INVALID_NAME(
        "registry_invalid_name", AitherErrorCategory.CONFIGURATION, false),
    /** A registry lookup named an entry that is not registered. */
    REGISTRY_UNKNOWN(
        "registry_unknown", AitherErrorCategory.CONFIGURATION, false),
    /** The Runtime has not been started yet. */
    RUNTIME_NOT_STARTED(
        "runtime_not_started", AitherErrorCategory.LIFECYCLE, false),
    /** The Runtime or client has already been closed. */
    RUNTIME_CLOSED("runtime_closed", AitherErrorCategory.LIFECYCLE, false),
    /** The Runtime was started more than once. */
    RUNTIME_ALREADY_STARTED(
        "runtime_already_started", AitherErrorCategory.LIFECYCLE, false),
    /** The Runtime is busy with work that excludes this operation. */
    BUSY("busy", AitherErrorCategory.LIFECYCLE, true),
    /** The provider endpoint could not be reached. */
    PROVIDER_CONNECTION_FAILED(
        "provider_connection_failed",
        AitherErrorCategory.PROVIDER_CONNECTION, true),
    /** The provider rejected the configured credentials. */
    PROVIDER_AUTH_FAILED(
        "provider_auth_failed", AitherErrorCategory.PROVIDER_AUTH, false),
    /** The provider rate limited the request. */
    RATE_LIMITED("rate_limited", AitherErrorCategory.PROVIDER_RATE_LIMIT, true),
    /** The provider failed the request. */
    PROVIDER_ERROR("provider_error", AitherErrorCategory.PROVIDER, true),
    /** The provider is temporarily unavailable. */
    PROVIDER_UNAVAILABLE(
        "provider_unavailable", AitherErrorCategory.PROVIDER, true),
    /** An upstream dependency of the provider or service failed. */
    UPSTREAM_ERROR("upstream_error", AitherErrorCategory.PROVIDER, true),
    /** The provider circuit breaker is open. */
    CIRCUIT_OPEN("circuit_open", AitherErrorCategory.PROVIDER, true),
    /** The provider did not report token usage for a budgeted run. */
    USAGE_UNAVAILABLE(
        "usage_unavailable", AitherErrorCategory.PROVIDER, false),
    /** A timeout elapsed before completion. */
    TIMEOUT("timeout", AitherErrorCategory.TIMEOUT, true),
    /** The request deadline elapsed before completion. */
    REQUEST_TIMEOUT("request_timeout", AitherErrorCategory.TIMEOUT, true),
    /** The run deadline elapsed before completion. */
    DEADLINE_EXCEEDED(
        "deadline_exceeded", AitherErrorCategory.TIMEOUT, false),
    /** A host tool exceeded its timeout. */
    TOOL_TIMEOUT("tool_timeout", AitherErrorCategory.TIMEOUT, true),
    /** Tool approval was not decided before its timeout. */
    APPROVAL_TIMEOUT(
        "approval_timeout", AitherErrorCategory.TIMEOUT, false),
    /** The operation was cancelled. */
    CANCELLED("cancelled", AitherErrorCategory.CANCELLATION, false),
    /** A host tool reported a structured failure. */
    TOOL_FAILED("tool_failed", AitherErrorCategory.TOOL, false),
    /** The model asked for a tool that is not available. */
    TOOL_NOT_AVAILABLE(
        "tool_not_available", AitherErrorCategory.TOOL, false),
    /** A host tool returned a result the Runtime cannot use. */
    INVALID_TOOL_RESULT(
        "invalid_tool_result", AitherErrorCategory.TOOL, false),
    /** A host tool was called outside the streaming dispatch path. */
    HOST_TOOL_REQUIRES_STREAM(
        "host_tool_requires_stream", AitherErrorCategory.TOOL, false),
    /** A host tool result envelope is malformed. */
    INVALID_HOST_TOOL_RESULT(
        "invalid_host_tool_result", AitherErrorCategory.TOOL, false),
    /** A host tool result did not match the pending call. */
    HOST_TOOL_CALL_ID_MISMATCH(
        "host_tool_call_id_mismatch", AitherErrorCategory.TOOL, false),
    /** A host tool call finished without a result. */
    HOST_TOOL_RESULT_REQUIRED(
        "host_tool_result_required", AitherErrorCategory.TOOL, false),
    /** The approval handler rejected or mishandled a decision. */
    INVALID_TOOL_APPROVAL(
        "invalid_tool_approval", AitherErrorCategory.TOOL, false),
    /** Tool approval was denied. */
    APPROVAL_DENIED("approval_denied", AitherErrorCategory.TOOL, false),
    /** The approval handler itself failed. */
    APPROVAL_HANDLER_ERROR(
        "approval_handler_error", AitherErrorCategory.TOOL, false),
    /** A tool call needs an approval decision that was not supplied. */
    TOOL_APPROVAL_REQUIRED(
        "tool_approval_required", AitherErrorCategory.TOOL, false),
    /** A tool approval decision does not match the pending call. */
    TOOL_APPROVAL_CALL_ID_MISMATCH(
        "tool_approval_call_id_mismatch", AitherErrorCategory.TOOL, false),
    /** The agent loop reached its step limit. */
    MAX_STEPS_EXCEEDED(
        "max_steps_exceeded", AitherErrorCategory.TOOL, false),
    /** The agent loop reached its tool call budget. */
    TOOL_BUDGET_EXHAUSTED(
        "tool_budget_exhausted", AitherErrorCategory.TOOL, false),
    /** The agent loop reached its token budget. */
    TOKEN_BUDGET_EXHAUSTED(
        "token_budget_exhausted", AitherErrorCategory.TOOL, false),
    /** A configured limit was exceeded. */
    LIMIT_EXCEEDED("limit_exceeded", AitherErrorCategory.TOOL, false),
    /** A host hook failed. */
    HOOK_FAILED("hook_failed", AitherErrorCategory.TOOL, false),
    /** A host hook aborted the operation. */
    HOOK_ABORTED("hook_aborted", AitherErrorCategory.TOOL, false),
    /** A store could not persist or load data. */
    PERSISTENCE_FAILED(
        "persistence_failed", AitherErrorCategory.PERSISTENCE, true),
    /** A store is temporarily unavailable. */
    STORE_UNAVAILABLE(
        "store_unavailable", AitherErrorCategory.PERSISTENCE, true),
    /** Writes are queued in the outbox and not delivered yet. */
    PERSISTENCE_PENDING(
        "persistence_pending", AitherErrorCategory.PERSISTENCE, true),
    /** The store reached its configured capacity. */
    CAPACITY_EXCEEDED(
        "capacity_exceeded", AitherErrorCategory.PERSISTENCE, false),
    /** The vector store reached its configured document capacity. */
    VECTOR_STORE_CAPACITY_EXCEEDED(
        "vector_store_capacity_exceeded", AitherErrorCategory.PERSISTENCE, false),
    /** The requested record does not exist. */
    NOT_FOUND("not_found", AitherErrorCategory.PERSISTENCE, false),
    /** Retrieval failed for a reason without a narrower code. */
    RETRIEVAL_ERROR("retrieval_error", AitherErrorCategory.RETRIEVAL, true),
    /** Embedding dimensions do not match the indexed dimensions. */
    DIMENSION_MISMATCH(
        "dimension_mismatch", AitherErrorCategory.RETRIEVAL, false),
    /** The service form of a dimension mismatch. */
    VECTOR_DIMENSION_MISMATCH(
        "vector_dimension_mismatch", AitherErrorCategory.RETRIEVAL, false),
    /** The store does not support chunking. */
    CHUNKING_UNSUPPORTED(
        "chunking_unsupported", AitherErrorCategory.RETRIEVAL, false),
    /** The store does not support tombstone pruning. */
    PRUNE_UNSUPPORTED(
        "prune_unsupported", AitherErrorCategory.RETRIEVAL, false),
    /** A migration target already holds different content. */
    TARGET_CONFLICT(
        "target_conflict", AitherErrorCategory.RETRIEVAL, false),
    /** An extension failed to load, validate, or run. */
    EXTENSION_ERROR("extension_error", AitherErrorCategory.EXTENSION, false),
    /** The installed extension diverged from its declaration. */
    EXTENSION_DECLARATION_MISMATCH(
        "extension_declaration_mismatch",
        AitherErrorCategory.EXTENSION, false),
    /** The standalone service rejected the request shape. */
    INVALID_REQUEST("invalid_request", AitherErrorCategory.SERVICE, false),
    /** The standalone service has no chat provider configured. */
    CHAT_NOT_CONFIGURED(
        "chat_not_configured", AitherErrorCategory.SERVICE, false),
    /** The request content exceeds the service size limit. */
    CONTENT_TOO_LARGE(
        "content_too_large", AitherErrorCategory.SERVICE, false),
    /** The request headers exceed the service size limit. */
    HEADERS_TOO_LARGE(
        "headers_too_large", AitherErrorCategory.SERVICE, false),
    /** The request body exceeds the service size limit. */
    REQUEST_TOO_LARGE(
        "request_too_large", AitherErrorCategory.SERVICE, false),
    /** The request Host header is not accepted by the service. */
    INVALID_HOST(
        "invalid_host", AitherErrorCategory.SERVICE, false),
    /** The requested response format is not valid for the service. */
    INVALID_RESPONSE_FORMAT(
        "invalid_response_format", AitherErrorCategory.SERVICE, false),
    /** The configured provider does not support structured output. */
    STRUCTURED_OUTPUT_UNSUPPORTED(
        "structured_output_unsupported", AitherErrorCategory.SERVICE, false),
    /** Client-defined tools are not executed by the standalone service. */
    TOOL_DEFINITIONS_UNSUPPORTED(
        "tool_definitions_unsupported", AitherErrorCategory.SERVICE, false),
    /** The configured provider does not support tool calling. */
    TOOLS_UNSUPPORTED(
        "tools_unsupported", AitherErrorCategory.SERVICE, false),
    /** A host tool cannot run through the standalone service. */
    HOST_TOOL_UNSUPPORTED(
        "host_tool_unsupported", AitherErrorCategory.SERVICE, false),
    /** An agent run option is not supported by the service. */
    UNSUPPORTED_AGENT_OPTION(
        "unsupported_agent_option", AitherErrorCategory.SERVICE, false),
    /** The configured store does not support metadata filters. */
    METADATA_FILTER_UNSUPPORTED(
        "metadata_filter_unsupported", AitherErrorCategory.SERVICE, false),
    /** The configured store does not support a minimum score. */
    MIN_SCORE_UNSUPPORTED(
        "min_score_unsupported", AitherErrorCategory.SERVICE, false),
    /** The HTTP method is not allowed on this service route. */
    METHOD_NOT_ALLOWED(
        "method_not_allowed", AitherErrorCategory.SERVICE, false),
    /** The request content type is not accepted by the service. */
    UNSUPPORTED_MEDIA_TYPE(
        "unsupported_media_type", AitherErrorCategory.SERVICE, false),
    /** The service request carries no valid credentials. */
    UNAUTHORIZED(
        "unauthorized", AitherErrorCategory.SERVICE, false),
    /** The service credentials lack the scope for this route. */
    INSUFFICIENT_SCOPE(
        "insufficient_scope", AitherErrorCategory.SERVICE, false),
    /** The standalone service is busy and asks for a retry. */
    SERVICE_BUSY("service_busy", AitherErrorCategory.SERVICE, true),
    /** The standalone service is not ready to serve. */
    NOT_READY("not_ready", AitherErrorCategory.SERVICE, true),
    /** The service readiness probe could not confirm a provider. */
    READINESS_UNAVAILABLE(
        "readiness_unavailable", AitherErrorCategory.SERVICE, true),
    /** The standalone service could not be reached. */
    SERVICE_UNAVAILABLE(
        "service_unavailable", AitherErrorCategory.SERVICE, true),
    /** The standalone service failed the request. */
    SERVICE_ERROR("service_error", AitherErrorCategory.SERVICE, true),
    /** The Runtime returned a value the SDK cannot interpret. */
    INVALID_RUNTIME_RESPONSE(
        "invalid_runtime_response", AitherErrorCategory.INTERNAL, false),
    /** An internal Runtime or SDK failure without a narrower code. */
    INTERNAL_ERROR("internal_error", AitherErrorCategory.INTERNAL, false),
    /** A code this SDK version does not recognize. */
    UNKNOWN("unknown", AitherErrorCategory.UNKNOWN, false);

    private static final Map<String, AitherErrorCode> ALIASES = Map.of(
        "transport", PROVIDER_CONNECTION_FAILED,
        "upstream_http", UPSTREAM_ERROR,
        "provider", PROVIDER_ERROR,
        "runtime_error", INTERNAL_ERROR,
        "vector_store", RETRIEVAL_ERROR,
        "invalid_arguments", INVALID_INPUT,
        "http_error", SERVICE_ERROR
    );

    private final String wireName;
    private final AitherErrorCategory category;
    private final boolean retryable;

    AitherErrorCode(
        String wireName,
        AitherErrorCategory category,
        boolean retryable
    ) {
        this.wireName = wireName;
        this.category = category;
        this.retryable = retryable;
    }

    /** Returns the stable wire name, for example {@code rate_limited}. */
    public String wireName() {
        return wireName;
    }

    /** Returns the coarse category hosts branch policy on. */
    public AitherErrorCategory category() {
        return category;
    }

    /**
     * Returns whether retrying the same operation unchanged can
     * plausibly succeed, for example after a connection failure or a
     * rate limit. It is a hint for host policy, not a promise.
     */
    public boolean retryable() {
        return retryable;
    }

    /**
     * Resolves a wire name to its code. An unrecognized or null wire
     * name resolves to {@link #UNKNOWN}; this method never throws, so
     * a newer Runtime cannot break error handling in an older SDK.
     */
    public static AitherErrorCode fromWireName(@Nullable String wireName) {
        if (wireName == null) {
            return UNKNOWN;
        }
        for (AitherErrorCode code : values()) {
            if (code.wireName.equals(wireName)) {
                return code;
            }
        }
        AitherErrorCode alias = ALIASES.get(wireName);
        return alias != null ? alias : UNKNOWN;
    }
}
