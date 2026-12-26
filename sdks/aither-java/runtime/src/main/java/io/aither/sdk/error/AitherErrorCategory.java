package io.aither.sdk.error;

/**
 * Coarse failure category of an {@link AitherErrorCode}. The category is
 * the stable branching surface for host policy (retry, alert, reject);
 * the code names the exact failure inside the category. Categories are
 * a closed set in 1.x: a code added in a minor release always belongs
 * to one of these categories, and a failure this SDK version does not
 * recognize reports {@link #UNKNOWN} instead of failing again.
 */
public enum AitherErrorCategory {
    /** The caller supplied an argument the Runtime rejects. */
    INVALID_INPUT,
    /** Host configuration is missing, inconsistent, or unsupported. */
    CONFIGURATION,
    /** The Runtime or client is in the wrong lifecycle state. */
    LIFECYCLE,
    /** The configured provider could not be reached. */
    PROVIDER_CONNECTION,
    /** The provider rejected the configured credentials. */
    PROVIDER_AUTH,
    /** The provider asked the caller to slow down. */
    PROVIDER_RATE_LIMIT,
    /** The provider failed the request for another reason. */
    PROVIDER,
    /** A deadline or timeout elapsed before completion. */
    TIMEOUT,
    /** The operation was cancelled before completion. */
    CANCELLATION,
    /** A host tool, approval, or agent-loop limit stopped the run. */
    TOOL,
    /** A session or vector store could not persist or load data. */
    PERSISTENCE,
    /** Retrieval or embedding indexing rejected the operation. */
    RETRIEVAL,
    /** An extension failed to load, validate, or run. */
    EXTENSION,
    /** The standalone Aither service rejected or failed the request. */
    SERVICE,
    /** The Runtime or SDK hit an internal inconsistency. */
    INTERNAL,
    /** A code from a newer Runtime that this SDK does not know yet. */
    UNKNOWN
}
