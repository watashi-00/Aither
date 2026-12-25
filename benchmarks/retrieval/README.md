# Retrieval quality evaluation

Minimum retrieval quality check for the Aither Runtime: a small versioned
corpus, a real embedding model, and recall@k / MRR measured through the
Runtime's own `index_documents` and `retrieve` operations. This is a smoke
level quality gate, not a general retrieval benchmark.

## Corpus

`corpus.json` version 1 holds 40 short technical documents and 32 queries.
Documents are 505 to 764 characters (mean 644, median 654). Each query has
exactly one expected source document. Eight documents are distractors with
no query, and several topics have near neighbours on purpose (MVCC against
snapshot isolation, circuit breaker against retry backoff, BM25 against
inverted index), so ranking has to separate related topics rather than
unrelated ones. Queries are paraphrases and distinction questions, not
copies of document sentences.

Changing documents or queries changes the measurement. Bump the corpus
version when either changes and record a fresh run; numbers across corpus
versions are not comparable. The JSON report carries the SHA-256 of the
corpus file the run actually read, so a recorded run can be tied to exact
corpus bytes, not only to a version number.

## Protocol (series 2)

Every configuration runs the identical protocol: same corpus, same queries,
same embedding model, same in-memory VectorStore with cosine similarity,
same evaluated depth of 10 distinct source documents. Only chunking
changes:

| Configuration | Chunking |
| --- | --- |
| `unchunked` | none, one entry per document |
| `chunk-600-80` | `max_chars = 600`, `overlap_chars = 80` |
| `chunk-280-40` | `max_chars = 280`, `overlap_chars = 40` |

Each query retrieves every indexed entry, deduplicates by source document
id keeping the best rank, and only then truncates to the evaluated depth.
Recall@k is the fraction of queries whose expected document is in the top
k deduplicated results (one relevant document per query, so recall@k is
the hit rate at k), and every configuration is measured at the same
distinct depth. MRR is the mean reciprocal rank of the expected document
within that depth. There is deliberately no raw limit option: a raw limit
below the evaluated depth would relabel recall at a shallower depth as
recall@5 or recall@10.

Document chunks are embedded with the document task prefix and queries
with the query task prefix the recorded model expects
(`search_document: ` and `search_query: ` for nomic-embed-text, applied to
every chunk, not only the first). Other models embed unprefixed unless
`--document-prefix` and `--query-prefix` say otherwise; the exact prefix
strings are recorded in the report either way.

Two top-1 margins are logged per query, because they answer different
questions: the source margin is the score gap to the best chunk of a
different source document, and the raw margin is the gap to the second
raw entry, which may be another chunk of the same document. Chunked
configurations separate the two; unchunked they coincide.

With 32 queries, point estimates alone overstate what is known, so the
report carries intervals: Wilson 95% intervals for recall@k over queries,
and a deterministic percentile bootstrap 95% interval for MRR over
per-query reciprocal ranks (fixed seed and resample count, both recorded
in the JSON). Hit counts (for example 31/32) are reported next to every
recall figure.

The harness fails explicitly when Ollama is unreachable, the model is not
pulled, or the model digest cannot be read from the same server. It never
substitutes a fake or hash embedding; a run without a real model produces
no numbers.

### Minimum gate

For the recorded protocol only (corpus v1, `nomic-embed-text:latest`, its
task prefixes) the harness enforces a minimum gate and exits nonzero when
any configuration falls below it: recall@1 at least 0.875 (28/32),
recall@3 at least 0.9375 (30/32), MRR at least 0.90. It is a
gross-breakage floor for this corpus and protocol, sized to allow a few
queries to flip while catching broken model wiring, chunking, prefixes,
or ranking. Passing it is not evidence of general retrieval quality, and
outside the recorded protocol the gate is reported as not applicable
rather than silently applied to another corpus or model.

CI runs the harness offline checks (`--self-test` and
`--validate-corpus`: metric arithmetic, deduplication before truncation,
intervals, task prefixes, gate applicability, corpus shape) in the Lua
tests job. The real-model run and its gate need a pulled Ollama model, so
they remain a maintainer-machine run recorded below; CI never substitutes
a fake embedding to produce quality numbers.

### Series 1 is superseded and not comparable

The first merged harness (series 1) requested a raw result limit of 10
and deduplicated afterwards, so a chunked configuration could return
fewer than 10 distinct source documents and its recall@10 was really
recall at that smaller distinct depth. It also embedded without task
prefixes, reported a single unlabeled margin over the deduplicated
ranking, gave no intervals at n = 32, misstated the document size range,
and recorded neither the model digest nor a corpus hash in its JSON.
Series 2 fixes the protocol; its numbers start a new series and must not
be compared against series 1 numbers.

## Running

Requires a running Ollama with an embedding model pulled and the native
transport built (`bash scripts/test-all.sh` builds it, or configure
`native/` with CMake as that script does):

```bash
ollama pull nomic-embed-text:latest
export LUA_PATH="$PWD/src/?.lua;$PWD/src/?/init.lua;;"
export LUA_CPATH="$PWD/build/native/lua/?.so;;"
export LD_LIBRARY_PATH="$PWD/build/native:$PWD/native/.deps/lua-5.5.1:$PWD/native/.deps/vcpkg/installed/x64-linux/lib"
native/.deps/lua-5.5.1/lua benchmarks/retrieval/evaluate.lua \
    --model nomic-embed-text:latest \
    --output /tmp/retrieval-result.json
```

Offline checks that need no model:

```bash
native/.deps/lua-5.5.1/lua benchmarks/retrieval/evaluate.lua --self-test
native/.deps/lua-5.5.1/lua benchmarks/retrieval/evaluate.lua --validate-corpus
```

The JSON report logs the protocol series, corpus version, corpus SHA-256
and byte count, document and query counts, document character range,
model name, full model digest and details from `/api/tags`, Ollama server
version, base URL, task prefixes, evaluated depth, gate thresholds and
per-configuration verdict, indexed entries, raw fetch limit, embedding
dimensions returned by the model, per-query rankings with scores and both
margins, and per-configuration summaries with hit counts and intervals.
Raw result files are local artifacts; do not commit them. Record the
summary table here instead.

## Recorded run (series 2)

2026-12-24, maintainer machine (Ubuntu, Ollama 0.40.25), corpus v1
(SHA-256 `e5a52f0e0a0ed897e852ae15e78bd582ea895eb55937d485b8c6bac939c7dbaa`),
40 documents of 505 to 764 characters, 32 queries, model
`nomic-embed-text:latest` (digest
`0a109f422b47e3a30ba2b10eca18548e944e8a23073ee3f3e947efcf3c45e59f`, 137M,
F16, 768 dimensions), task prefixes applied, in-memory store with cosine
similarity, evaluated depth 10 distinct sources. Two consecutive runs
produced identical summaries and rankings. The minimum gate passed in
every configuration.

| Configuration | Indexed | recall@1 | recall@3 | recall@5 | recall@10 | MRR | Mean source margin | Min source margin | Mean raw margin |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `unchunked` | 40 | 0.9688 (31/32) | 1.0000 (32/32) | 1.0000 | 1.0000 | 0.9844 | 0.0924 | 0.0117 | 0.0924 |
| `chunk-600-80` | 64 | 0.9688 (31/32) | 1.0000 (32/32) | 1.0000 | 1.0000 | 0.9844 | 0.0938 | 0.0150 | 0.0799 |
| `chunk-280-40` | 119 | 0.9688 (31/32) | 1.0000 (32/32) | 1.0000 | 1.0000 | 0.9844 | 0.0843 | 0.0059 | 0.0391 |

Intervals at n = 32, identical in every configuration because the hit
counts and reciprocal ranks coincide: recall@1 95% Wilson interval 0.8426
to 0.9945, recall@3, recall@5 and recall@10 intervals 0.8928 to 1.0000,
MRR bootstrap interval 0.9531 to 1.0000. A perfect 32/32 on this corpus
is still compatible with a true hit rate near 0.89, which is the honest
reading of the saturated figures.

Every configuration missed the top rank on the same single query: MVCC
ranked above the expected vector-clock document for the
concurrent-versions query, which sat at rank 2. On this corpus chunking
neither helped nor hurt recall or MRR; smaller chunks narrowed both the
source margin and, much more, the raw margin, because the runner-up raw
entry is usually another chunk of the winning document.

## Limits

- 32 queries over 40 short documents saturate quickly: recall@3 is already
  1.0000 in every configuration, and the intervals above show how little
  a saturated figure at n = 32 actually pins down. This gate catches
  gross breakage (wrong model wiring, missing task prefixes, broken
  chunking, broken ranking) and little else.
- One embedding model, one store, English technical text only. Nothing
  here measures other models, PostgreSQL or Qdrant ranking, metadata
  filters, long documents, or answer quality of a downstream chat model.
- Documents are 505 to 764 characters, so chunking configurations differ
  less than they would on real long-form corpora, and retrieving every
  indexed entry to deduplicate before truncation is an evaluation
  protocol for a 40-document corpus, not a production retrieval pattern.
- A saturated or near-saturated result is reported as measured; it is not
  evidence of general RAG quality.
