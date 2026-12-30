/**
 * Public entry points and live handles for the embedded Aither Runtime.
 *
 * <p>Operations are synchronous unless their method name ends in {@code Async}.
 * {@link io.aither.sdk.chat.ChatEventStream} is pull-based and may block while
 * waiting for provider output.</p>
 */
@org.jspecify.annotations.NullMarked
package io.aither.sdk.runtime;
