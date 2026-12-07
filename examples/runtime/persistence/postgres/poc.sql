CREATE EXTENSION IF NOT EXISTS vector;
CREATE SCHEMA IF NOT EXISTS aither_poc;
SET search_path TO aither_poc, public;

CREATE TABLE IF NOT EXISTS sessions (
    session_id text PRIMARY KEY,
    next_turn_index bigint NOT NULL DEFAULT 1 CHECK (next_turn_index > 0),
    created_at timestamptz NOT NULL DEFAULT transaction_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT transaction_timestamp()
);

CREATE TABLE IF NOT EXISTS session_turns (
    session_id text NOT NULL REFERENCES sessions(session_id) ON DELETE CASCADE,
    turn_id text NOT NULL,
    turn_index bigint NOT NULL CHECK (turn_index > 0),
    user_message jsonb NOT NULL,
    assistant_message jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT transaction_timestamp(),
    PRIMARY KEY (session_id, turn_id),
    UNIQUE (session_id, turn_index),
    CHECK (user_message->>'role' = 'user'),
    CHECK (assistant_message->>'role' = 'assistant')
);

CREATE TABLE IF NOT EXISTS session_turn_keys (
    session_id text NOT NULL REFERENCES sessions(session_id) ON DELETE CASCADE,
    turn_id text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT transaction_timestamp(),
    PRIMARY KEY (session_id, turn_id)
);

CREATE INDEX IF NOT EXISTS session_turns_history_idx
    ON session_turns (session_id, turn_index DESC);

CREATE OR REPLACE FUNCTION append_turn(
    p_session_id text,
    p_turn_id text,
    p_user_message jsonb,
    p_assistant_message jsonb,
    p_max_turns integer
) RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    v_turn_index bigint;
    v_inserted_rows integer;
BEGIN
    IF p_session_id IS NULL OR btrim(p_session_id) = ''
        OR p_turn_id IS NULL OR btrim(p_turn_id) = '' THEN
        RAISE EXCEPTION 'session_id and turn_id must be non-empty';
    END IF;
    IF p_max_turns IS NULL OR p_max_turns <= 0 THEN
        RAISE EXCEPTION 'max_turns must be positive';
    END IF;

    INSERT INTO sessions (session_id)
    VALUES (p_session_id)
    ON CONFLICT (session_id) DO NOTHING;

    SELECT next_turn_index
    INTO v_turn_index
    FROM sessions
    WHERE session_id = p_session_id
    FOR UPDATE;

    INSERT INTO session_turn_keys (session_id, turn_id)
    VALUES (p_session_id, p_turn_id)
    ON CONFLICT (session_id, turn_id) DO NOTHING;

    GET DIAGNOSTICS v_inserted_rows = ROW_COUNT;
    IF v_inserted_rows = 0 THEN
        RETURN;
    END IF;

    INSERT INTO session_turns (
        session_id,
        turn_id,
        turn_index,
        user_message,
        assistant_message
    )
    VALUES (
        p_session_id,
        p_turn_id,
        v_turn_index,
        p_user_message,
        p_assistant_message
    );

    UPDATE sessions
    SET next_turn_index = next_turn_index + 1,
        updated_at = clock_timestamp()
    WHERE session_id = p_session_id;

    DELETE FROM session_turns
    WHERE session_id = p_session_id
        AND turn_index <= v_turn_index - p_max_turns;
END;
$$;

CREATE TABLE IF NOT EXISTS vector_documents (
    document_id text PRIMARY KEY,
    document_text text NOT NULL,
    metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
    embedding_model text NOT NULL CHECK (btrim(embedding_model) <> ''),
    dimensions integer NOT NULL CHECK (dimensions = 3),
    embedding vector(3) NOT NULL,
    CHECK (dimensions = vector_dims(embedding))
);

CREATE INDEX IF NOT EXISTS vector_documents_embedding_hnsw_idx
    ON vector_documents USING hnsw (embedding vector_cosine_ops);

SELECT append_turn(
    'poc-session',
    'turn-1',
    '{"role":"user","content":"first"}'::jsonb,
    '{"role":"assistant","content":"one"}'::jsonb,
    2
);
SELECT append_turn(
    'poc-session',
    'turn-1',
    '{"role":"user","content":"first"}'::jsonb,
    '{"role":"assistant","content":"one"}'::jsonb,
    2
);
SELECT append_turn(
    'poc-session',
    'turn-2',
    '{"role":"user","content":"second"}'::jsonb,
    '{"role":"assistant","content":"two"}'::jsonb,
    2
);
SELECT append_turn(
    'poc-session',
    'turn-3',
    '{"role":"user","content":"third"}'::jsonb,
    '{"role":"assistant","content":"three"}'::jsonb,
    2
);
SELECT append_turn(
    'poc-session',
    'turn-1',
    '{"role":"user","content":"first"}'::jsonb,
    '{"role":"assistant","content":"one"}'::jsonb,
    2
);

DO $$
BEGIN
    IF (SELECT count(*) FROM session_turns WHERE session_id = 'poc-session') <> 2
        OR (SELECT min(turn_index) FROM session_turns WHERE session_id = 'poc-session') <> 2 THEN
        RAISE EXCEPTION 'session max-turn retention check failed';
    END IF;
END;
$$;

INSERT INTO vector_documents (
    document_id,
    document_text,
    metadata,
    embedding_model,
    dimensions,
    embedding
)
VALUES
    ('doc-1', 'near the query', '{"source":"poc"}', 'poc-model', 3, '[1,0,0]'),
    ('doc-2', 'far from the query', '{"source":"poc"}', 'poc-model', 3, '[0,1,0]')
ON CONFLICT (document_id) DO UPDATE
SET document_text = EXCLUDED.document_text,
    metadata = EXCLUDED.metadata,
    embedding_model = EXCLUDED.embedding_model,
    dimensions = EXCLUDED.dimensions,
    embedding = EXCLUDED.embedding;

DO $$
BEGIN
    IF (
        SELECT document_id
        FROM vector_documents
        ORDER BY embedding <=> '[1,0,0]'::vector
        LIMIT 1
    ) <> 'doc-1' THEN
        RAISE EXCEPTION 'vector nearest-neighbor check failed';
    END IF;
END;
$$;

DELETE FROM vector_documents
WHERE document_id = ANY (ARRAY['doc-1', 'missing-doc']);

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM vector_documents WHERE document_id = 'doc-1') THEN
        RAISE EXCEPTION 'vector delete check failed';
    END IF;
END;
$$;

DELETE FROM session_turns WHERE session_id = 'poc-session';
DELETE FROM sessions WHERE session_id = 'poc-session';
