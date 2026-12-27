-- Unknown usage and timings remain NULL rather than being counted as zero.
CREATE TABLE settings (
    key TEXT PRIMARY KEY NOT NULL,
    value_json TEXT NOT NULL,
    updated_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE TABLE usage_traces (
    request_id TEXT PRIMARY KEY NOT NULL,
    started_at TEXT NOT NULL,
    client TEXT,
    requested_model TEXT,
    served_model TEXT,
    engine_family TEXT,
    engine_version TEXT,
    protocol TEXT NOT NULL,
    status_code INTEGER,
    prompt_tokens INTEGER,
    completion_tokens INTEGER,
    latency_ms INTEGER,
    ttft_ms INTEGER,
    error_type TEXT
);
CREATE INDEX usage_traces_started_at ON usage_traces(started_at DESC);

CREATE TABLE usage_hourly (
    bucket_utc TEXT NOT NULL,
    model TEXT NOT NULL,
    client TEXT NOT NULL,
    requests INTEGER NOT NULL DEFAULT 0,
    errors INTEGER NOT NULL DEFAULT 0,
    prompt_tokens INTEGER NOT NULL DEFAULT 0,
    completion_tokens INTEGER NOT NULL DEFAULT 0,
    known_usage_requests INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (bucket_utc, model, client)
);
