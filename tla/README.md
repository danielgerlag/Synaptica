# Synaptica TLA+ Specifications

Formal TLA+ models of Synaptica's core transactional and distributed protocols, verified with the TLC model checker.

## Specifications

| Spec | Rust Modules | Key Safety & Liveness Properties |
|---|---|---|
| `MvccSnapshotIsolation.tla` | `crates/synaptica-tx/src/mvcc.rs`, `crates/synaptica-storage/src/mvcc.rs` | `TimestampMonotonicity`, `NoInFlightVisibility`, `RepeatableReads`, `FirstCommitterWins`, `UniqueCommitTimestamps`, `NoTimestampCollisionInStore` |
| `TwoPhaseCommit.tla` | `crates/synaptica-cluster/src/distributed_tx.rs` | `Atomicity`, `DecisionStability`, `CommitValidity`, `NoUnilateralCommit`, `CompleteAgreement`, `CommitEventuallyCompletes`, `AbortEventuallyCompletes` |
| `RaftStorageCrash.tla` | `crates/synaptica-cluster/src/log_store.rs`, `crates/synaptica-cluster/src/state_machine.rs` | `NoLostAppliedData`, `MembershipMatchesApplied`, `NoLogGap`, `SnapshotCoversPurged`, `NextEntryAvailable` |
| `PartitionRebalance.tla` | `crates/synaptica-cluster/src/rebalance.rs`, `partition.rs`, `routing.rs` | `SingleActiveWriter`, `ActiveWriterIsAuthoritative`, `NoLostCommittedWrites`, `StaleSourceFenced`, `EventualMigrationCompletion` |

## Running TLC (via Docker)

No local Java or TLA+ installation is required—the runner builds a small container (`synaptica-tlc:local`) with OpenJDK 21 and `tla2tools.jar`.

**Windows (PowerShell):**

```powershell
# Verify all specifications
.\tla\run-tlc.ps1

# Verify a single specification
.\tla\run-tlc.ps1 TwoPhaseCommit
```

**Linux / macOS:**

```bash
# Verify all specifications
./tla/run-tlc.sh

# Or via Makefile
make verify-tla
```

## Protocol Fixes Driven by Modeling

- **MVCC (`synaptica-tx`, `synaptica-storage`)**:
  - Snapshots now read `last_committed_ts` (advanced only after atomic `WriteBatch` durability) rather than `oracle - 1`, eliminating in-flight/torn snapshot visibility.
  - Active transaction snapshots are tracked (and cleaned up on `commit`/`rollback`/`Drop`) to clamp both automatic and manual `committed_writes` GC, preserving First-Committer-Wins for long-running transactions.
  - `TS_ORACLE_KEY` is persisted atomically inside each commit's `WriteBatch`, preventing timestamp reuse after a crash.
- **2PC (`synaptica-cluster/src/distributed_tx.rs`)**:
  - `abort()` is forbidden once a transaction enters `Committing` or `Committed`, eliminating split-brain Commit+Abort outcomes.
  - `commit()` and `abort()` are idempotently retryable from `Committing`/`Aborting`, with durable `LogEntry::Complete` markers and full WAL crash recovery (`TwoPhaseCoordinator::with_log` + `recover_and_resolve`).
- **Raft Storage (`synaptica-cluster/src/log_store.rs`, `synaptica-storage/src/engine.rs`)**:
  - `apply_to_state_machine` applies normal mutations *before* persisting `LAST_APPLIED_KEY`, and persists `LAST_MEMBERSHIP_KEY` + `LAST_APPLIED_KEY` atomically via `raft_meta_put_batch`.
  - Snapshots are persisted durably in `RAFT_META` (atomically with metadata on `install_snapshot`) and reloaded on restart.
