//! Bounded background audit writer, adapted from Aether's core audit pipeline.

use std::sync::{
    atomic::{AtomicU64, Ordering},
    Arc,
};

use sqlx::SqlitePool;
use tokio::{sync::mpsc, task::JoinHandle};

use crate::storage::{insert_trace, Trace};

/// Owned metadata for transfer to the background SQLite writer.
#[derive(Debug)]
pub struct AuditEvent {
    pub request_id: String,
    pub started_at: String,
    pub bucket_utc: String,
    pub client: Option<String>,
    pub task_id: Option<String>,
    pub served_node: Option<String>,
    pub requested_model: Option<String>,
    pub served_model: Option<String>,
    pub engine_family: Option<String>,
    pub engine_version: Option<String>,
    pub protocol: String,
    pub streaming: bool,
    pub status_code: Option<i64>,
    pub prompt_tokens: Option<i64>,
    pub completion_tokens: Option<i64>,
    pub latency_ms: Option<i64>,
    pub ttft_ms: Option<i64>,
    pub error_type: Option<String>,
}

impl AuditEvent {
    fn trace(&self) -> Trace<'_> {
        Trace {
            request_id: &self.request_id,
            started_at: &self.started_at,
            bucket_utc: &self.bucket_utc,
            client: self.client.as_deref(),
            task_id: self.task_id.as_deref(),
            served_node: self.served_node.as_deref(),
            requested_model: self.requested_model.as_deref(),
            served_model: self.served_model.as_deref(),
            engine_family: self.engine_family.as_deref(),
            engine_version: self.engine_version.as_deref(),
            protocol: &self.protocol,
            streaming: self.streaming,
            status_code: self.status_code,
            prompt_tokens: self.prompt_tokens,
            completion_tokens: self.completion_tokens,
            latency_ms: self.latency_ms,
            ttft_ms: self.ttft_ms,
            error_type: self.error_type.as_deref(),
        }
    }
}

/// Counts events discarded at the queue and events rejected by SQLite.
#[derive(Clone, Default)]
pub struct Counters {
    pub dropped: Arc<AtomicU64>,
    pub lost: Arc<AtomicU64>,
}

/// Nonblocking producer for the audit writer.
#[derive(Clone)]
pub struct AuditSender {
    tx: mpsc::Sender<AuditEvent>,
    counters: Counters,
}

impl AuditSender {
    /// Submit a request record without waiting for storage.
    pub fn submit(&self, event: AuditEvent) {
        if self.tx.try_send(event).is_err() {
            self.counters.dropped.fetch_add(1, Ordering::Relaxed);
        }
    }
}

/// Start a bounded writer; dropping all senders drains its queue and stops it.
pub fn spawn(pool: SqlitePool, capacity: usize) -> (AuditSender, Counters, JoinHandle<()>) {
    assert!(capacity > 0, "audit queue capacity must be positive");
    let (tx, mut rx) = mpsc::channel::<AuditEvent>(capacity);
    let counters = Counters::default();
    let worker_counters = counters.clone();
    let task = tokio::spawn(async move {
        while let Some(event) = rx.recv().await {
            if let Err(error) = insert_trace(&pool, &event.trace()).await {
                worker_counters.lost.fetch_add(1, Ordering::Relaxed);
                tracing::error!(%error, "Flash audit record could not be persisted");
            }
        }
    });
    (
        AuditSender {
            tx,
            counters: counters.clone(),
        },
        counters,
        task,
    )
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::Ordering;

    use super::{spawn, AuditEvent, AuditSender, Counters};
    use sqlx::sqlite::SqlitePoolOptions;
    use tokio::sync::mpsc;

    fn event() -> AuditEvent {
        AuditEvent {
            request_id: "same".into(),
            started_at: "2026-12-20T12:15:00Z".into(),
            bucket_utc: "2026-12-20T12:00:00Z".into(),
            client: None,
            task_id: None,
            served_node: None,
            requested_model: None,
            served_model: None,
            engine_family: None,
            engine_version: None,
            protocol: "chat".into(),
            streaming: false,
            status_code: Some(200),
            prompt_tokens: None,
            completion_tokens: None,
            latency_ms: None,
            ttft_ms: None,
            error_type: None,
        }
    }

    #[test]
    fn full_and_closed_queues_increment_dropped_counter() {
        let (tx, rx) = mpsc::channel(1);
        let counters = Counters::default();
        let sender = AuditSender {
            tx,
            counters: counters.clone(),
        };
        sender.submit(event());
        sender.submit(event());
        drop(rx);
        sender.submit(event());
        assert_eq!(counters.dropped.load(Ordering::Relaxed), 2);
    }

    #[tokio::test]
    async fn writer_drains_and_reports_database_failures() {
        let pool = SqlitePoolOptions::new()
            .max_connections(1)
            .connect("sqlite::memory:")
            .await
            .unwrap();
        sqlx::migrate!("./migrations").run(&pool).await.unwrap();
        let (sender, counters, worker) = spawn(pool.clone(), 4);
        sender.submit(event());
        sender.submit(event());
        drop(sender);
        worker.await.unwrap();
        let (count,): (i64,) = sqlx::query_as("SELECT COUNT(*) FROM usage_traces")
            .fetch_one(&pool)
            .await
            .unwrap();
        assert_eq!(count, 1);
        assert_eq!(counters.lost.load(Ordering::Relaxed), 1);
        assert_eq!(counters.dropped.load(Ordering::Relaxed), 0);
    }
}
