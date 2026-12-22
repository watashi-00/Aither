package io.aither.quickstart;

import com.fasterxml.jackson.core.JsonProcessingException;
import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatOptions;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.retrieval.VectorSearchResult;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.quickstart.WorkspaceStore.ChatMessageView;
import io.aither.quickstart.WorkspaceStore.ChatSession;
import io.aither.quickstart.WorkspaceStore.KnowledgeSource;
import io.aither.quickstart.WorkspaceStore.KnowledgeDocument;
import io.aither.quickstart.WorkspaceStore.ToolUse;
import java.io.IOException;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

public final class AgentOrchestrator {
    private static final ObjectMapper MAPPER = new ObjectMapper();
    private static final int MAX_TOOL_STEPS = 3;
    private static final int MAX_CONTEXT_MESSAGES = 20;
    private static final int MAX_SOURCE_CHARS = 1_800;
    private static final String SYSTEM_PROMPT = """
        You are the Aither workspace assistant. Help the user using the conversation history and available tools.
        You may call one of these application tools when it is useful:
        - search_knowledge: search uploaded documents. Arguments: {"query":"search phrase"}.
        - list_documents: list uploaded document names. Arguments: {}.
        - get_local_time: return the current UTC time. Arguments: {}.

        Return exactly one JSON object and no markdown:
        {"response":"final answer"}
        or {"tool":"tool_name","arguments":{}}
        After receiving a tool result, use it to answer or call another tool. Never invent tool results.
        """;

    public AgentAnswer answer(
        AitherRuntime runtime,
        WorkspaceStore store,
        ChatSession session,
        String userContent
    ) throws IOException {
        List<ChatMessage> messages = new ArrayList<>();
        messages.add(ChatMessage.system(SYSTEM_PROMPT));
        List<ChatMessageView> history = session.messages();
        int first = Math.max(0, history.size() - MAX_CONTEXT_MESSAGES);
        for (int index = first; index < history.size(); index++) {
            ChatMessageView message = history.get(index);
            if (message.role().equals("user")) {
                messages.add(ChatMessage.user(message.content()));
            } else if (message.role().equals("assistant")) {
                messages.add(ChatMessage.assistant(message.content()));
            }
        }
        messages.add(ChatMessage.user(userContent));

        List<ToolUse> toolsUsed = new ArrayList<>();
        Map<String, KnowledgeSource> sources = new LinkedHashMap<>();
        for (int step = 0; step < MAX_TOOL_STEPS; step++) {
            ChatResponse response = runtime.chat(
                messages,
                ChatOptions.builder().option("format", "json").option("temperature", 0.2).build()
            );
            JsonNode decision = parseDecision(response.message().content());
            JsonNode finalResponse = decision.get("response");
            if (finalResponse != null && finalResponse.isTextual()) {
                return new AgentAnswer(
                    finalResponse.asText(),
                    List.copyOf(toolsUsed),
                    List.copyOf(sources.values())
                );
            }

            JsonNode toolName = decision.get("tool");
            if (toolName == null || !toolName.isTextual() || toolName.asText().isBlank()) {
                throw new IllegalStateException(
                    "Aither returned neither an agent tool call nor a final response."
                );
            }
            JsonNode arguments = decision.path("arguments");
            if (!arguments.isObject()) {
                throw new IllegalStateException("Aither returned invalid tool arguments.");
            }
            ToolResult result = executeTool(runtime, store, toolName.asText(), arguments);
            toolsUsed.add(new ToolUse(toolName.asText(), result.label()));
            for (KnowledgeSource source : result.sources()) {
                sources.put(source.id(), source);
            }
            messages.add(ChatMessage.assistant(MAPPER.writeValueAsString(decision)));
            messages.add(ChatMessage.user(
                "Tool result for " + toolName.asText() + ":\n"
                    + MAPPER.writeValueAsString(result.data())
            ));
        }
        throw new IllegalStateException(
            "The agent exceeded its " + MAX_TOOL_STEPS + "-tool step limit."
        );
    }

    private static ToolResult executeTool(
        AitherRuntime runtime,
        WorkspaceStore store,
        String name,
        JsonNode arguments
    ) {
        if (name.equals("search_knowledge")) {
            JsonNode queryNode = arguments.get("query");
            if (queryNode == null || !queryNode.isTextual() || queryNode.asText().isBlank()) {
                throw new IllegalStateException("search_knowledge requires a non-empty query.");
            }
            List<VectorSearchResult> matches = runtime.retrieve(queryNode.asText(), 5);
            List<Map<String, Object>> snippets = new ArrayList<>();
            List<KnowledgeSource> sources = new ArrayList<>();
            for (VectorSearchResult match : matches) {
                Document document = match.document();
                Map<String, Object> metadata = document.metadata();
                String sourceId = metadata != null && metadata.get("source_id") != null
                    ? String.valueOf(metadata.get("source_id"))
                    : document.id();
                String sourceName = metadata != null && metadata.get("name") != null
                    ? String.valueOf(metadata.get("name"))
                    : document.id();
                snippets.add(Map.of(
                    "source", sourceName,
                    "text", truncate(document.text(), MAX_SOURCE_CHARS)
                ));
                sources.add(new KnowledgeSource(sourceId, sourceName, match.score()));
            }
            String label = "Searched knowledge · " + matches.size()
                + (matches.size() == 1 ? " result" : " results");
            return new ToolResult(label, snippets, sources);
        }

        if (name.equals("list_documents")) {
            List<Map<String, String>> documents = store.listDocuments().stream()
                .map(AgentOrchestrator::documentEntry)
                .toList();
            String label = "Listed " + documents.size()
                + (documents.size() == 1 ? " document" : " documents");
            return new ToolResult(label, documents, List.of());
        }

        if (name.equals("get_local_time")) {
            return new ToolResult(
                "Checked local runtime time",
                Map.of("utc", Instant.now().toString()),
                List.of()
            );
        }

        throw new IllegalStateException("The agent requested an unavailable tool: " + name);
    }

    private static Map<String, String> documentEntry(KnowledgeDocument document) {
        return Map.of("id", document.id(), "name", document.name());
    }

    private static JsonNode parseDecision(Object content) throws IOException {
        if (!(content instanceof String json)) {
            throw new IllegalStateException("Aither returned an invalid agent response.");
        }
        JsonNode decision;
        try {
            decision = MAPPER.readTree(json);
        } catch (JsonProcessingException error) {
            throw new IllegalStateException(
                "Aither returned malformed JSON for the app-level agent.",
                error
            );
        }
        if (decision == null || !decision.isObject()) {
            throw new IllegalStateException("Aither returned an invalid agent decision.");
        }
        return decision;
    }

    private static String truncate(String value, int maximumLength) {
        return value.length() <= maximumLength
            ? value
            : value.substring(0, maximumLength) + "…";
    }

    public record AgentAnswer(
        String content,
        List<ToolUse> tools,
        List<KnowledgeSource> sources
    ) {}

    private record ToolResult(
        String label,
        Object data,
        List<KnowledgeSource> sources
    ) {}
}
