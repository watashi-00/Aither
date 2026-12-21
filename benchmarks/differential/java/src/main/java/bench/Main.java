package bench;

import dev.langchain4j.data.message.AiMessage;
import dev.langchain4j.data.message.SystemMessage;
import dev.langchain4j.data.message.UserMessage;
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatProviderConfig;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.Aitheron;
import io.aither.sdk.runtime.AitheronConfig;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import org.springframework.ai.chat.client.ChatClient;
import org.springframework.ai.chat.client.advisor.MessageChatMemoryAdvisor;
import org.springframework.ai.chat.memory.ChatMemory;
import org.springframework.ai.chat.memory.InMemoryChatMemoryRepository;
import org.springframework.ai.chat.memory.MessageWindowChatMemory;
import org.springframework.ai.openai.OpenAiChatModel;
import org.springframework.ai.openai.OpenAiChatOptions;

/**
 * Java contenders for the differential benchmark. Each contender runs in
 * its own JVM process, holds the same resident conversations (unique
 * 256-character instructions plus one seeded turn), and talks to the same
 * loopback OpenAI-compatible fake provider. Barriers on stdout/stdin let
 * the orchestrator sample process RSS at defined points.
 */
public final class Main {
    private static final BufferedReader STDIN =
        new BufferedReader(new InputStreamReader(System.in, StandardCharsets.UTF_8));

    private Main() {
    }

    private interface Contender extends AutoCloseable {
        /** One throwaway turn so class loading and HTTP pools are warm before RSS sampling. */
        void warmup() throws Exception;

        void createResidents(int residents, int concurrency) throws Exception;

        double turn(int index) throws Exception;

        @Override
        default void close() {
        }
    }

    static String instructions(int index) {
        String base = "You are resident assistant number " + index
            + ". Answer briefly and stay in character. ";
        String repeated = base.repeat(4);
        String cut = repeated.substring(0, Math.min(256, repeated.length()));
        return cut + ".".repeat(256 - cut.length());
    }

    static String seedMessage(int index) {
        return "[seed] Resident " + index + ": confirm you are ready for the benchmark.";
    }

    static String turnMessage(int index) {
        return "[turn] Resident " + index + ": give the short benchmark answer now.";
    }

    private static void barrier(String name) throws Exception {
        System.gc();
        Thread.sleep(100);
        System.gc();
        long heapUsed = Runtime.getRuntime().totalMemory() - Runtime.getRuntime().freeMemory();
        System.out.println("HEAP " + heapUsed);
        System.out.println(name);
        System.out.flush();
        STDIN.readLine();
    }

    private static <T> List<T> parallel(int count, int concurrency, Callable<T>[] tasks)
        throws Exception {
        try (ExecutorService pool = Executors.newVirtualThreadPerTaskExecutor()) {
            List<Future<T>> futures = new ArrayList<>(count);
            // Bound in-flight work to the declared concurrency with a semaphore
            // inside each task wrapper, virtual threads make the waiting cheap.
            java.util.concurrent.Semaphore gate = new java.util.concurrent.Semaphore(concurrency);
            for (Callable<T> task : tasks) {
                futures.add(pool.submit(() -> {
                    gate.acquire();
                    try {
                        return task.call();
                    } finally {
                        gate.release();
                    }
                }));
            }
            List<T> results = new ArrayList<>(count);
            for (Future<T> future : futures) {
                results.add(future.get());
            }
            return results;
        }
    }

    @SuppressWarnings("unchecked")
    private static Callable<Double>[] turnTasks(Contender contender, int turns, int residents) {
        Callable<Double>[] tasks = new Callable[turns];
        for (int i = 0; i < turns; i++) {
            int index = i % residents;
            tasks[i] = () -> contender.turn(index);
        }
        return tasks;
    }

    /** Aither: one resident Aitheron per conversation in one Runtime. */
    private static final class AitherContender implements Contender {
        private final AitherRuntime runtime;
        private final List<Aitheron> residents = new ArrayList<>();

        AitherContender(String baseUrl, int concurrency, int residents) {
            runtime = AitherRuntime.builder()
                .chatProvider(ChatProviderConfig.builder("openai_compatible")
                    .model("fake-model")
                    .option("base_url", baseUrl + "/v1")
                    .option("api_key", "benchmark")
                    .build())
                .enableAitherons()
                .maxResidentAitherons(residents)
                .concurrency(concurrency, 4096, concurrency)
                .build()
                .start();
        }

        @Override
        public void warmup() {
            runtime.chat(List.of(ChatMessage.user("[turn] warmup")));
        }

        @Override
        public void createResidents(int count, int concurrency) throws Exception {
            for (int i = 0; i < count; i++) {
                residents.add(runtime.createAitheron(AitheronConfig.builder()
                    .name("resident-" + i)
                    .instructions(instructions(i))
                    .build()));
            }
            @SuppressWarnings("unchecked")
            Callable<Double>[] seeds = new Callable[count];
            for (int i = 0; i < count; i++) {
                int index = i;
                seeds[i] = () -> {
                    long begin = System.nanoTime();
                    residents.get(index)
                        .chatAsync(ChatMessage.user(seedMessage(index)))
                        .join();
                    return (System.nanoTime() - begin) / 1_000_000.0;
                };
            }
            parallel(count, concurrency, seeds);
        }

        @Override
        public double turn(int index) {
            long begin = System.nanoTime();
            residents.get(index).chatAsync(ChatMessage.user(turnMessage(index))).join();
            return (System.nanoTime() - begin) / 1_000_000.0;
        }

        @Override
        public void close() {
            runtime.close();
        }
    }

    /**
     * Spring AI: ChatClient with MessageChatMemoryAdvisor over an in-memory
     * repository, one conversation id per resident. Per-resident system
     * instructions are held by the application and sent on every turn,
     * which is what a multi-tenant Spring AI application does.
     */
    private static final class SpringAiContender implements Contender {
        private final ChatClient client;
        private final List<String> prompts = new ArrayList<>();

        SpringAiContender(String baseUrl) {
            OpenAiChatModel model = OpenAiChatModel.builder()
                .options(OpenAiChatOptions.builder()
                    .baseUrl(baseUrl + "/v1")
                    .apiKey("benchmark")
                    .model("fake-model")
                    .maxRetries(0)
                    .timeout(Duration.ofSeconds(30))
                    .build())
                .build();
            ChatMemory memory = MessageWindowChatMemory.builder()
                .chatMemoryRepository(new InMemoryChatMemoryRepository())
                .maxMessages(20)
                .build();
            client = ChatClient.builder(model)
                .defaultAdvisors(MessageChatMemoryAdvisor.builder(memory).build())
                .build();
        }

        private String call(int index, String message) {
            return client.prompt()
                .system(prompts.get(index))
                .user(message)
                .advisors(advisor -> advisor.param(ChatMemory.CONVERSATION_ID, "resident-" + index))
                .call()
                .content();
        }

        @Override
        public void warmup() {
            client.prompt().system("warmup").user("[turn] warmup")
                .advisors(advisor -> advisor.param(ChatMemory.CONVERSATION_ID, "warmup"))
                .call().content();
        }

        @Override
        public void createResidents(int count, int concurrency) throws Exception {
            for (int i = 0; i < count; i++) {
                prompts.add(instructions(i));
            }
            @SuppressWarnings("unchecked")
            Callable<Double>[] seeds = new Callable[count];
            for (int i = 0; i < count; i++) {
                int index = i;
                seeds[i] = () -> {
                    long begin = System.nanoTime();
                    call(index, seedMessage(index));
                    return (System.nanoTime() - begin) / 1_000_000.0;
                };
            }
            parallel(count, concurrency, seeds);
        }

        @Override
        public double turn(int index) {
            long begin = System.nanoTime();
            call(index, turnMessage(index));
            return (System.nanoTime() - begin) / 1_000_000.0;
        }
    }

    /**
     * LangChain4j: one MessageWindowChatMemory per resident, system message
     * held in the memory, model called with the full message list.
     */
    private static final class LangChain4jContender implements Contender {
        private final dev.langchain4j.model.openai.OpenAiChatModel model;
        private final List<dev.langchain4j.memory.ChatMemory> memories = new ArrayList<>();

        LangChain4jContender(String baseUrl) {
            model = dev.langchain4j.model.openai.OpenAiChatModel.builder()
                .baseUrl(baseUrl + "/v1")
                .apiKey("benchmark")
                .modelName("fake-model")
                .maxRetries(0)
                .timeout(Duration.ofSeconds(30))
                .build();
        }

        private void call(int index, String message) {
            dev.langchain4j.memory.ChatMemory memory = memories.get(index);
            synchronized (memory) {
                memory.add(UserMessage.from(message));
                AiMessage reply = model.chat(memory.messages()).aiMessage();
                memory.add(reply);
            }
        }

        @Override
        public void warmup() {
            model.chat("[turn] warmup");
        }

        @Override
        public void createResidents(int count, int concurrency) throws Exception {
            for (int i = 0; i < count; i++) {
                dev.langchain4j.memory.ChatMemory memory = dev.langchain4j.memory.chat.MessageWindowChatMemory.withMaxMessages(20);
                memory.add(SystemMessage.from(instructions(i)));
                memories.add(memory);
            }
            @SuppressWarnings("unchecked")
            Callable<Double>[] seeds = new Callable[count];
            for (int i = 0; i < count; i++) {
                int index = i;
                seeds[i] = () -> {
                    long begin = System.nanoTime();
                    call(index, seedMessage(index));
                    return (System.nanoTime() - begin) / 1_000_000.0;
                };
            }
            parallel(count, concurrency, seeds);
        }

        @Override
        public double turn(int index) {
            long begin = System.nanoTime();
            call(index, turnMessage(index));
            return (System.nanoTime() - begin) / 1_000_000.0;
        }
    }

    public static void main(String[] args) throws Exception {
        String name = args[0];
        String baseUrl = args[1];
        int residents = Integer.parseInt(args[2]);
        int sequentialTurns = Integer.parseInt(args[3]);
        int concurrentTurns = Integer.parseInt(args[4]);
        int concurrency = Integer.parseInt(args[5]);

        long initBegin = System.nanoTime();
        Contender contender = switch (name) {
            case "aither" -> new AitherContender(baseUrl, concurrency, residents);
            case "spring-ai" -> new SpringAiContender(baseUrl);
            case "langchain4j" -> new LangChain4jContender(baseUrl);
            default -> throw new IllegalArgumentException("unknown contender " + name);
        };
        contender.warmup();
        double initMs = (System.nanoTime() - initBegin) / 1_000_000.0;
        barrier("READY_INIT");

        long createBegin = System.nanoTime();
        contender.createResidents(residents, concurrency);
        double createMs = (System.nanoTime() - createBegin) / 1_000_000.0;
        barrier("READY_RESIDENTS");

        List<Double> sequential = new ArrayList<>();
        for (int i = 0; i < sequentialTurns; i++) {
            sequential.add(contender.turn(i % residents));
        }

        long concurrentBegin = System.nanoTime();
        List<Double> concurrent = parallel(
            concurrentTurns, concurrency, turnTasks(contender, concurrentTurns, residents));
        double concurrentWallMs = (System.nanoTime() - concurrentBegin) / 1_000_000.0;

        System.out.println("RESULT {"
            + "\"contender\":\"" + name + "\""
            + ",\"init_ms\":" + initMs
            + ",\"create_residents_ms\":" + createMs
            + ",\"sequential_turn_ms\":" + sequential
            + ",\"concurrent_turn_ms\":" + concurrent
            + ",\"concurrent_wall_ms\":" + concurrentWallMs
            + "}");
        contender.close();
    }
}
