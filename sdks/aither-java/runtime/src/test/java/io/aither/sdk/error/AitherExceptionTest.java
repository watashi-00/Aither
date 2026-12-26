package io.aither.sdk.error;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import org.junit.jupiter.api.Test;

/**
 * Structured error conversion at the Runtime boundary: the code is a
 * field, never only a message prefix, and internal Lua paths and
 * Shim method names never reach the host.
 */
final class AitherExceptionTest {

    @Test
    void codedShimMessageCarriesStructuredCode() {
        AitherException error = AitherException.fromRuntimeMessage(
            "Aither invoke failed: run_agent: max_steps_exceeded: "
                + "agent run exceeded 8 steps");

        assertEquals(AitherErrorCode.MAX_STEPS_EXCEEDED, error.code());
        assertEquals("max_steps_exceeded", error.rawCode());
        assertEquals(AitherErrorCategory.TOOL, error.category());
        assertFalse(error.retryable());
        assertEquals("agent run exceeded 8 steps", error.getMessage());
    }

    @Test
    void legacyTransportKindResolvesToConnectionFailure() {
        AitherException error = AitherException.fromRuntimeMessage(
            "chat: transport: connection failed");

        assertEquals(
            AitherErrorCode.PROVIDER_CONNECTION_FAILED, error.code());
        assertEquals("transport", error.rawCode());
        assertEquals(
            AitherErrorCategory.PROVIDER_CONNECTION, error.category());
        assertTrue(error.retryable());
        assertEquals("connection failed", error.getMessage());
    }

    @Test
    void uncodedMessageIsInternalWithoutInternalPrefixes() {
        AitherException error = AitherException.fromRuntimeMessage(
            "Aither invoke failed: create_aitheron: "
                + "Aitheron memory requires a configured vector_store");

        assertEquals(AitherErrorCode.INTERNAL_ERROR, error.code());
        assertEquals(
            "Aitheron memory requires a configured vector_store",
            error.getMessage());
    }

    @Test
    void luaRaiseSitePathNeverLeaks() {
        AitherException error = AitherException.fromRuntimeMessage(
            "src/aither/core/chat/init.lua:412: rate_limited: slow down");

        assertEquals(AitherErrorCode.RATE_LIMITED, error.code());
        assertEquals("slow down", error.getMessage());
        assertFalse(error.getMessage().contains(".lua"));
    }

    @Test
    void unknownFutureCodeDegradesToUnknownCategory() {
        AitherException error = AitherException.fromRuntimeMessage(
            "chat: quantum_flux_overload: the flux overloaded");

        assertEquals(AitherErrorCode.UNKNOWN, error.code());
        assertEquals("quantum_flux_overload", error.rawCode());
        assertEquals(AitherErrorCategory.UNKNOWN, error.category());
        assertFalse(error.retryable());
        assertEquals("the flux overloaded", error.getMessage());

        AitherException direct =
            new AitherException("quantum_flux_overload", "detail");
        assertEquals(AitherErrorCode.UNKNOWN, direct.code());
        assertEquals("quantum_flux_overload", direct.rawCode());
    }

    @Test
    void registryWireNamesAreUniqueAndRoundTrip() {
        for (AitherErrorCode code : AitherErrorCode.values()) {
            assertEquals(code, AitherErrorCode.fromWireName(code.wireName()));
        }
        assertEquals(
            AitherErrorCode.UNKNOWN, AitherErrorCode.fromWireName(null));
        assertEquals(
            AitherErrorCode.UNKNOWN,
            AitherErrorCode.fromWireName("not_a_code"));
    }
}
