-- Add key scopes, streaming indicator, and truthful decode-throughput rollups.
ALTER TABLE api_keys ADD COLUMN scope TEXT NOT NULL DEFAULT 'admin';

ALTER TABLE usage_traces ADD COLUMN streaming INTEGER NOT NULL DEFAULT 0;

-- Decode throughput tracks only successful streaming requests with measurable
-- decode duration (latency_ms - ttft_ms >= 50ms) and known completion_tokens > 0.
ALTER TABLE usage_hourly ADD COLUMN decode_tokens_sum INTEGER NOT NULL DEFAULT 0;
ALTER TABLE usage_hourly ADD COLUMN decode_duration_ms_sum INTEGER NOT NULL DEFAULT 0;
ALTER TABLE usage_hourly ADD COLUMN decode_samples INTEGER NOT NULL DEFAULT 0;
