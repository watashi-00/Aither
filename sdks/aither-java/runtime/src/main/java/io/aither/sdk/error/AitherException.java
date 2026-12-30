package io.aither.sdk.error;

import java.util.Objects;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.jspecify.annotations.Nullable;

/**
 * The one exception type for Runtime failures crossing the Java SDK
 * public boundary. It carries a structured {@link AitherErrorCode}
 * with its category and retryable flag, so hosts branch on the code
 * instead of matching message text. Caller argument validation still
 * throws {@link IllegalArgumentException} and null arguments throw
 * {@link NullPointerException}, as usual in Java; everything the
 * Runtime, a provider, a store, an extension, or the standalone
 * service reports as a failure arrives as this type.
 *
 * <p>The message is human-readable detail for logs and operators. It
 * never contains an internal Lua file path or a provider payload, and
 * it is not part of the compatibility contract: the code is.</p>
 */
public class AitherException extends RuntimeException {
    private static final long serialVersionUID = 1L;

    // Lua raises coded errors as "code: detail". The Shim prefixes
    // the internal method name ("chat: transport: connection
    // failed"), the JNI layer prefixes the boundary operation
    // ("Aither invoke failed: chat: ..."), and the interpreter can
    // prefix the raise site ("path/to/file.lua:123: code: detail").
    // The SDK boundary keeps the code and the detail and drops every
    // internal prefix.
    private static final Pattern BOUNDARY_PREFIX = Pattern.compile(
        "^Aither (?:invoke|create) failed: (.*)$", Pattern.DOTALL);
    private static final Pattern PATH_PREFIX = Pattern.compile(
        "^[^:\\s]+\\.lua:\\d+: (.*)$", Pattern.DOTALL);
    private static final Pattern CODE_TOKEN = Pattern.compile(
        "[a-z][a-z0-9_]*");

    private final AitherErrorCode code;
    private final String rawCode;

    /** Creates a failure with a registered code and detail message. */
    public AitherException(AitherErrorCode code, String message) {
        super(message);
        this.code = Objects.requireNonNull(code, "code");
        this.rawCode = code.wireName();
    }

    /** Creates a failure with a registered code and its cause. */
    public AitherException(
        AitherErrorCode code,
        String message,
        Throwable cause
    ) {
        super(message, cause);
        this.code = Objects.requireNonNull(code, "code");
        this.rawCode = code.wireName();
    }

    /**
     * Creates a failure from a wire code that may be newer than this
     * SDK. An unrecognized code degrades to
     * {@link AitherErrorCode#UNKNOWN} and stays available verbatim
     * through {@link #rawCode()}.
     */
    public AitherException(@Nullable String rawCode, String message) {
        super(message);
        this.code = AitherErrorCode.fromWireName(rawCode);
        this.rawCode = rawCode != null ? rawCode : AitherErrorCode.UNKNOWN.wireName();
    }

    /** Creates a failure from a wire code and its cause. */
    public AitherException(
        @Nullable String rawCode,
        String message,
        @Nullable Throwable cause
    ) {
        super(message, cause);
        this.code = AitherErrorCode.fromWireName(rawCode);
        this.rawCode = rawCode != null ? rawCode : AitherErrorCode.UNKNOWN.wireName();
    }

    /** Returns the structured, stable error code. */
    public AitherErrorCode code() {
        return code;
    }

    /**
     * Returns the wire code exactly as the Runtime or service sent it.
     * It equals {@code code().wireName()} unless the code is an alias
     * or newer than this SDK, in which case this is the original.
     */
    public String rawCode() {
        return rawCode;
    }

    /** Returns the coarse category of {@link #code()}. */
    public AitherErrorCategory category() {
        return code.category();
    }

    /** Returns whether retrying unchanged can plausibly succeed. */
    public boolean retryable() {
        return code.retryable();
    }

    /**
     * Converts a Runtime failure message into a typed exception. A
     * coded message ({@code code: detail}, optionally prefixed by an
     * internal Lua raise site) yields that code; anything else is an
     * {@link AitherErrorCode#INTERNAL_ERROR} with the internal path
     * prefix removed. This is the conversion the JNI boundary applies
     * to every Lua error, exposed so service and embedding layers
     * convert identically.
     */
    public static AitherException fromRuntimeMessage(@Nullable String message) {
        if (message == null || message.isBlank()) {
            return new AitherException(
                AitherErrorCode.INTERNAL_ERROR, "Aither Runtime failed");
        }
        String text = message;
        Matcher boundary = BOUNDARY_PREFIX.matcher(text);
        if (boundary.matches()) {
            text = boundary.group(1);
        }
        Matcher path = PATH_PREFIX.matcher(text);
        if (path.matches()) {
            text = path.group(1);
        }
        String[] parts = text.split(": ", 3);
        if (parts.length >= 2 && isCodeToken(parts[0])) {
            if (AitherErrorCode.fromWireName(parts[0])
                    != AitherErrorCode.UNKNOWN) {
                return new AitherException(
                    parts[0], text.substring(parts[0].length() + 2));
            }
            if (parts.length == 3 && isCodeToken(parts[1])) {
                // "method: code: detail": the first token is the
                // internal Shim method, the second is the code, known
                // or from a newer Runtime.
                return new AitherException(parts[1], parts[2]);
            }
            // One unknown code-shaped token is the internal Shim
            // method prefix of an uncoded Lua error, not a code: the
            // coded form always carries the method before the code.
            return new AitherException(
                AitherErrorCode.INTERNAL_ERROR,
                text.substring(parts[0].length() + 2));
        }
        return new AitherException(AitherErrorCode.INTERNAL_ERROR, text);
    }

    private static boolean isCodeToken(String token) {
        return CODE_TOKEN.matcher(token).matches();
    }
}
