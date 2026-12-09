use crate::partition::PartitionId;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::io::Write;
use std::sync::Arc;
use thiserror::Error;

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

/// Unique identifier for a distributed transaction.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DistributedTxId(pub String);

/// States a distributed transaction passes through during 2PC.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum DistributedTxState {
    Initiated,
    Preparing,
    Prepared,
    Committing,
    Committed,
    Aborting,
    Aborted,
}

/// Errors that can occur during distributed transaction coordination.
#[derive(Debug, Error)]
pub enum DistributedTxError {
    #[error("participant failed: {0:?}")]
    ParticipantFailed(PartitionId),

    #[error("timeout waiting for participant response")]
    Timeout,

    #[error("transaction already committed")]
    AlreadyCommitted,

    #[error("transaction already aborted")]
    AlreadyAborted,

    #[error("coordinator failed")]
    CoordinatorFailed,

    #[error("WAL persistence failed: {0}")]
    WalError(String),
}

// ---------------------------------------------------------------------------
// ParticipantHandle – abstract interface to partition participants
// ---------------------------------------------------------------------------

/// Abstract interface for communicating with a partition participant in 2PC.
pub trait ParticipantHandle: Send + Sync {
    /// Phase 1: ask the participant to prepare. Returns `true` if it votes YES.
    fn prepare(&self, tx_id: &DistributedTxId) -> Result<bool, DistributedTxError>;

    /// Phase 2 (commit path): tell the participant to commit.
    fn commit(&self, tx_id: &DistributedTxId) -> Result<(), DistributedTxError>;

    /// Phase 2 (abort path): tell the participant to abort.
    fn abort(&self, tx_id: &DistributedTxId) -> Result<(), DistributedTxError>;
}

// ---------------------------------------------------------------------------
// DistributedTxLog – WAL for 2PC decisions
// ---------------------------------------------------------------------------

/// Entry types persisted in the 2PC decision log.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum LogEntry {
    Prepare {
        tx_id: DistributedTxId,
        participants: Vec<PartitionId>,
    },
    Commit {
        tx_id: DistributedTxId,
    },
    Abort {
        tx_id: DistributedTxId,
    },
    Complete {
        tx_id: DistributedTxId,
    },
}

/// Write-ahead log for 2PC decisions.
///
/// Ensures crash recovery: if the coordinator crashes after prepare but before
/// commit/abort, we can determine the outcome on recovery.
#[derive(Debug)]
pub struct DistributedTxLog {
    entries: Vec<LogEntry>,
    wal_file: Option<std::fs::File>,
}

impl Default for DistributedTxLog {
    fn default() -> Self {
        Self {
            entries: Vec::new(),
            wal_file: None,
        }
    }
}

impl DistributedTxLog {
    pub fn new() -> Self {
        Self::default()
    }

    /// Create a persistent WAL backed by a file.
    pub fn with_path(path: impl AsRef<std::path::Path>) -> std::io::Result<Self> {
        let file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)?;
        Ok(Self {
            entries: Vec::new(),
            wal_file: Some(file),
        })
    }

    /// Recover entries from a WAL file.
    pub fn recover_from_file(path: impl AsRef<std::path::Path>) -> std::io::Result<Self> {
        let contents = std::fs::read_to_string(&path)?;
        let mut entries = Vec::new();
        for line in contents.lines() {
            if let Ok(entry) = serde_json::from_str::<LogEntry>(line) {
                entries.push(entry);
            }
        }
        let file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)?;
        Ok(Self {
            entries,
            wal_file: Some(file),
        })
    }

    fn persist_entry(&mut self, entry: &LogEntry) -> std::io::Result<()> {
        if let Some(ref mut file) = self.wal_file {
            let json = serde_json::to_string(entry)
                .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
            writeln!(file, "{}", json)?;
            file.sync_data()?; // sync to disk for durability
        }
        Ok(())
    }

    /// Record that we are entering the prepare phase for `tx_id`.
    pub fn log_prepare(
        &mut self,
        tx_id: &DistributedTxId,
        participants: &[PartitionId],
    ) -> std::io::Result<()> {
        let entry = LogEntry::Prepare {
            tx_id: tx_id.clone(),
            participants: participants.to_vec(),
        };
        self.persist_entry(&entry)?;
        self.entries.push(entry);
        Ok(())
    }

    /// Record the commit decision for `tx_id`.
    pub fn log_commit(&mut self, tx_id: &DistributedTxId) -> std::io::Result<()> {
        let entry = LogEntry::Commit {
            tx_id: tx_id.clone(),
        };
        self.persist_entry(&entry)?;
        self.entries.push(entry);
        Ok(())
    }

    /// Record the abort decision for `tx_id`.
    pub fn log_abort(&mut self, tx_id: &DistributedTxId) -> std::io::Result<()> {
        let entry = LogEntry::Abort {
            tx_id: tx_id.clone(),
        };
        self.persist_entry(&entry)?;
        self.entries.push(entry);
        Ok(())
    }

    /// Record that all participants acknowledged the final commit/abort decision.
    pub fn log_complete(&mut self, tx_id: &DistributedTxId) -> std::io::Result<()> {
        let entry = LogEntry::Complete {
            tx_id: tx_id.clone(),
        };
        self.persist_entry(&entry)?;
        self.entries.push(entry);
        Ok(())
    }

    /// Reconstruct per-transaction coordinator state from the WAL entries
    /// (matches `CoordinatorRecover` in `tla/TwoPhaseCommit.tla`).
    pub fn reconstruct_states(&self) -> HashMap<DistributedTxId, (DistributedTxState, Vec<PartitionId>)> {
        let mut records: HashMap<DistributedTxId, (DistributedTxState, Vec<PartitionId>)> =
            HashMap::new();
        for entry in &self.entries {
            match entry {
                LogEntry::Prepare {
                    tx_id,
                    participants,
                } => {
                    records
                        .entry(tx_id.clone())
                        .or_insert_with(|| (DistributedTxState::Preparing, participants.clone()));
                }
                LogEntry::Commit { tx_id } => {
                    records
                        .entry(tx_id.clone())
                        .and_modify(|(state, _)| *state = DistributedTxState::Committing)
                        .or_insert_with(|| (DistributedTxState::Committing, Vec::new()));
                }
                LogEntry::Abort { tx_id } => {
                    records
                        .entry(tx_id.clone())
                        .and_modify(|(state, _)| *state = DistributedTxState::Aborting)
                        .or_insert_with(|| (DistributedTxState::Aborting, Vec::new()));
                }
                LogEntry::Complete { tx_id } => {
                    if let Some((state, _)) = records.get_mut(tx_id) {
                        *state = match state {
                            DistributedTxState::Committing | DistributedTxState::Committed => {
                                DistributedTxState::Committed
                            }
                            _ => DistributedTxState::Aborted,
                        };
                    }
                }
            }
        }
        records
    }

    /// Return transaction IDs that have a prepare record but no commit/abort
    /// (i.e. in-doubt transactions that need resolution after a crash).
    pub fn in_doubt_transactions(&self) -> Vec<DistributedTxId> {
        let mut prepared: HashMap<DistributedTxId, bool> = HashMap::new();
        for entry in &self.entries {
            match entry {
                LogEntry::Prepare { tx_id, .. } => {
                    prepared.entry(tx_id.clone()).or_insert(true);
                }
                LogEntry::Commit { tx_id }
                | LogEntry::Abort { tx_id }
                | LogEntry::Complete { tx_id } => {
                    prepared.insert(tx_id.clone(), false);
                }
            }
        }
        prepared
            .into_iter()
            .filter_map(|(id, in_doubt)| if in_doubt { Some(id) } else { None })
            .collect()
    }

    pub fn entries(&self) -> &[LogEntry] {
        &self.entries
    }
}

// ---------------------------------------------------------------------------
// TwoPhaseCoordinator
// ---------------------------------------------------------------------------

/// Internal bookkeeping for a single distributed transaction.
struct TxRecord {
    state: DistributedTxState,
    participants: Vec<PartitionId>,
}

/// Coordinator that drives the two-phase commit protocol across partitions.
pub struct TwoPhaseCoordinator {
    next_id: Mutex<u64>,
    transactions: Mutex<HashMap<DistributedTxId, TxRecord>>,
    log: Mutex<DistributedTxLog>,
    participants: HashMap<PartitionId, Arc<dyn ParticipantHandle>>,
}

impl TwoPhaseCoordinator {
    pub fn new(participants: HashMap<PartitionId, Arc<dyn ParticipantHandle>>) -> Self {
        Self::with_log(participants, DistributedTxLog::new())
    }

    /// Create a coordinator backed by an existing or recovered WAL, hydrating
    /// in-memory transaction records from durable WAL entries.
    pub fn with_log(
        participants: HashMap<PartitionId, Arc<dyn ParticipantHandle>>,
        log: DistributedTxLog,
    ) -> Self {
        let mut max_id = 0u64;
        let mut transactions = HashMap::new();
        for (tx_id, (state, tx_participants)) in log.reconstruct_states() {
            if let Some(num) = tx_id
                .0
                .strip_prefix("dtx-")
                .and_then(|s| s.parse::<u64>().ok())
            {
                max_id = max_id.max(num);
            }
            transactions.insert(
                tx_id,
                TxRecord {
                    state,
                    participants: tx_participants,
                },
            );
        }

        Self {
            next_id: Mutex::new(max_id + 1),
            transactions: Mutex::new(transactions),
            log: Mutex::new(log),
            participants,
        }
    }

    /// Start a new distributed transaction and return its unique ID.
    pub fn begin_distributed_tx(&self) -> DistributedTxId {
        let mut next = self.next_id.lock();
        let id = DistributedTxId(format!("dtx-{}", *next));
        *next += 1;

        self.transactions.lock().insert(
            id.clone(),
            TxRecord {
                state: DistributedTxState::Initiated,
                participants: Vec::new(),
            },
        );
        id
    }

    /// Phase 1 – ask every participant to prepare.
    ///
    /// Returns `Ok(true)` if all participants voted YES, `Ok(false)` if any
    /// voted NO (the caller should then call `abort`).
    pub fn prepare(
        &self,
        tx_id: &DistributedTxId,
        participant_ids: Vec<PartitionId>,
    ) -> Result<bool, DistributedTxError> {
        // Serialize WAL prepare persistence with the state transition (lock order: transactions -> log)
        {
            let mut txns = self.transactions.lock();
            let record = txns
                .get_mut(tx_id)
                .ok_or(DistributedTxError::CoordinatorFailed)?;
            match record.state {
                DistributedTxState::Initiated => {}
                DistributedTxState::Committed => return Err(DistributedTxError::AlreadyCommitted),
                DistributedTxState::Aborted => return Err(DistributedTxError::AlreadyAborted),
                _ => return Err(DistributedTxError::CoordinatorFailed),
            }
            self.log
                .lock()
                .log_prepare(tx_id, &participant_ids)
                .map_err(|e| DistributedTxError::WalError(e.to_string()))?;
            record.state = DistributedTxState::Preparing;
            record.participants = participant_ids.clone();
        }

        // Contact each participant
        let mut all_yes = true;
        for pid in &participant_ids {
            let handle = self
                .participants
                .get(pid)
                .ok_or_else(|| DistributedTxError::ParticipantFailed(pid.clone()))?;

            match handle.prepare(tx_id) {
                Ok(true) => {}
                Ok(false) => {
                    all_yes = false;
                    break;
                }
                Err(e) => return Err(e),
            }
        }

        // Transition to Prepared (or stay for abort path)
        {
            let mut txns = self.transactions.lock();
            let record = txns.get_mut(tx_id).unwrap();
            record.state = if all_yes {
                DistributedTxState::Prepared
            } else {
                DistributedTxState::Preparing
            };
        }

        Ok(all_yes)
    }

    /// Phase 2 (commit) – tell all prepared participants to commit.
    ///
    /// Serializes durable WAL logging with the `Prepared -> Committing` state
    /// transition so concurrent retries cannot deliver Commit before the
    /// decision is synced to disk (see `tla/TwoPhaseCommit.tla`).
    pub fn commit(&self, tx_id: &DistributedTxId) -> Result<(), DistributedTxError> {
        let participant_ids: Vec<PartitionId>;
        {
            let mut txns = self.transactions.lock();
            let record = txns
                .get_mut(tx_id)
                .ok_or(DistributedTxError::CoordinatorFailed)?;
            match record.state {
                DistributedTxState::Prepared => {
                    // Persist Commit durably BEFORE exposing Committing state
                    self.log
                        .lock()
                        .log_commit(tx_id)
                        .map_err(|e| DistributedTxError::WalError(e.to_string()))?;
                    record.state = DistributedTxState::Committing;
                }
                DistributedTxState::Committing => {}
                DistributedTxState::Committed => return Err(DistributedTxError::AlreadyCommitted),
                DistributedTxState::Aborting | DistributedTxState::Aborted => {
                    return Err(DistributedTxError::AlreadyAborted);
                }
                DistributedTxState::Initiated | DistributedTxState::Preparing => {
                    return Err(DistributedTxError::CoordinatorFailed);
                }
            }
            participant_ids = record.participants.clone();
        }

        for pid in &participant_ids {
            let handle = self
                .participants
                .get(pid)
                .ok_or_else(|| DistributedTxError::ParticipantFailed(pid.clone()))?;
            handle.commit(tx_id)?;
        }

        // All participants acknowledged commit; persist Complete before marking Committed
        {
            let mut txns = self.transactions.lock();
            self.log
                .lock()
                .log_complete(tx_id)
                .map_err(|e| DistributedTxError::WalError(e.to_string()))?;
            let record = txns.get_mut(tx_id).unwrap();
            record.state = DistributedTxState::Committed;
        }
        Ok(())
    }

    /// Abort – tell all participants to roll back.
    ///
    /// Forbidden once a commit decision has been logged (`Committing` or
    /// `Committed`) to preserve atomicity across participants. Missing or
    /// failing participants leave the transaction in `Aborting` so recovery can
    /// retry without prematurely logging `Complete`.
    pub fn abort(&self, tx_id: &DistributedTxId) -> Result<(), DistributedTxError> {
        let participant_ids: Vec<PartitionId>;
        {
            let mut txns = self.transactions.lock();
            let record = txns
                .get_mut(tx_id)
                .ok_or(DistributedTxError::CoordinatorFailed)?;
            match record.state {
                DistributedTxState::Committing | DistributedTxState::Committed => {
                    return Err(DistributedTxError::AlreadyCommitted);
                }
                DistributedTxState::Aborted => return Err(DistributedTxError::AlreadyAborted),
                DistributedTxState::Aborting => {}
                DistributedTxState::Initiated
                | DistributedTxState::Preparing
                | DistributedTxState::Prepared => {
                    // Persist Abort durably BEFORE exposing Aborting state
                    self.log
                        .lock()
                        .log_abort(tx_id)
                        .map_err(|e| DistributedTxError::WalError(e.to_string()))?;
                    record.state = DistributedTxState::Aborting;
                }
            }
            participant_ids = record.participants.clone();
        }

        let mut first_err: Option<DistributedTxError> = None;
        for pid in &participant_ids {
            match self.participants.get(pid) {
                Some(handle) => {
                    if let Err(e) = handle.abort(tx_id) {
                        if first_err.is_none() {
                            first_err = Some(e);
                        }
                    }
                }
                None => {
                    if first_err.is_none() {
                        first_err = Some(DistributedTxError::ParticipantFailed(pid.clone()));
                    }
                }
            }
        }
        if let Some(err) = first_err {
            return Err(err);
        }

        // All participants acknowledged abort; persist Complete before marking Aborted
        {
            let mut txns = self.transactions.lock();
            self.log
                .lock()
                .log_complete(tx_id)
                .map_err(|e| DistributedTxError::WalError(e.to_string()))?;
            let record = txns.get_mut(tx_id).unwrap();
            record.state = DistributedTxState::Aborted;
        }
        Ok(())
    }

    /// Recover in-doubt transactions after a coordinator crash.
    ///
    /// Returns the IDs of transactions that were prepared but neither
    /// committed nor aborted.
    pub fn recover(&self) -> Result<Vec<DistributedTxId>, DistributedTxError> {
        let log = self.log.lock();
        Ok(log.in_doubt_transactions())
    }

    /// Drive all non-terminal transactions recovered from the WAL to completion:
    /// - `Committing` -> replay `commit()` to all participants
    /// - `Aborting` -> replay `abort()` to all participants
    /// - `Preparing` / `Prepared` (in-doubt) -> Presumed Abort via `abort()`
    pub fn recover_and_resolve(
        &self,
    ) -> Result<Vec<(DistributedTxId, DistributedTxState)>, DistributedTxError> {
        let pending: Vec<(DistributedTxId, DistributedTxState)> = {
            let txns = self.transactions.lock();
            txns.iter()
                .filter(|(_, r)| {
                    !matches!(
                        r.state,
                        DistributedTxState::Committed | DistributedTxState::Aborted
                    )
                })
                .map(|(id, r)| (id.clone(), r.state.clone()))
                .collect()
        };

        let mut resolved = Vec::with_capacity(pending.len());
        for (tx_id, state) in pending {
            match state {
                DistributedTxState::Committing => {
                    self.commit(&tx_id)?;
                    resolved.push((tx_id, DistributedTxState::Committed));
                }
                DistributedTxState::Aborting
                | DistributedTxState::Initiated
                | DistributedTxState::Preparing
                | DistributedTxState::Prepared => {
                    self.abort(&tx_id)?;
                    resolved.push((tx_id, DistributedTxState::Aborted));
                }
                DistributedTxState::Committed | DistributedTxState::Aborted => {}
            }
        }
        Ok(resolved)
    }

    /// Retrieve the current state of a distributed transaction.
    pub fn state(&self, tx_id: &DistributedTxId) -> Option<DistributedTxState> {
        self.transactions.lock().get(tx_id).map(|r| r.state.clone())
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    /// Mock participant that always votes YES.
    struct YesParticipant {
        committed: AtomicBool,
        aborted: AtomicBool,
    }

    impl YesParticipant {
        fn new() -> Self {
            Self {
                committed: AtomicBool::new(false),
                aborted: AtomicBool::new(false),
            }
        }
    }

    impl ParticipantHandle for YesParticipant {
        fn prepare(&self, _tx_id: &DistributedTxId) -> Result<bool, DistributedTxError> {
            Ok(true)
        }
        fn commit(&self, _tx_id: &DistributedTxId) -> Result<(), DistributedTxError> {
            self.committed.store(true, Ordering::SeqCst);
            Ok(())
        }
        fn abort(&self, _tx_id: &DistributedTxId) -> Result<(), DistributedTxError> {
            self.aborted.store(true, Ordering::SeqCst);
            Ok(())
        }
    }

    /// Mock participant that always votes NO.
    struct NoParticipant;

    impl ParticipantHandle for NoParticipant {
        fn prepare(&self, _tx_id: &DistributedTxId) -> Result<bool, DistributedTxError> {
            Ok(false)
        }
        fn commit(&self, _tx_id: &DistributedTxId) -> Result<(), DistributedTxError> {
            Ok(())
        }
        fn abort(&self, _tx_id: &DistributedTxId) -> Result<(), DistributedTxError> {
            Ok(())
        }
    }

    fn make_pid(name: &str) -> PartitionId {
        PartitionId(name.to_string())
    }

    #[test]
    fn test_successful_2pc_commit() {
        let p1 = Arc::new(YesParticipant::new());
        let p2 = Arc::new(YesParticipant::new());

        let mut handles: HashMap<PartitionId, Arc<dyn ParticipantHandle>> = HashMap::new();
        handles.insert(make_pid("p1"), p1.clone());
        handles.insert(make_pid("p2"), p2.clone());

        let coord = TwoPhaseCoordinator::new(handles);
        let tx = coord.begin_distributed_tx();

        // Phase 1
        let all_yes = coord
            .prepare(&tx, vec![make_pid("p1"), make_pid("p2")])
            .unwrap();
        assert!(all_yes);
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Prepared));

        // Phase 2
        coord.commit(&tx).unwrap();
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Committed));
        assert!(p1.committed.load(Ordering::SeqCst));
        assert!(p2.committed.load(Ordering::SeqCst));
    }

    #[test]
    fn test_abort_when_participant_votes_no() {
        let p1 = Arc::new(YesParticipant::new());
        let p_no: Arc<dyn ParticipantHandle> = Arc::new(NoParticipant);

        let mut handles: HashMap<PartitionId, Arc<dyn ParticipantHandle>> = HashMap::new();
        handles.insert(make_pid("p1"), p1.clone());
        handles.insert(make_pid("p_no"), p_no);

        let coord = TwoPhaseCoordinator::new(handles);
        let tx = coord.begin_distributed_tx();

        // Phase 1 – at least one NO vote
        let all_yes = coord
            .prepare(&tx, vec![make_pid("p1"), make_pid("p_no")])
            .unwrap();
        assert!(!all_yes);

        // Coordinator decides to abort
        coord.abort(&tx).unwrap();
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Aborted));
        assert!(p1.aborted.load(Ordering::SeqCst));
    }

    #[test]
    fn test_state_transitions() {
        let p1: Arc<dyn ParticipantHandle> = Arc::new(YesParticipant::new());
        let mut handles: HashMap<PartitionId, Arc<dyn ParticipantHandle>> = HashMap::new();
        handles.insert(make_pid("p1"), p1);

        let coord = TwoPhaseCoordinator::new(handles);
        let tx = coord.begin_distributed_tx();

        assert_eq!(coord.state(&tx), Some(DistributedTxState::Initiated));

        coord.prepare(&tx, vec![make_pid("p1")]).unwrap();
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Prepared));

        coord.commit(&tx).unwrap();
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Committed));

        // Double-commit is an error
        let err = coord.commit(&tx);
        assert!(err.is_err());
    }

    #[test]
    fn test_recover_in_doubt_transactions() {
        let p1: Arc<dyn ParticipantHandle> = Arc::new(YesParticipant::new());
        let mut handles: HashMap<PartitionId, Arc<dyn ParticipantHandle>> = HashMap::new();
        handles.insert(make_pid("p1"), p1);

        let coord = TwoPhaseCoordinator::new(handles);

        // tx1: prepared but not committed/aborted (simulates crash)
        let tx1 = coord.begin_distributed_tx();
        coord.prepare(&tx1, vec![make_pid("p1")]).unwrap();

        // tx2: fully committed
        let tx2 = coord.begin_distributed_tx();
        coord.prepare(&tx2, vec![make_pid("p1")]).unwrap();
        coord.commit(&tx2).unwrap();

        let in_doubt = coord.recover().unwrap();
        assert_eq!(in_doubt.len(), 1);
        assert!(in_doubt.contains(&tx1));
    }

    #[test]
    fn test_wal_file_persistence() {
        let dir = std::env::temp_dir().join("synaptica_wal_test_persist");
        let _ = std::fs::create_dir_all(&dir);
        let wal_path = dir.join("test.wal");
        let _ = std::fs::remove_file(&wal_path);

        let tx_id = DistributedTxId("tx-persist-1".to_string());
        let participants = vec![PartitionId("p1".to_string())];

        {
            let mut log = DistributedTxLog::with_path(&wal_path).unwrap();
            log.log_prepare(&tx_id, &participants).unwrap();
            log.log_commit(&tx_id).unwrap();
        }

        let recovered = DistributedTxLog::recover_from_file(&wal_path).unwrap();
        assert_eq!(recovered.entries().len(), 2);
        assert!(recovered.in_doubt_transactions().is_empty());

        let _ = std::fs::remove_file(&wal_path);
        let _ = std::fs::remove_dir(&dir);
    }

    #[test]
    fn test_wal_recovery_in_doubt() {
        let dir = std::env::temp_dir().join("synaptica_wal_test_indoubt");
        let _ = std::fs::create_dir_all(&dir);
        let wal_path = dir.join("test.wal");
        let _ = std::fs::remove_file(&wal_path);

        let tx_id = DistributedTxId("tx-indoubt-1".to_string());
        let participants = vec![PartitionId("p1".to_string())];

        {
            let mut log = DistributedTxLog::with_path(&wal_path).unwrap();
            log.log_prepare(&tx_id, &participants).unwrap();
            // No commit or abort — simulates crash
        }

        let recovered = DistributedTxLog::recover_from_file(&wal_path).unwrap();
        let in_doubt = recovered.in_doubt_transactions();
        assert_eq!(in_doubt.len(), 1);
        assert!(in_doubt.contains(&tx_id));

        let _ = std::fs::remove_file(&wal_path);
        let _ = std::fs::remove_dir(&dir);
    }

    /// Participant that fails its first commit attempt, then succeeds on retry.
    struct FlakyCommitParticipant {
        fail_once: AtomicBool,
        committed: AtomicBool,
        aborted: AtomicBool,
    }

    impl FlakyCommitParticipant {
        fn new() -> Self {
            Self {
                fail_once: AtomicBool::new(true),
                committed: AtomicBool::new(false),
                aborted: AtomicBool::new(false),
            }
        }
    }

    impl ParticipantHandle for FlakyCommitParticipant {
        fn prepare(&self, _tx_id: &DistributedTxId) -> Result<bool, DistributedTxError> {
            Ok(true)
        }
        fn commit(&self, _tx_id: &DistributedTxId) -> Result<(), DistributedTxError> {
            if self.fail_once.swap(false, Ordering::SeqCst) {
                return Err(DistributedTxError::Timeout);
            }
            self.committed.store(true, Ordering::SeqCst);
            Ok(())
        }
        fn abort(&self, _tx_id: &DistributedTxId) -> Result<(), DistributedTxError> {
            self.aborted.store(true, Ordering::SeqCst);
            Ok(())
        }
    }

    #[test]
    fn test_abort_forbidden_during_committing_and_commit_retry_succeeds() {
        let p1 = Arc::new(YesParticipant::new());
        let p2 = Arc::new(FlakyCommitParticipant::new());

        let mut handles: HashMap<PartitionId, Arc<dyn ParticipantHandle>> = HashMap::new();
        handles.insert(make_pid("p1"), p1.clone());
        handles.insert(make_pid("p2"), p2.clone());

        let coord = TwoPhaseCoordinator::new(handles);
        let tx = coord.begin_distributed_tx();
        assert!(coord
            .prepare(&tx, vec![make_pid("p1"), make_pid("p2")])
            .unwrap());

        // First commit attempt commits p1, fails transiently on p2 -> stays Committing
        assert!(matches!(
            coord.commit(&tx),
            Err(DistributedTxError::Timeout)
        ));
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Committing));

        // Abort MUST be rejected once Commit decision is logged (prevents split-brain)
        assert!(matches!(
            coord.abort(&tx),
            Err(DistributedTxError::AlreadyCommitted)
        ));
        assert!(!p2.aborted.load(Ordering::SeqCst));

        // Retrying commit idempotently succeeds and completes on all participants
        coord.commit(&tx).unwrap();
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Committed));
        assert!(p1.committed.load(Ordering::SeqCst));
        assert!(p2.committed.load(Ordering::SeqCst));
    }

    #[test]
    fn test_wal_crash_recovery_resolves_committing_and_in_doubt() {
        let dir = tempfile::tempdir().unwrap();
        let wal_path = dir.path().join("recovery.wal");

        let tx_commit = DistributedTxId("dtx-1".to_string());
        let tx_indoubt = DistributedTxId("dtx-2".to_string());
        let pids = vec![make_pid("p1"), make_pid("p2")];

        // Simulate coordinator crash: tx_commit logged Commit without Complete;
        // tx_indoubt logged Prepare without Commit or Abort.
        {
            let mut log = DistributedTxLog::with_path(&wal_path).unwrap();
            log.log_prepare(&tx_commit, &pids).unwrap();
            log.log_commit(&tx_commit).unwrap();
            log.log_prepare(&tx_indoubt, &pids).unwrap();
        }

        let p1 = Arc::new(YesParticipant::new());
        let p2 = Arc::new(YesParticipant::new());
        let mut handles: HashMap<PartitionId, Arc<dyn ParticipantHandle>> = HashMap::new();
        handles.insert(make_pid("p1"), p1.clone());
        handles.insert(make_pid("p2"), p2.clone());

        let recovered_log = DistributedTxLog::recover_from_file(&wal_path).unwrap();
        let coord = TwoPhaseCoordinator::with_log(handles, recovered_log);

        assert_eq!(
            coord.state(&tx_commit),
            Some(DistributedTxState::Committing)
        );
        assert_eq!(
            coord.state(&tx_indoubt),
            Some(DistributedTxState::Preparing)
        );

        let resolved = coord.recover_and_resolve().unwrap();
        assert_eq!(resolved.len(), 2);
        assert_eq!(coord.state(&tx_commit), Some(DistributedTxState::Committed));
        assert_eq!(coord.state(&tx_indoubt), Some(DistributedTxState::Aborted));
        assert!(p1.committed.load(Ordering::SeqCst));
        assert!(p2.committed.load(Ordering::SeqCst));
        assert!(p1.aborted.load(Ordering::SeqCst));
        assert!(p2.aborted.load(Ordering::SeqCst));

        // Subsequent restart sees both transactions as already complete
        let reloaded = DistributedTxLog::recover_from_file(&wal_path).unwrap();
        let states = reloaded.reconstruct_states();
        assert_eq!(
            states.get(&tx_commit).map(|(s, _)| s),
            Some(&DistributedTxState::Committed)
        );
        assert_eq!(
            states.get(&tx_indoubt).map(|(s, _)| s),
            Some(&DistributedTxState::Aborted)
        );
    }

    #[test]
    fn test_abort_missing_participant_fails_and_stays_retryable() {
        let dir = tempfile::tempdir().unwrap();
        let wal_path = dir.path().join("missing_part.wal");
        let tx = DistributedTxId("dtx-1".to_string());
        let pids = vec![make_pid("p1"), make_pid("p_missing")];

        {
            let mut log = DistributedTxLog::with_path(&wal_path).unwrap();
            log.log_prepare(&tx, &pids).unwrap();
        }

        // Only p1 is registered; p_missing is unavailable
        let p1 = Arc::new(YesParticipant::new());
        let mut handles: HashMap<PartitionId, Arc<dyn ParticipantHandle>> = HashMap::new();
        handles.insert(make_pid("p1"), p1.clone());

        let recovered_log = DistributedTxLog::recover_from_file(&wal_path).unwrap();
        let coord = TwoPhaseCoordinator::with_log(handles, recovered_log);

        let err = coord.abort(&tx).unwrap_err();
        assert!(matches!(err, DistributedTxError::ParticipantFailed(ref p) if p.0 == "p_missing"));
        assert!(p1.aborted.load(Ordering::SeqCst));
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Aborting));

        // WAL must NOT contain Complete, so a future recovery with p_missing present still retries
        let reloaded = DistributedTxLog::recover_from_file(&wal_path).unwrap();
        let states = reloaded.reconstruct_states();
        assert_eq!(
            states.get(&tx).map(|(s, _)| s),
            Some(&DistributedTxState::Aborting)
        );
    }

    #[test]
    fn test_wal_write_failure_blocks_phase2_delivery() {
        let dir = tempfile::tempdir().unwrap();
        let wal_path = dir.path().join("readonly.wal");
        std::fs::write(&wal_path, "").unwrap();

        // Open read-only file handle so any append fails with an I/O error
        let ro_file = std::fs::File::open(&wal_path).unwrap();
        let mut log = DistributedTxLog {
            entries: Vec::new(),
            wal_file: Some(ro_file),
        };
        let tx = DistributedTxId("dtx-1".to_string());
        let p1 = Arc::new(YesParticipant::new());
        let mut handles: HashMap<PartitionId, Arc<dyn ParticipantHandle>> = HashMap::new();
        handles.insert(make_pid("p1"), p1.clone());

        // Inject Prepared state directly to test commit() and abort() WAL error propagation
        log.entries.push(LogEntry::Prepare {
            tx_id: tx.clone(),
            participants: vec![make_pid("p1")],
        });
        let coord = TwoPhaseCoordinator::with_log(handles, log);
        coord
            .transactions
            .lock()
            .get_mut(&tx)
            .unwrap()
            .state = DistributedTxState::Prepared;

        assert!(matches!(
            coord.commit(&tx),
            Err(DistributedTxError::WalError(_))
        ));
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Prepared));
        assert!(!p1.committed.load(Ordering::SeqCst));

        assert!(matches!(
            coord.abort(&tx),
            Err(DistributedTxError::WalError(_))
        ));
        assert_eq!(coord.state(&tx), Some(DistributedTxState::Prepared));
        assert!(!p1.aborted.load(Ordering::SeqCst));
    }
}
