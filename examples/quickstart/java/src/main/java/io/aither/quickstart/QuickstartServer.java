package io.aither.quickstart;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import io.aither.sdk.retrieval.Document;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.quickstart.AgentOrchestrator.AgentAnswer;
import io.aither.quickstart.WorkspaceStore.ChatSession;
import io.aither.quickstart.WorkspaceStore.KnowledgeDocument;
import io.aither.quickstart.WorkspaceStore.KnowledgeSource;
import io.aither.quickstart.WorkspaceStore.SessionSummary;
import io.aither.quickstart.WorkspaceStore.StoredDocument;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

public final class QuickstartServer implements AutoCloseable {
    private static final ObjectMapper MAPPER = new ObjectMapper();
    private static final int MAX_UPLOAD_BYTES = 1024 * 1024;
    private static final int MAX_REQUEST_BYTES = MAX_UPLOAD_BYTES + 16 * 1024;
    private static final Pattern SESSION_MESSAGES =
        Pattern.compile("^/api/sessions/([^/]+)/messages$");
    private static final Pattern SESSION =
        Pattern.compile("^/api/sessions/([^/]+)$");
    private static final Pattern DOCUMENT =
        Pattern.compile("^/api/documents/([^/]+)$");
    // Documents are split into chunks here, mirroring the JavaScript
    // quickstart, so this example compiles and runs against the
    // published SDK release pinned in pom.xml as well as the source
    // tree. Each chunk is stored as <document id>:<index>.
    static final int CHUNK_SIZE = 1_200;
    static final int CHUNK_OVERLAP = 120;

    private final AitherRuntime runtime;
    private final WorkspaceStore store;
    private final Path webDirectory;
    private final HttpServer server;
    private final ExecutorService executor = Executors.newFixedThreadPool(8);
    private final AgentOrchestrator agent = new AgentOrchestrator();
    private boolean closed;

    public QuickstartServer(
        AitherRuntime runtime,
        WorkspaceStore store,
        Path webDirectory,
        int port
    ) throws IOException {
        this.runtime = runtime;
        this.store = store;
        this.webDirectory = webDirectory;
        this.server = HttpServer.create(new InetSocketAddress("127.0.0.1", port), 0);
        this.server.createContext("/", this::handle);
        this.server.setExecutor(executor);
    }

    public void start() throws IOException {
        restoreDocuments();
        server.start();
        System.out.println(
            "Aither Java quickstart listening on http://127.0.0.1:"
                + server.getAddress().getPort()
        );
        System.out.println("Chat model: Ollama llama3.2:latest");
        System.out.println("Embedding model: Ollama nomic-embed-text:latest");
    }

    @Override
    public synchronized void close() {
        if (closed) return;
        closed = true;
        server.stop(1);
        executor.shutdown();
        runtime.close();
    }

    private void handle(HttpExchange exchange) throws IOException {
        try {
            route(exchange);
        } catch (HttpError error) {
            sendJson(exchange, error.status(), Map.of("error", error.getMessage()));
        } catch (Exception error) {
            error.printStackTrace(System.err);
            sendJson(
                exchange,
                500,
                Map.of("error", error.getMessage() == null
                    ? "Unexpected server error."
                    : error.getMessage())
            );
        } finally {
            exchange.close();
        }
    }

    private void route(HttpExchange exchange) throws IOException {
        String path = exchange.getRequestURI().getPath();
        String method = exchange.getRequestMethod();

        if (path.equals("/api/overview") && method.equals("GET")) {
            List<SessionSummary> sessions = store.listSessions();
            List<KnowledgeDocument> documents = store.listDocuments();
            sendJson(exchange, 200, Map.of(
                "runtime", Map.of(
                    "status", "running",
                    "chatProvider", "Ollama",
                    "chatModel", "llama3.2:latest",
                    "embeddingProvider", "Ollama",
                    "embeddingModel", "nomic-embed-text:latest",
                    "toolCalls", store.toolCallCount()
                ),
                "sessions", sessions,
                "documents", documents
            ));
            return;
        }

        if (path.equals("/api/sessions") && method.equals("GET")) {
            sendJson(exchange, 200, store.listSessions());
            return;
        }
        if (path.equals("/api/sessions") && method.equals("POST")) {
            JsonNode body = readJson(exchange);
            JsonNode title = body.get("title");
            if (title != null && !title.isNull() && !title.isTextual()) {
                throw new HttpError(400, "Session title must be a string.");
            }
            sendJson(
                exchange,
                201,
                store.createSession(title == null || title.isNull() ? "New conversation" : title.asText())
            );
            return;
        }

        Matcher messageMatcher = SESSION_MESSAGES.matcher(path);
        if (messageMatcher.matches() && method.equals("POST")) {
            String sessionId = messageMatcher.group(1);
            JsonNode body = readJson(exchange);
            String content = requireText(body.get("content"), "Message", 12_000);
            ChatSession session = store.getSession(sessionId);
            if (session == null) throw new HttpError(404, "Chat session not found.");
            AgentAnswer answer = agent.answer(runtime, store, session, content);
            ChatSession updated = store.appendTurn(
                sessionId,
                content,
                answer.content(),
                answer.tools(),
                answer.sources()
            );
            sendJson(exchange, 200, Map.of("session", updated));
            return;
        }

        Matcher sessionMatcher = SESSION.matcher(path);
        if (sessionMatcher.matches() && method.equals("GET")) {
            ChatSession session = store.getSession(sessionMatcher.group(1));
            if (session == null) throw new HttpError(404, "Chat session not found.");
            sendJson(exchange, 200, session);
            return;
        }
        if (sessionMatcher.matches() && method.equals("DELETE")) {
            sendJson(exchange, 200, Map.of(
                "deleted",
                store.deleteSession(sessionMatcher.group(1))
            ));
            return;
        }

        if (path.equals("/api/documents") && method.equals("GET")) {
            sendJson(exchange, 200, store.listDocuments());
            return;
        }
        if (path.equals("/api/documents") && method.equals("POST")) {
            JsonNode body = readJson(exchange);
            String name = requireText(body.get("name"), "File name", 240);
            String text = requireText(body.get("text"), "File content", MAX_UPLOAD_BYTES);
            validateFileName(name);

            String documentId = java.util.UUID.randomUUID().toString();
            List<String> chunkIds = indexDocument(documentId, name, text);
            StoredDocument document = new StoredDocument(
                documentId,
                name,
                text,
                text.getBytes(StandardCharsets.UTF_8).length,
                Instant.now().toString(),
                chunkIds
            );
            sendJson(exchange, 201, store.addDocument(document));
            return;
        }

        Matcher documentMatcher = DOCUMENT.matcher(path);
        if (documentMatcher.matches() && method.equals("DELETE")) {
            String documentId = documentMatcher.group(1);
            StoredDocument document = store.getDocument(documentId);
            if (document == null) {
                sendJson(exchange, 200, Map.of("deleted", false));
                return;
            }
            int deleted = runtime.deleteDocuments(document.chunkIds());
            if (deleted != document.chunkIds().size()) {
                throw new IllegalStateException(
                    "Aither removed " + deleted + " of " + document.chunkIds().size()
                        + " file chunks."
                );
            }
            sendJson(exchange, 200, Map.of("deleted", store.deleteDocument(documentId)));
            return;
        }

        if (path.startsWith("/api/")) throw new HttpError(404, "API endpoint not found.");
        serveFrontend(exchange, path);
    }

    private void restoreDocuments() throws IOException {
        for (StoredDocument document : store.documentRecords()) {
            List<String> chunkIds = indexDocument(
                document.id(), document.name(), document.text()
            );
            // Workspaces saved by an older quickstart may carry chunk
            // IDs in another format; persist the IDs that were just
            // indexed so a later delete removes exactly those chunks.
            if (!chunkIds.equals(document.chunkIds())) {
                store.updateDocumentChunkIds(document.id(), chunkIds);
            }
        }
    }

    private List<String> indexDocument(String id, String name, String text) {
        List<Document> chunks = chunkDocument(id, name, text);
        int indexed = runtime.indexDocuments(chunks);
        if (indexed != chunks.size()) {
            throw new IllegalStateException(
                "Aither indexed " + indexed + " of " + chunks.size()
                    + " file chunks."
            );
        }
        return chunks.stream().map(Document::id).toList();
    }

    static List<Document> chunkDocument(String id, String name, String text) {
        List<Document> chunks = new ArrayList<>();
        int start = 0;
        while (start < text.length()) {
            int end = Math.min(start + CHUNK_SIZE, text.length());
            if (end < text.length()) {
                int boundary = Math.max(
                    text.lastIndexOf('\n', end),
                    text.lastIndexOf(' ', end)
                );
                if (boundary > start + CHUNK_SIZE * 0.6) {
                    end = boundary;
                }
            }
            String chunk = text.substring(start, end).trim();
            if (!chunk.isEmpty()) {
                chunks.add(Document.builder()
                    .id(id + ":" + chunks.size())
                    .text(chunk)
                    .metadata(Map.of("source_id", id, "name", name))
                    .build());
            }
            if (end == text.length()) {
                break;
            }
            start = Math.max(end - CHUNK_OVERLAP, start + 1);
        }
        return chunks;
    }

    private void serveFrontend(HttpExchange exchange, String requestPath) throws IOException {
        if (!Files.isDirectory(webDirectory)) {
            sendText(
                exchange,
                503,
                "Frontend is not built. Run npm install and npm run build in examples/quickstart/web."
            );
            return;
        }
        Path candidate = webDirectory.resolve("." + requestPath).normalize();
        if (!candidate.startsWith(webDirectory)) {
            throw new HttpError(404, "File not found.");
        }

        Path file = candidate;
        if (Files.isDirectory(file)) file = file.resolve("index.html");
        if (!Files.isRegularFile(file)) {
            Path requestedName = Path.of(requestPath).getFileName();
            if (requestedName == null || !requestedName.toString().contains(".")) {
                file = webDirectory.resolve("index.html");
            } else {
                throw new HttpError(404, "File not found.");
            }
        }
        if (!Files.isRegularFile(file)) throw new HttpError(404, "File not found.");
        String contentType = contentType(file);
        exchange.getResponseHeaders().set("Content-Type", contentType);
        exchange.getResponseHeaders().set(
            "Cache-Control",
            file.getFileName().toString().equals("index.html")
                ? "no-cache"
                : "public, max-age=3600"
        );
        byte[] content = Files.readAllBytes(file);
        exchange.sendResponseHeaders(200, content.length);
        exchange.getResponseBody().write(content);
    }

    private static JsonNode readJson(HttpExchange exchange) throws IOException {
        byte[] input = exchange.getRequestBody().readNBytes(MAX_REQUEST_BYTES + 1);
        if (input.length > MAX_REQUEST_BYTES) {
            throw new HttpError(413, "Request body is too large.");
        }
        JsonNode body;
        try {
            body = MAPPER.readTree(input);
        } catch (IOException error) {
            throw new HttpError(400, "Request body must be valid JSON.", error);
        }
        if (body == null || !body.isObject()) {
            throw new HttpError(400, "Request body must be a JSON object.");
        }
        return body;
    }

    private static String requireText(JsonNode value, String label, int maximumBytes) {
        if (value == null || !value.isTextual() || value.asText().isBlank()) {
            throw new HttpError(400, label + " must not be empty.");
        }
        String text = value.asText();
        if (text.getBytes(StandardCharsets.UTF_8).length > maximumBytes) {
            throw new HttpError(413, label + " exceeds the " + maximumBytes + "-byte limit.");
        }
        return text.trim();
    }

    private static void validateFileName(String name) {
        if (!name.matches("(?i).+\\.(txt|md|csv)")) {
            throw new HttpError(400, "Only .txt, .md, and .csv files can be indexed.");
        }
        if (Path.of(name).getFileName().toString().equals(name) == false) {
            throw new HttpError(400, "File name must not contain a path.");
        }
    }

    private static String contentType(Path file) {
        String extension = file.getFileName().toString().toLowerCase();
        if (extension.endsWith(".html")) return "text/html; charset=utf-8";
        if (extension.endsWith(".css")) return "text/css; charset=utf-8";
        if (extension.endsWith(".js")) return "text/javascript; charset=utf-8";
        if (extension.endsWith(".json")) return "application/json; charset=utf-8";
        if (extension.endsWith(".svg")) return "image/svg+xml";
        if (extension.endsWith(".woff2")) return "font/woff2";
        return "application/octet-stream";
    }

    private static void sendJson(HttpExchange exchange, int status, Object body)
        throws IOException {
        byte[] content = MAPPER.writeValueAsBytes(body);
        exchange.getResponseHeaders().set("Content-Type", "application/json; charset=utf-8");
        exchange.sendResponseHeaders(status, content.length);
        exchange.getResponseBody().write(content);
    }

    private static void sendText(HttpExchange exchange, int status, String body)
        throws IOException {
        byte[] content = body.getBytes(StandardCharsets.UTF_8);
        exchange.getResponseHeaders().set("Content-Type", "text/plain; charset=utf-8");
        exchange.sendResponseHeaders(status, content.length);
        exchange.getResponseBody().write(content);
    }

    private static final class HttpError extends RuntimeException {
        private final int status;

        HttpError(int status, String message) {
            super(message);
            this.status = status;
        }

        HttpError(int status, String message, Throwable cause) {
            super(message, cause);
            this.status = status;
        }

        int status() {
            return status;
        }
    }
}
