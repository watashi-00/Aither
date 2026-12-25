# Retrieval quality evaluation

Minimum retrieval quality check for the Aither Runtime: a small versioned
corpus, a real embedding model, and recall@k / MRR measured through the
Runtime's own `index_documents` and `retrieve` operations. This is a smoke
level quality gate, not a general retrieval benchmark.

## Corpus

`corpus.json` version 1 holds 40 short technical documents and 32 queries.
Each query has exactly one expected source document. Eight documents are
distractors with no query, and several topics have near neighbours on
purpose (MVCC against snapshot isolation, circuit breaker against retry
backoff, BM25 against inverted index), so ranking has to separate related
topics rather than unrelated ones. Queries are paraphrases and distinction
questions, not copies of document sentences.

Changing documents or queries changes the measurement. Bump the corpus
version when either changes and record a fresh run; numbers across corpus
versions are not comparable.

## Protocol

Every configuration runs the identical protocol: same corpus, same queries,
same embedding model, same in-memory VectorStore with cosine similarity,
same raw result limit of 10. Only chunking changes:

| Configuration | Chunking |
| --- | --- |
| `unchunked` | none, one entry per document |
| `chunk-600-80` | `max_chars = 600`, `overlap_chars = 80` |
| `chunk-280-40` | `max_chars = 280`, `overlap_chars = 40` |

Rankings are deduplicated by source document id, keeping the best rank, so
chunked configurations cannot fill the ranking with chunks of one document.
Recall@k is the fraction of queries whose expected document is in the top k
deduplicated results (one relevant document per query, so recall@k is the
hit rate at k). MRR is the mean reciprocal rank of the expected document.
The harness also logs the top-1 score margin over the runner-up per query,
because recall alone saturates on a corpus this small.

The harness fails explicitly when Ollama is unreachable or the model is not
pulled. It never substitutes a fake or hash embedding; a run without a real
model produces no numbers.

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
    --model nomic-embed-text:latest --limit 10 \
    --output /tmp/retrieval-result.json
```

Offline checks that need no model:

```bash
native/.deps/lua-5.5.1/lua benchmarks/retrieval/evaluate.lua --self-test
native/.deps/lua-5.5.1/lua benchmarks/retrieval/evaluate.lua --validate-corpus
```

The JSON report logs corpus version, document and query counts, model,
base URL, raw limit, indexed entries, embedding dimensions returned by the
model, per-query rankings with scores, and per-configuration summaries.
Raw result files are local artifacts; do not commit them. Record the
summary table here instead.

## Recorded run

2026-12-24, maintainer machine (Ubuntu, Ollama 0.40.25), corpus v1,
40 documents, 32 queries, model `nomic-embed-text:latest`
(digest `0a109f422b47`, 137M, F16, 768 dimensions), in-memory store with
cosine similarity, raw limit 10. Two consecutive runs produced identical
summaries and rankings.

| Configuration | Indexed | recall@1 | recall@3 | recall@5 | recall@10 | MRR | Mean top-1 margin | Min top-1 margin |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `unchunked` | 40 | 0.9688 | 1.0000 | 1.0000 | 1.0000 | 0.9844 | 0.1085 | 0.0120 |
| `chunk-600-80` | 64 | 0.9688 | 1.0000 | 1.0000 | 1.0000 | 0.9844 | 0.1088 | 0.0082 |
| `chunk-280-40` | 119 | 0.9688 | 1.0000 | 1.0000 | 1.0000 | 0.9844 | 0.1034 | 0.0029 |

Each configuration missed the top rank on exactly one query, and chunking
changed which one: unchunked and `chunk-600-80` ranked MVCC above the
expected vector-clock document for the concurrent-versions query, while
`chunk-280-40` answered that query correctly and instead ranked MVCC above
snapshot isolation for the write-skew query, with the smallest margin of
the run (0.0029). On this corpus chunking neither helped nor hurt recall;
smaller chunks narrowed the average top-1 margin.

## Limits

- 32 queries over 40 short documents saturate quickly: recall@3 is already
  1.0000 in every configuration, so this gate catches gross breakage
  (wrong model wiring, broken chunking, broken ranking) and little else.
- One embedding model, one store, English technical text only. Nothing here
  measures other models, PostgreSQL or Qdrant ranking, metadata filters,
  long documents, or answer quality of a downstream chat model.
- Documents are 600 to 800 bytes, so chunking configurations differ less
  than they would on real long-form corpora.
- A saturated or near-saturated result is reported as measured; it is not
  evidence of general RAG quality.
