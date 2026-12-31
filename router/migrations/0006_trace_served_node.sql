-- Track which Aether Flash node ("local" or paired peer name) served each trace.
ALTER TABLE usage_traces ADD COLUMN served_node TEXT;
CREATE INDEX IF NOT EXISTS idx_usage_traces_served_node ON usage_traces(served_node);
