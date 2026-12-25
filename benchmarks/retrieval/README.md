# Retrieval quality evaluation

Minimum retrieval quality check for the Aither Runtime: a small versioned
corpus, a real embedding model, and recall@k / MRR measured through the
Runtime's own `index_documents` and `retrieve` operations. This is a smoke
level quality gate, not a general retrieval benchmark.

## Corpus

`corpus.json` version 2 holds 120 technical documents and 96 queries.
Documents are 505 to 1275 characters (mean 748, median 694); 20 documents
exceed 1000 characters, so chunking configurations differ more than they
did on the uniformly short v1 text. Each query has exactly one expected
source document. Twenty-four documents are distractors with no query, and
topics sit in clusters with named near neighbours on purpose (MVCC against
snapshot isolation and serializable snapshot isolation, circuit breaker
against retry backoff, BM25 against inverted index and rank fusion), so
ranking has to separate related topics rather than unrelated ones.
Queries are paraphrases (67) and distinction questions (29), not copies
of document sentences.

Provenance is recorded in the corpus itself and validated by the harness.
The top level states the origin and authoring method; every document and
query records whether it entered in corpus v1 (40 documents and 32
queries, kept verbatim from v1) or in the v2 expansion (80 documents and
64 queries), its topic cluster, and, for documents, the near neighbours
it is meant to be separated from. The text was written for this
evaluation; no document or query is copied from an external dataset or
publication. The JSON report carries that provenance block next to the
corpus hash.

Changing documents or queries changes the measurement. Bump the corpus
version when either changes and record a fresh run; numbers across corpus
versions are not comparable. The JSON report carries the SHA-256 of the
corpus file the run actually read, so a recorded run can be tied to exact
corpus bytes, not only to a version number.

## Protocol (series 2)

Every configuration runs the identical protocol: same corpus, same queries,
same embedding model, same VectorStore with cosine similarity,
same evaluated depth of 10 distinct source documents. Only chunking
changes within a run. Across runs, the model and the store are the two
deliberate variables, changed one at a time against the recorded run so
a difference can be attributed: a second model on the recorded store,
the recorded model on a second store, and the combination. The second
store is Qdrant with exact search (`exact_search = true`, Qdrant
`params.exact`), which scores every point the filter admits instead of
traversing the HNSW index; without it the ranking would be an ANN
approximation and not the same protocol. Each Qdrant configuration
indexes into a fresh run-scoped collection that the harness checks is
absent before indexing and deletes afterwards, and the report records
the Qdrant server version, collection names, and cleanup outcome next
to the model digest.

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
with the query task prefix the model expects, applied to every chunk,
not only the first. The harness defaults follow the model card:
nomic-embed-text takes `search_document: ` and `search_query: `;
mxbai-embed-large takes no document prompt and the query prompt
`Represent this sentence for searching relevant passages: `. Embedding
either model without its documented prefixes would silently measure a
usage it was not trained for. Other models embed unprefixed unless
`--document-prefix` and `--query-prefix` say otherwise; the exact prefix
strings are recorded in the report either way.

Two top-1 margins are logged per query, because they answer different
questions: the source margin is the score gap to the best chunk of a
different source document, and the raw margin is the gap to the second
raw entry, which may be another chunk of the same document. Chunked
configurations separate the two; unchunked they coincide.

With 96 queries, point estimates alone still overstate what is known, so
the report carries intervals: Wilson 95% intervals for recall@k over
queries, and a deterministic percentile bootstrap 95% interval for MRR
over per-query reciprocal ranks (fixed seed and resample count, both
recorded in the JSON). Hit counts (for example 89/96) are reported next
to every recall figure, and configuration differences whose intervals
overlap are reported as observed ordering on this corpus, not as a
measured advantage.

The harness fails explicitly when Ollama is unreachable, the model is not
pulled, or the model digest cannot be read from the same server. It never
substitutes a fake or hash embedding; a run without a real model produces
no numbers.

### Minimum gate

For the recorded protocol only (corpus v2, `nomic-embed-text:latest`, its
task prefixes, the in-memory store) the harness enforces a minimum gate
and exits nonzero when any configuration falls below it: recall@1 at
least 0.875 (84/96), recall@3 at least 0.9375 (90/96), MRR at least
0.90. The thresholds keep the v1 proportions at the larger n. It is a
gross-breakage floor for this corpus and protocol, sized to allow a few
queries to flip while catching broken model wiring, chunking, prefixes,
or ranking. Passing it is not evidence of general retrieval quality, and
outside the recorded protocol the gate is reported as not applicable
rather than silently applied to another corpus, model, or store.

CI runs the harness offline checks (`--self-test` and
`--validate-corpus`: metric arithmetic, deduplication before truncation,
intervals, task prefixes, gate applicability, corpus shape and
provenance) in the Lua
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

Second model on the recorded store, and the recorded model on Qdrant
(a disposable container is enough; the harness creates and deletes its
own collections and fails explicitly when Qdrant is unreachable or its
version cannot be read):

```bash
ollama pull mxbai-embed-large:latest
native/.deps/lua-5.5.1/lua benchmarks/retrieval/evaluate.lua \
    --model mxbai-embed-large:latest --store memory \
    --output /tmp/retrieval-mxbai-memory.json

docker run -d --name aither-rag-eval-qdrant \
    -p 127.0.0.1:6333:6333 qdrant/qdrant:v1.20.3
native/.deps/lua-5.5.1/lua benchmarks/retrieval/evaluate.lua \
    --model nomic-embed-text:latest --store qdrant \
    --output /tmp/retrieval-nomic-qdrant.json
docker rm -f aither-rag-eval-qdrant
```

Offline checks that need no model:

```bash
native/.deps/lua-5.5.1/lua benchmarks/retrieval/evaluate.lua --self-test
native/.deps/lua-5.5.1/lua benchmarks/retrieval/evaluate.lua --validate-corpus
```

The JSON report logs the protocol series, corpus version, corpus SHA-256
and byte count, document and query counts, document character range,
model name, full model digest and details from `/api/tags`, Ollama server
version, base URL, task prefixes, store provenance (kind and similarity,
plus Qdrant server version, distance, exact-search flag, collection
prefix, and run id when Qdrant is the store), evaluated depth, gate
thresholds and per-configuration verdict, indexed entries, raw fetch
limit, embedding dimensions returned by the model, per-configuration
collection name and cleanup outcome, per-query rankings with scores and
both margins, and per-configuration summaries with hit counts and
intervals.
Raw result files are local artifacts; do not commit them. Record the
summary table here instead.

## Recorded run (series 2, corpus v2)

2026-12-25, maintainer machine (Ubuntu, Ollama 0.40.25), corpus v2
(SHA-256 `c1f622360601e9aa97c284b099e93c1e9122ed0bcb1b739bb8d87542d79c9d42`),
120 documents of 505 to 1275 characters, 96 queries, model
`nomic-embed-text:latest` (digest
`0a109f422b47e3a30ba2b10eca18548e944e8a23073ee3f3e947efcf3c45e59f`, 137M,
F16, 768 dimensions), task prefixes applied, in-memory store with cosine
similarity, evaluated depth 10 distinct sources after deduplication.
Two consecutive runs produced identical summaries and rankings. The
minimum gate passed in every configuration. Corpus v1 numbers (40
documents, 32 queries, recall@1 0.9688 and MRR 0.9844 in every
configuration) belong to the previous corpus and are not comparable
with the table below.

| Configuration | Indexed | recall@1 | recall@3 | recall@5 | recall@10 | MRR | Mean source margin | Min source margin | Mean raw margin |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `unchunked` | 120 | 0.9271 (89/96) | 0.9792 (94/96) | 0.9896 (95/96) | 1.0000 (96/96) | 0.9550 | 0.0746 | 0.0008 | 0.0746 |
| `chunk-600-80` | 236 | 0.9479 (91/96) | 0.9792 (94/96) | 0.9896 (95/96) | 0.9896 (95/96) | 0.9644 | 0.0752 | 0.0023 | 0.0673 |
| `chunk-280-40` | 402 | 0.9583 (92/96) | 1.0000 (96/96) | 1.0000 (96/96) | 1.0000 (96/96) | 0.9774 | 0.0663 | 0.0011 | 0.0363 |

Intervals at n = 96: recall@1 95% Wilson intervals are 0.8571 to 0.9642
(unchunked), 0.8838 to 0.9776 (`chunk-600-80`), and 0.8977 to 0.9837
(`chunk-280-40`); recall@3 intervals are 0.9272 to 0.9943, 0.9272 to
0.9943, and 0.9615 to 1.0000. MRR bootstrap intervals are 0.9194 to
0.9844, 0.9288 to 0.9922, and 0.9531 to 0.9948. The intervals overlap
across configurations, so the ordering in the table is what this corpus
and model produced, not a measured general advantage of smaller chunks.

Four queries missed the top rank in every configuration, all against
named near neighbours: MVCC and quorum intersection above vector clock,
snapshot isolation above serializable snapshot isolation, causal
consistency above Lamport timestamps, and the heartbeat detector above
the phi accrual detector. The gRPC deadlines query was the deepest miss,
at rank 10 unchunked and outside the evaluated depth under
`chunk-600-80`, while `chunk-280-40` placed it first. Smaller
chunks again narrowed the raw margin, because the runner-up raw entry is
usually another chunk of the winning document.

## Recorded runs: second model and second store (series 2, corpus v2)

2026-12-25, same maintainer machine and corpus bytes as above (SHA-256
`c1f622360601e9aa97c284b099e93c1e9122ed0bcb1b739bb8d87542d79c9d42`),
Ollama 0.40.25, identical protocol with one variable changed at a time.
The gate is not applicable outside the recorded protocol and is
reported as such in these runs; no threshold was applied to them.

Second model, recorded store: `mxbai-embed-large:latest` (digest
`468836162de7f81e041c43663fedbbba921dcea9b9fefea135685a39b2d83dd8`,
334M, F16, 1024 dimensions, 512-token context), no document prefix,
query prefix `Represent this sentence for searching relevant passages: `,
in-memory store with cosine similarity. Two consecutive runs produced
identical summaries and identical deduplicated rankings.

| Configuration | Indexed | recall@1 | recall@3 | recall@5 | recall@10 | MRR | Mean source margin | Min source margin | Mean raw margin |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `unchunked` | 120 | 0.9375 (90/96) | 0.9896 (95/96) | 1.0000 (96/96) | 1.0000 (96/96) | 0.9661 | 0.0814 | 0.0012 | 0.0814 |
| `chunk-600-80` | 236 | 0.9167 (88/96) | 0.9896 (95/96) | 1.0000 (96/96) | 1.0000 (96/96) | 0.9557 | 0.0784 | 0.0008 | 0.0664 |
| `chunk-280-40` | 402 | 0.9583 (92/96) | 1.0000 (96/96) | 1.0000 (96/96) | 1.0000 (96/96) | 0.9774 | 0.0808 | 0.0003 | 0.0427 |

Intervals at n = 96: recall@1 95% Wilson intervals are 0.8703 to 0.9710
(unchunked), 0.8441 to 0.9572 (`chunk-600-80`), and 0.8977 to 0.9837
(`chunk-280-40`); recall@3 intervals are 0.9433 to 0.9982, 0.9433 to
0.9982, and 0.9615 to 1.0000. MRR bootstrap intervals are 0.9375 to
0.9896, 0.9245 to 0.9818, and 0.9531 to 0.9948. Every recall@1 and MRR
interval overlaps the corresponding nomic-embed-text interval above, so
this corpus does not separate the two models; the ordering between them
per configuration (mxbai ahead unchunked, behind at `chunk-600-80`,
equal at `chunk-280-40`) is observed ordering, not a measured advantage
for either model.

Second store, recorded model: `nomic-embed-text:latest` (same digest
and prefixes as the recorded run) on Qdrant 1.20.3 (disposable
container, cosine collections, exact search), one fresh collection per
configuration, deleted after each configuration. Two consecutive runs
produced identical summaries and identical deduplicated rankings. Every
summary figure, including margins, reproduced the recorded in-memory
table exactly at the reported precision:

| Configuration | Indexed | recall@1 | recall@3 | recall@5 | recall@10 | MRR | Mean source margin | Min source margin | Mean raw margin |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `unchunked` | 120 | 0.9271 (89/96) | 0.9792 (94/96) | 0.9896 (95/96) | 1.0000 (96/96) | 0.9550 | 0.0746 | 0.0008 | 0.0746 |
| `chunk-600-80` | 236 | 0.9479 (91/96) | 0.9792 (94/96) | 0.9896 (95/96) | 0.9896 (95/96) | 0.9644 | 0.0752 | 0.0023 | 0.0673 |
| `chunk-280-40` | 402 | 0.9583 (92/96) | 1.0000 (96/96) | 1.0000 (96/96) | 1.0000 (96/96) | 0.9774 | 0.0663 | 0.0011 | 0.0363 |

That is the expected result when both stores rank the same embeddings
exactly by cosine: the store changed, the measurement did not. It
validates the Qdrant adapter path (indexing, payload, model filter,
exact search, deduplication inputs) against the in-memory ground truth
on this corpus. It says nothing about approximate HNSW search, which
this protocol deliberately bypasses, and nothing about PostgreSQL or
pgvector ranking, which remains unmeasured here.

The combination, mxbai-embed-large on Qdrant exact search, reproduced
the mxbai in-memory summaries at the reported precision in every
configuration. Per-query deduplicated rankings were identical except
one adjacent swap at ranks 6 and 7 in `chunk-280-40`, where the two
source scores differed by about 1e-7 in memory; Qdrant stores vectors
as float32, so ordering at that separation is storage precision, not a
ranking difference either store can claim.

## Limits

- 96 queries over 120 documents pin the figures down better than v1 did,
  and the intervals above still span several points of recall. This gate
  catches gross breakage (wrong model wiring, missing task prefixes,
  broken chunking, broken ranking) and little else.
- Two embedding models and two stores (in-memory and Qdrant exact
  search), English technical text only, authored for this evaluation
  rather than sampled from a production corpus. Nothing here measures
  other models, PostgreSQL or pgvector ranking, approximate HNSW
  search, metadata filters, long-form documents beyond 1275
  characters, or answer quality of a downstream chat model.
- Retrieving every indexed entry to deduplicate before truncation is an
  evaluation protocol for a 120-document corpus, not a production
  retrieval pattern.
- A near-saturated result is reported as measured; it is not evidence of
  general RAG quality, and no configuration is claimed better than
  another beyond this corpus, this model, and these intervals.
