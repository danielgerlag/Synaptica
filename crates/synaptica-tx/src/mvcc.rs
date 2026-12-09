use crate::transaction::{Transaction, TxError, TxResult, TxState};
use parking_lot::RwLock;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use synaptica_storage::mvcc::{MvccStore, TimestampOracle};

/// MVCC transaction manager with optimistic concurrency control.
///
/// Protocol invariants (verified in `tla/MvccSnapshotIsolation.tla`):
/// - Transactions snapshot `last_committed_ts` (advanced only after the atomic
///   RocksDB WriteBatch completes) so in-flight commits are never visible.
/// - Active transaction snapshots are tracked to bound `committed_writes` GC,
///   preserving First-Committer-Wins for long-running transactions.
/// - `batch_write_at` persists `TS_ORACLE_KEY` atomically inside each commit's
///   WriteBatch so crash recovery never reuses a committed timestamp.
pub struct TransactionManager {
    store: Arc<MvccStore>,
    ts_oracle: Arc<TimestampOracle>,
    next_tx_id: AtomicU64,
    /// Highest durably committed timestamp; readers snapshot this value.
    last_committed_ts: AtomicU64,
    /// Tracks committed transactions and their write keys for conflict detection.
    /// Maps commit_ts → list of (cf_name, key) that were written.
    committed_writes: RwLock<HashMap<u64, Vec<(String, Vec<u8>)>>>,
    /// Active transaction registry: tx_id → snapshot_ts.
    active_snapshots: Arc<RwLock<HashMap<u64, u64>>>,
    /// Last applied manual/automatic GC watermark.
    gc_watermark: RwLock<u64>,
}

impl TransactionManager {
    pub fn new(store: Arc<MvccStore>, ts_oracle: Arc<TimestampOracle>) -> Self {
        let initial_committed = ts_oracle.current().saturating_sub(1);
        Self {
            store,
            ts_oracle,
            next_tx_id: AtomicU64::new(1),
            last_committed_ts: AtomicU64::new(initial_committed),
            committed_writes: RwLock::new(HashMap::new()),
            active_snapshots: Arc::new(RwLock::new(HashMap::new())),
            gc_watermark: RwLock::new(0),
        }
    }

    /// Safe GC watermark: the minimum `snapshot_ts` across all active transactions,
    /// or `last_committed_ts` if no transactions are active.
    pub fn safe_gc_watermark(&self) -> u64 {
        let active = self.active_snapshots.read();
        active
            .values()
            .copied()
            .min()
            .unwrap_or_else(|| self.last_committed_ts.load(Ordering::Acquire))
    }

    /// Begin a new transaction with a consistent snapshot at `last_committed_ts`.
    pub fn begin(&self) -> Transaction {
        let tx_id = self.next_tx_id.fetch_add(1, Ordering::SeqCst);
        // Hold shared lock on committed_writes while registering the snapshot so
        // concurrent commit GC cannot prune entries newer than this snapshot_ts.
        let _cw_guard = self.committed_writes.read();
        let snapshot_ts = self.last_committed_ts.load(Ordering::Acquire);
        self.active_snapshots.write().insert(tx_id, snapshot_ts);
        drop(_cw_guard);

        Transaction::new(
            tx_id,
            snapshot_ts,
            self.store.clone(),
            self.active_snapshots.clone(),
        )
    }

    /// Commit a transaction: validate no conflicts, then apply writes atomically.
    pub fn commit(&self, tx: &mut Transaction) -> TxResult<u64> {
        match tx.state {
            TxState::Active => {}
            TxState::Committed => return Err(TxError::AlreadyCommitted),
            TxState::RolledBack => return Err(TxError::AlreadyRolledBack),
        }

        // Hold write lock for the entire conflict check + commit to prevent TOCTOU races
        let mut cw = self.committed_writes.write();

        // Inline conflict check: did any concurrent transaction commit writes
        // to keys in our write set since our snapshot?
        let write_keys: std::collections::HashSet<(&str, &[u8])> = tx
            .write_set()
            .iter()
            .map(|w| (w.cf_name.as_str(), w.key.as_slice()))
            .collect();

        if !write_keys.is_empty() {
            for (&commit_ts, keys) in cw.iter() {
                if commit_ts > tx.snapshot_ts {
                    for (cf, key) in keys {
                        if write_keys.contains(&(cf.as_str(), key.as_slice())) {
                            return Err(TxError::WriteConflict);
                        }
                    }
                }
            }
        }

        // Get commit timestamp
        let commit_ts = self.ts_oracle.next();

        // Apply all buffered writes + TS_ORACLE_KEY atomically via WriteBatch
        let writes: Vec<(&str, &[u8], Option<&[u8]>)> = tx
            .write_set()
            .iter()
            .map(|w| (w.cf_name.as_str(), w.key.as_slice(), w.value.as_deref()))
            .collect();
        self.store.batch_write_at(&writes, commit_ts)?;

        // Expose the newly durable commit timestamp to future snapshots
        self.last_committed_ts.store(commit_ts, Ordering::Release);

        // Record committed writes for future conflict detection
        let committed_keys: Vec<(String, Vec<u8>)> = tx
            .write_set()
            .iter()
            .map(|w| (w.cf_name.clone(), w.key.clone()))
            .collect();
        cw.insert(commit_ts, committed_keys);

        // Unregister this transaction before computing the safe GC watermark
        self.active_snapshots.write().remove(&tx.id);

        // Auto-GC: prune entries at or below safe_gc_watermark so active
        // transactions never lose conflict history.
        const GC_THRESHOLD: usize = 10_000;
        if cw.len() > GC_THRESHOLD {
            let safe_watermark = self.safe_gc_watermark();
            let target = commit_ts.saturating_sub(GC_THRESHOLD as u64).min(safe_watermark);
            cw.retain(|&ts, _| ts > target);
            *self.gc_watermark.write() = target;
        }

        drop(cw);

        tx.state = TxState::Committed;
        Ok(commit_ts)
    }

    /// Rollback a transaction, discarding all buffered writes.
    pub fn rollback(&self, tx: &mut Transaction) -> TxResult<()> {
        if tx.state != TxState::Active {
            return Err(TxError::NotActive);
        }
        self.active_snapshots.write().remove(&tx.id);
        tx.state = TxState::RolledBack;
        Ok(())
    }

    /// Clean up old committed write records up to `watermark`, clamped by the
    /// oldest active transaction's snapshot so First-Committer-Wins is preserved.
    pub fn gc_committed_writes(&self, watermark: u64) {
        let mut cw = self.committed_writes.write();
        let effective = watermark.min(self.safe_gc_watermark());
        cw.retain(|&ts, _| ts > effective);
        *self.gc_watermark.write() = effective;
    }

    /// Get a read-only snapshot at the latest durably committed timestamp.
    pub fn snapshot(&self) -> Snapshot {
        let ts = self.last_committed_ts.load(Ordering::Acquire);
        Snapshot {
            ts,
            store: self.store.clone(),
        }
    }
}

/// A read-only snapshot for consistent reads without a full transaction.
pub struct Snapshot {
    pub ts: u64,
    store: Arc<MvccStore>,
}

impl Snapshot {
    pub fn get(&self, cf_name: &str, key: &[u8]) -> TxResult<Option<Vec<u8>>> {
        Ok(self.store.get_at(cf_name, key, self.ts)?)
    }

    pub fn prefix_scan(&self, cf_name: &str, prefix: &[u8]) -> TxResult<Vec<(Vec<u8>, Vec<u8>)>> {
        Ok(self.store.prefix_scan_at(cf_name, prefix, self.ts)?)
    }
}
