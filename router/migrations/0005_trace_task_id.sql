-- Associate delegated Aether Flash background task IDs with individual usage traces.
ALTER TABLE usage_traces ADD COLUMN task_id TEXT;
CREATE INDEX IF NOT EXISTS idx_usage_traces_task_id ON usage_traces(task_id);
