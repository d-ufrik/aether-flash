-- Coverage is separate from requests: a missing sample is not zero duration.
ALTER TABLE usage_hourly ADD COLUMN latency_sum_ms INTEGER NOT NULL DEFAULT 0;
ALTER TABLE usage_hourly ADD COLUMN latency_samples INTEGER NOT NULL DEFAULT 0;
ALTER TABLE usage_hourly ADD COLUMN ttft_sum_ms INTEGER NOT NULL DEFAULT 0;
ALTER TABLE usage_hourly ADD COLUMN ttft_samples INTEGER NOT NULL DEFAULT 0;

-- Backfill only surviving trace samples. Previously pruned traces cannot be
-- reconstructed from the old rollup; their coverage therefore remains unknown.
UPDATE usage_hourly AS h
SET latency_sum_ms = t.latency_sum_ms,
    latency_samples = t.latency_samples,
    ttft_sum_ms = t.ttft_sum_ms,
    ttft_samples = t.ttft_samples
FROM (
    SELECT strftime('%Y-%m-%dT%H:00:00Z', started_at) AS bucket,
           COALESCE(requested_model, '') AS model,
           COALESCE(client, '') AS client,
           COALESCE(SUM(CASE WHEN latency_ms >= 0 THEN latency_ms END), 0) AS latency_sum_ms,
           COUNT(CASE WHEN latency_ms >= 0 THEN 1 END) AS latency_samples,
           COALESCE(SUM(CASE WHEN ttft_ms >= 0 THEN ttft_ms END), 0) AS ttft_sum_ms,
           COUNT(CASE WHEN ttft_ms >= 0 THEN 1 END) AS ttft_samples
    FROM usage_traces
    GROUP BY bucket, COALESCE(requested_model, ''), COALESCE(client, '')
) AS t
WHERE h.bucket_utc = t.bucket AND h.model = t.model AND h.client = t.client;
