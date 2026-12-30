package io.aither.quickstart;

import com.fasterxml.jackson.databind.ObjectMapper;
import java.io.IOException;
import java.nio.file.AtomicMoveNotSupportedException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.UUID;
import java.util.function.Function;

public final class WorkspaceStore {
    private static final ObjectMapper MAPPER = new ObjectMapper();

    private final Path file;
    private State state;

    private WorkspaceStore(Path file, State state) {
        this.file = file;
        this.state = state;
    }

    public static WorkspaceStore open(Path file) throws IOException {
        State state;
        if (Files.exists(file)) {
            state = MAPPER.readValue(file.toFile(), State.class);
        } else {
            state = new State();
        }
        validate(state);
        return new WorkspaceStore(file, state);
    }

    public synchronized List<SessionSummary> listSessions() {
        return state.sessions.stream()
            .sorted(Comparator.comparing(SessionData::updatedAt).reversed())
            .map(WorkspaceStore::summary)
            .toList();
    }

    public synchronized ChatSession getSession(String id) {
        return state.sessions.stream()
            .filter(session -> session.id().equals(id))
            .findFirst()
            .map(WorkspaceStore::toSession)
            .orElse(null);
    }

    public synchronized ChatSession createSession(String requestedTitle) throws IOException {
        String title = normalizeTitle(requestedTitle);
        return update(next -> {
            String now = Instant.now().toString();
            SessionData session = new SessionData(
                UUID.randomUUID().toString(),
                title,
                now,
                now,
                List.of()
            );
            next.sessions.add(0, session);
            return toSession(session);
        });
    }

    public synchronized boolean deleteSession(String id) throws IOException {
        return update(next -> next.sessions.removeIf(session -> session.id().equals(id)));
    }

    public synchronized ChatSession appendTurn(
        String id,
        String userContent,
        String assistantContent,
        List<ToolUse> tools,
        List<KnowledgeSource> sources
    ) throws IOException {
        return update(next -> {
            int index = findSessionIndex(next, id);
            if (index < 0) {
                throw new IllegalStateException("The requested chat session no longer exists.");
            }
            SessionData current = next.sessions.get(index);
            String now = Instant.now().toString();
            List<ChatMessageView> messages = new ArrayList<>(current.messages());
            messages.add(new ChatMessageView(
                UUID.randomUUID().toString(),
                "user",
                userContent,
                now,
                List.of(),
                List.of()
            ));
            messages.add(new ChatMessageView(
                UUID.randomUUID().toString(),
                "assistant",
                assistantContent,
                Instant.now().toString(),
                List.copyOf(tools),
                List.copyOf(sources)
            ));
            String title = current.messages().isEmpty()
                ? normalizeTitle(userContent)
                : current.title();
            SessionData updated = new SessionData(
                current.id(),
                title,
                current.createdAt(),
                Instant.now().toString(),
                messages
            );
            next.sessions.set(index, updated);
            next.toolCalls += tools.size();
            next.sessions.sort(Comparator.comparing(SessionData::updatedAt).reversed());
            return toSession(updated);
        });
    }

    public synchronized List<KnowledgeDocument> listDocuments() {
        return state.documents.stream()
            .sorted(Comparator.comparing(StoredDocument::createdAt).reversed())
            .map(WorkspaceStore::documentSummary)
            .toList();
    }

    public synchronized List<StoredDocument> documentRecords() {
        return List.copyOf(state.documents);
    }

    public synchronized StoredDocument getDocument(String id) {
        return state.documents.stream()
            .filter(document -> document.id().equals(id))
            .findFirst()
            .orElse(null);
    }

    public synchronized KnowledgeDocument addDocument(StoredDocument document)
        throws IOException {
        return update(next -> {
            if (next.documents.stream().anyMatch(item -> item.id().equals(document.id()))) {
                throw new IllegalStateException("A document with this identifier already exists.");
            }
            next.documents.add(0, document);
            return documentSummary(document);
        });
    }

    public synchronized boolean deleteDocument(String id) throws IOException {
        return update(next -> next.documents.removeIf(document -> document.id().equals(id)));
    }

    public synchronized boolean updateDocumentChunkIds(
        String id,
        List<String> chunkIds
    ) throws IOException {
        return update(next -> {
            for (int index = 0; index < next.documents.size(); index++) {
                StoredDocument document = next.documents.get(index);
                if (document.id().equals(id)) {
                    next.documents.set(index, new StoredDocument(
                        document.id(),
                        document.name(),
                        document.text(),
                        document.bytes(),
                        document.createdAt(),
                        List.copyOf(chunkIds)
                    ));
                    return true;
                }
            }
            return false;
        });
    }

    public synchronized long toolCallCount() {
        return state.toolCalls;
    }

    private <T> T update(Function<State, T> operation) throws IOException {
        State next = copy(state);
        T result = operation.apply(next);
        persist(next);
        state = next;
        return result;
    }

    private void persist(State next) throws IOException {
        Files.createDirectories(file.getParent());
        Path temporary = file.resolveSibling(file.getFileName() + ".tmp");
        try {
            Files.write(temporary, MAPPER.writeValueAsBytes(next));
            try {
                Files.move(
                    temporary,
                    file,
                    StandardCopyOption.ATOMIC_MOVE,
                    StandardCopyOption.REPLACE_EXISTING
                );
            } catch (AtomicMoveNotSupportedException unsupported) {
                Files.move(temporary, file, StandardCopyOption.REPLACE_EXISTING);
            }
        } catch (IOException error) {
            try {
                Files.deleteIfExists(temporary);
            } catch (IOException cleanupError) {
                error.addSuppressed(cleanupError);
            }
            throw error;
        }
    }

    private static State copy(State source) throws IOException {
        return MAPPER.readValue(MAPPER.writeValueAsBytes(source), State.class);
    }

    private static void validate(State state) throws IOException {
        if (state == null
            || state.version != 1
            || state.sessions == null
            || state.documents == null
            || state.toolCalls < 0) {
            throw new IOException("Workspace data is invalid or uses an unsupported version.");
        }
        if (state.sessions.stream().anyMatch(session ->
            session == null
                || session.id() == null
                || session.title() == null
                || session.createdAt() == null
                || session.updatedAt() == null
                || session.messages() == null
        )) {
            throw new IOException("Workspace contains an invalid chat session.");
        }
        if (state.documents.stream().anyMatch(document ->
            document == null
                || document.id() == null
                || document.name() == null
                || document.text() == null
                || document.chunkIds() == null
        )) {
            throw new IOException("Workspace contains an invalid knowledge document.");
        }
    }

    private static int findSessionIndex(State state, String id) {
        for (int index = 0; index < state.sessions.size(); index++) {
            if (state.sessions.get(index).id().equals(id)) return index;
        }
        return -1;
    }

    private static SessionSummary summary(SessionData session) {
        return new SessionSummary(
            session.id(),
            session.title(),
            session.createdAt(),
            session.updatedAt()
        );
    }

    private static ChatSession toSession(SessionData session) {
        return new ChatSession(
            session.id(),
            session.title(),
            session.createdAt(),
            session.updatedAt(),
            List.copyOf(session.messages())
        );
    }

    private static KnowledgeDocument documentSummary(StoredDocument document) {
        return new KnowledgeDocument(
            document.id(),
            document.name(),
            document.bytes(),
            document.createdAt()
        );
    }

    private static String normalizeTitle(String input) {
        if (input == null || input.isBlank()) return "New conversation";
        String title = input.trim().replaceAll("\\s+", " ");
        return title.length() > 58 ? title.substring(0, 55) + "…" : title;
    }

    public record SessionSummary(String id, String title, String createdAt, String updatedAt) {}

    public record ChatMessageView(
        String id,
        String role,
        String content,
        String createdAt,
        List<ToolUse> tools,
        List<KnowledgeSource> sources
    ) {}

    public record ChatSession(
        String id,
        String title,
        String createdAt,
        String updatedAt,
        List<ChatMessageView> messages
    ) {}

    public record KnowledgeDocument(String id, String name, long bytes, String createdAt) {}

    public record StoredDocument(
        String id,
        String name,
        String text,
        long bytes,
        String createdAt,
        List<String> chunkIds
    ) {}

    public record ToolUse(String name, String label) {}

    public record KnowledgeSource(String id, String name, double score) {}

    private static final class State {
        public int version = 1;
        public List<SessionData> sessions = new ArrayList<>();
        public List<StoredDocument> documents = new ArrayList<>();
        public long toolCalls;
    }

    private record SessionData(
        String id,
        String title,
        String createdAt,
        String updatedAt,
        List<ChatMessageView> messages
    ) {}
}
