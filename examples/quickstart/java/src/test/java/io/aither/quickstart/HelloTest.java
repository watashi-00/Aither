package io.aither.quickstart;

import static org.junit.jupiter.api.Assertions.assertEquals;

import org.junit.jupiter.api.Test;

final class HelloTest {

    @Test
    void runsToolLoopWithNoKeyAndNoNetwork() {
        assertEquals("It is 18°C in Springfield.", Hello.run());
    }
}
