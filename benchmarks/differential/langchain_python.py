#!/usr/bin/env python3
"""LangChain (Python) contender for the differential benchmark.

Resident state is what a Python application would actually hold: one
InMemoryChatMessageHistory per conversation plus the per-conversation
system instructions, re-sent on every turn because the provider API is
stateless. Talks to the same loopback OpenAI-compatible fake provider as
the Java contenders.
"""
from __future__ import annotations

import argparse
import gc
import json
import sys
import time
from concurrent.futures import ThreadPoolExecutor

from langchain_core.chat_history import InMemoryChatMessageHistory
from langchain_core.messages import AIMessage, HumanMessage, SystemMessage
from langchain_openai import ChatOpenAI


def instructions(index: int) -> str:
    base = f"You are resident assistant number {index}. Answer briefly and stay in character. "
    return (base * 4)[:256].ljust(256, ".")


def seed_message(index: int) -> str:
    return f"[seed] Resident {index}: confirm you are ready for the benchmark."


def turn_message(index: int) -> str:
    return f"[turn] Resident {index}: give the short benchmark answer now."


def barrier(name: str) -> None:
    gc.collect()
    # No heap figure for Python: tracemalloc would distort the contender
    # it measures. RSS is the comparable number across stacks.
    print("HEAP 0", flush=True)
    print(name, flush=True)
    sys.stdin.readline()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--residents", type=int, default=10000)
    parser.add_argument("--sequential-turns", type=int, default=200)
    parser.add_argument("--concurrent-turns", type=int, default=640)
    parser.add_argument("--concurrency", type=int, default=64)
    args = parser.parse_args()

    started = time.perf_counter()
    model = ChatOpenAI(
        base_url=args.base_url + "/v1",
        api_key="benchmark",
        model="fake-model",
        max_retries=0,
        timeout=30,
    )
    model.invoke([HumanMessage(content="[turn] warmup")])
    init_ms = (time.perf_counter() - started) * 1000
    barrier("READY_INIT")

    histories: list[InMemoryChatMessageHistory] = []
    prompts: list[str] = []

    def seed(index: int) -> None:
        history = histories[index]
        reply = model.invoke(
            [SystemMessage(content=prompts[index]), HumanMessage(content=seed_message(index))]
        )
        history.add_message(HumanMessage(content=seed_message(index)))
        history.add_message(AIMessage(content=str(reply.content)))

    create_started = time.perf_counter()
    for index in range(args.residents):
        histories.append(InMemoryChatMessageHistory())
        prompts.append(instructions(index))
    with ThreadPoolExecutor(max_workers=args.concurrency) as pool:
        list(pool.map(seed, range(args.residents)))
    create_ms = (time.perf_counter() - create_started) * 1000
    barrier("READY_RESIDENTS")

    def turn(index: int) -> float:
        begin = time.perf_counter()
        messages = [SystemMessage(content=prompts[index])]
        messages.extend(histories[index].messages)
        messages.append(HumanMessage(content=turn_message(index)))
        reply = model.invoke(messages)
        histories[index].add_message(HumanMessage(content=turn_message(index)))
        histories[index].add_message(AIMessage(content=str(reply.content)))
        return (time.perf_counter() - begin) * 1000

    sequential = [turn(i % args.residents) for i in range(args.sequential_turns)]

    concurrent_started = time.perf_counter()
    with ThreadPoolExecutor(max_workers=args.concurrency) as pool:
        concurrent = list(
            pool.map(turn, [i % args.residents for i in range(args.concurrent_turns)])
        )
    concurrent_wall_ms = (time.perf_counter() - concurrent_started) * 1000

    print(
        "RESULT "
        + json.dumps(
            {
                "contender": "langchain-python",
                "init_ms": init_ms,
                "create_residents_ms": create_ms,
                "sequential_turn_ms": sequential,
                "concurrent_turn_ms": concurrent,
                "concurrent_wall_ms": concurrent_wall_ms,
            }
        ),
        flush=True,
    )


if __name__ == "__main__":
    main()
