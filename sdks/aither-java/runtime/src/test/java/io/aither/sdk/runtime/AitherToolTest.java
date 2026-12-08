package io.aither.sdk.runtime;

import java.util.Map;

public final class AitherToolTest {
    private AitherToolTest() {}

    public static void main(String[] args) {
        buildsDescriptorAndExecutesSuccessHandler();
        rejectsMissingHandlerAndInvalidSchemaShape();
        failureCarriesStructuredCode();
        System.out.println("Java AitherTool tests passed");
    }

    private static void buildsDescriptorAndExecutesSuccessHandler() {
        AitherTool tool = AitherTool.builder("get_order")
            .description("Look up an order")
            .inputSchema(Map.of(
                "type", "object",
                "properties", Map.of("id", Map.of("type", "string")),
                "required", java.util.List.of("id")
            ))
            .timeoutMillis(500)
            .handler(arguments -> Map.of("status", "paid", "id", arguments.get("id")))
            .build();
        require("get_order".equals(tool.name()), "tool name");
        require("paid".equals(
            ((Map<?, ?>) tool.execute(Map.of("id", "order-42"))).get("status")
        ), "tool success handler");
        require("get_order".equals(tool.descriptorMap().get("name")), "tool descriptor");
    }

    private static void rejectsMissingHandlerAndInvalidSchemaShape() {
        expect(IllegalStateException.class, () ->
            AitherTool.builder("missing_handler").build()
        );
        expect(IllegalArgumentException.class, () ->
            AitherTool.builder("bad_schema")
                .inputSchema(Map.of("type", "array"))
                .handler(arguments -> "unused")
                .build()
        );
    }

    private static void failureCarriesStructuredCode() {
        AitherTool tool = AitherTool.builder("failing_tool")
            .handler(arguments -> {
                throw new AitherTool.Failure("order_not_found", "The order was not found");
            })
            .build();
        AitherTool.Failure failure = (AitherTool.Failure) caught(() ->
            tool.execute(Map.of())
        );
        require("order_not_found".equals(failure.code()), "structured failure code");
        require("The order was not found".equals(failure.getMessage()), "failure message");
    }

    private static void require(boolean condition, String description) {
        if (!condition) {
            throw new AssertionError("Failed Java AitherTool check: " + description);
        }
    }

    private static void expect(Class<? extends Throwable> type, Runnable action) {
        Throwable failure = caught(action);
        require(type.isInstance(failure), "expected " + type.getSimpleName());
    }

    private static Throwable caught(Runnable action) {
        try {
            action.run();
            throw new AssertionError("Expected action to fail");
        } catch (Throwable failure) {
            if (failure instanceof AssertionError
                && "Expected action to fail".equals(failure.getMessage())) {
                throw (AssertionError) failure;
            }
            return failure;
        }
    }
}
