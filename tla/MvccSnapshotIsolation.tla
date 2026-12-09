------------------------ MODULE MvccSnapshotIsolation ------------------------
(*
 * Formal model of Synaptica's MVCC Snapshot Isolation protocol:
 *   - crates/synaptica-tx/src/mvcc.rs (TransactionManager)
 *   - crates/synaptica-storage/src/mvcc.rs (MvccStore, TimestampOracle)
 *
 * Models concurrent transactions, snapshot isolation reads, write-write
 * conflict detection (First-Committer-Wins), committed-write and version GC
 * bounded by active transaction snapshots, and crash/restart recovery of the
 * TimestampOracle.
 *
 * Protocol defects caught during modeling and fixed in Rust:
 *   1. Torn/non-repeatable snapshots when Begin sets snapshot_ts = oracle - 1
 *      while another commit has allocated commit_ts but not yet flushed its
 *      WriteBatch. Fixed by snapshotting lastCommittedTs (advanced only after
 *      atomic WriteBatch durability).
 *   2. Lost updates when committed_writes auto-GC prunes entries newer than an
 *      active transaction's snapshot_ts. Fixed by tracking active snapshots and
 *      never pruning committed_writes above min_active_snapshot_ts.
 *   3. Timestamp reuse after crash when TimestampOracle is only persisted every
 *      100 commits. Fixed by persisting TS_ORACLE_KEY atomically inside the
 *      commit WriteBatch.
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    TxIds,       \* Set of transaction identifiers, e.g. {t1, t2, t3}
    Keys,        \* Set of keys, e.g. {k1, k2}
    MaxTs,       \* Upper bound on timestamps for finite model checking
    MaxCrashes   \* Maximum number of node crashes to explore

ASSUME MaxTs >= 2 /\ MaxCrashes >= 0

VARIABLES
    oracleTs,        \* In-memory TimestampOracle next value (1..MaxTs+1)
    persistedTs,     \* Durable TS_ORACLE_KEY in RocksDB (0..MaxTs)
    lastCommittedTs, \* Highest durably committed timestamp (0..MaxTs)
    store,           \* [Keys -> SUBSET [ts: 1..MaxTs, val: TxIds]]
    committedWrites, \* [1..MaxTs -> SUBSET Keys] in-memory conflict map
    txState,         \* [TxIds -> {"idle", "active", "committing", "committed", "aborted"}]
    txSnap,          \* [TxIds -> 0..MaxTs] snapshot_ts assigned at Begin
    txWriteSet,      \* [TxIds -> SUBSET Keys] buffered writes
    txCommitTs,      \* [TxIds -> 0..MaxTs] allocated commit_ts during commit
    txObserved,      \* [TxIds -> [Keys -> TxIds \cup {"none", "unread"}]]
    txHistory,       \* Ghost history of committed transactions for SI invariants
    crashes          \* Number of crashes occurred so far

vars == <<oracleTs, persistedTs, lastCommittedTs, store, committedWrites,
          txState, txSnap, txWriteSet, txCommitTs, txObserved, txHistory, crashes>>

\* ---------------------------------------------------------------------------
\* Helper Operators
\* ---------------------------------------------------------------------------

Max(a, b) == IF a >= b THEN a ELSE b

MinSet(S) == CHOOSE x \in S : \A y \in S : x <= y

MaxSet(S) == CHOOSE x \in S : \A y \in S : x >= y

\* Visible versions of key k at snapshot timestamp snap
VisibleVersions(k, snap) == {v \in store[k] : v.ts <= snap}

\* Value read for key k at snapshot timestamp snap ("none" if no version <= snap)
ReadValueAt(k, snap) ==
    LET vis == VisibleVersions(k, snap)
    IN IF vis = {}
       THEN "none"
       ELSE (CHOOSE v \in vis : \A w \in vis : v.ts >= w.ts).val

\* Active or in-flight committing transactions
LiveTxs == {t \in TxIds : txState[t] \in {"active", "committing"}}

\* Minimum snapshot timestamp among all live transactions (or lastCommittedTs if none)
SafeGcWatermark ==
    IF LiveTxs = {}
    THEN lastCommittedTs
    ELSE MinSet({txSnap[t] : t \in LiveTxs})

\* True if any transaction currently holds the commit lock
CommitLockHeld == \E t \in TxIds : txState[t] = "committing"

\* ---------------------------------------------------------------------------
\* Initial State
\* ---------------------------------------------------------------------------

Init ==
    /\ oracleTs = 1
    /\ persistedTs = 0
    /\ lastCommittedTs = 0
    /\ store = [k \in Keys |-> {}]
    /\ committedWrites = [ts \in 1..MaxTs |-> {}]
    /\ txState = [t \in TxIds |-> "idle"]
    /\ txSnap = [t \in TxIds |-> 0]
    /\ txWriteSet = [t \in TxIds |-> {}]
    /\ txCommitTs = [t \in TxIds |-> 0]
    /\ txObserved = [t \in TxIds |-> [k \in Keys |-> "unread"]]
    /\ txHistory = {}
    /\ crashes = 0

\* ---------------------------------------------------------------------------
\* Actions
\* ---------------------------------------------------------------------------

\* Begin a transaction: register active snapshot at lastCommittedTs
Begin(t) ==
    /\ txState[t] = "idle"
    /\ txState' = [txState EXCEPT ![t] = "active"]
    /\ txSnap' = [txSnap EXCEPT ![t] = lastCommittedTs]
    /\ UNCHANGED <<oracleTs, persistedTs, lastCommittedTs, store, committedWrites,
                   txWriteSet, txCommitTs, txObserved, txHistory, crashes>>

\* Read key k from MVCC snapshot (only if not locally overwritten in write_set)
Read(t, k) ==
    /\ txState[t] = "active"
    /\ k \notin txWriteSet[t]
    /\ txObserved[t][k] = "unread"
    /\ txObserved' = [txObserved EXCEPT ![t][k] = ReadValueAt(k, txSnap[t])]
    /\ UNCHANGED <<oracleTs, persistedTs, lastCommittedTs, store, committedWrites,
                   txState, txSnap, txWriteSet, txCommitTs, txHistory, crashes>>

\* Buffer a write to key k
BufferWrite(t, k) ==
    /\ txState[t] = "active"
    /\ k \notin txWriteSet[t]
    /\ txWriteSet' = [txWriteSet EXCEPT ![t] = @ \cup {k}]
    /\ UNCHANGED <<oracleTs, persistedTs, lastCommittedTs, store, committedWrites,
                   txState, txSnap, txCommitTs, txObserved, txHistory, crashes>>

\* Phase 1 of commit: acquire commit lock, check write-write conflicts, allocate commit_ts.
\* Splitting StartCommit and FinishCommit exposes the window where commit_ts is
\* allocated before the RocksDB WriteBatch completes.
StartCommit(t) ==
    /\ txState[t] = "active"
    /\ txWriteSet[t] # {}
    /\ ~CommitLockHeld
    /\ oracleTs <= MaxTs
    /\ LET hasConflict ==
               \E ts \in 1..MaxTs :
                   ts > txSnap[t] /\ (committedWrites[ts] \cap txWriteSet[t] # {})
       IN IF hasConflict
          THEN \* Abort on write-write conflict
               /\ txState' = [txState EXCEPT ![t] = "aborted"]
               /\ UNCHANGED <<oracleTs, persistedTs, lastCommittedTs, store, committedWrites,
                              txSnap, txWriteSet, txCommitTs, txObserved, txHistory, crashes>>
          ELSE \* Allocate commit_ts and enter committing phase
               /\ txState' = [txState EXCEPT ![t] = "committing"]
               /\ txCommitTs' = [txCommitTs EXCEPT ![t] = oracleTs]
               /\ oracleTs' = oracleTs + 1
               /\ UNCHANGED <<persistedTs, lastCommittedTs, store, committedWrites,
                              txSnap, txWriteSet, txObserved, txHistory, crashes>>

\* Phase 2 of commit: atomically write all keys + TS_ORACLE_KEY in RocksDB WriteBatch,
\* advance lastCommittedTs, and record committedWrites.
FinishCommit(t) ==
    /\ txState[t] = "committing"
    /\ LET cts == txCommitTs[t]
           ws  == txWriteSet[t]
       IN /\ store' = [k \in Keys |->
                          IF k \in ws
                          THEN store[k] \cup {[ts |-> cts, val |-> t]}
                          ELSE store[k]]
          /\ persistedTs' = Max(persistedTs, cts)
          /\ lastCommittedTs' = cts
          /\ committedWrites' = [committedWrites EXCEPT ![cts] = ws]
          /\ txState' = [txState EXCEPT ![t] = "committed"]
          /\ txHistory' = txHistory \cup {[tx |-> t, snap |-> txSnap[t],
                                           commitTs |-> cts, writes |-> ws]}
          /\ UNCHANGED <<oracleTs, txSnap, txWriteSet, txCommitTs, txObserved, crashes>>

\* Explicit rollback of an active transaction
Rollback(t) ==
    /\ txState[t] = "active"
    /\ txState' = [txState EXCEPT ![t] = "aborted"]
    /\ UNCHANGED <<oracleTs, persistedTs, lastCommittedTs, store, committedWrites,
                   txSnap, txWriteSet, txCommitTs, txObserved, txHistory, crashes>>

\* GC committedWrites entries at or below SafeGcWatermark
GcCommittedWrites ==
    /\ \E ts \in 1..MaxTs : ts <= SafeGcWatermark /\ committedWrites[ts] # {}
    /\ committedWrites' = [ts \in 1..MaxTs |->
                              IF ts <= SafeGcWatermark THEN {} ELSE committedWrites[ts]]
    /\ UNCHANGED <<oracleTs, persistedTs, lastCommittedTs, store, txState, txSnap,
                   txWriteSet, txCommitTs, txObserved, txHistory, crashes>>

\* GC superseded MVCC versions strictly older than the latest version <= SafeGcWatermark
GcStoreVersions ==
    LET KeepVersion(k, v) ==
            LET below == {u \in store[k] : u.ts <= SafeGcWatermark}
            IN \/ v.ts > SafeGcWatermark
               \/ (below # {} /\ v.ts = MaxSet({u.ts : u \in below}))
        newStore == [k \in Keys |-> {v \in store[k] : KeepVersion(k, v)}]
    IN /\ newStore # store
       /\ store' = newStore
       /\ UNCHANGED <<oracleTs, persistedTs, lastCommittedTs, committedWrites,
                      txState, txSnap, txWriteSet, txCommitTs, txObserved, txHistory, crashes>>

\* Node crash and restart: volatile memory is lost; RocksDB (store + persistedTs) survives.
\* Any in-flight active/committing transaction whose WriteBatch did not finish is lost.
CrashAndRecover ==
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ oracleTs' = persistedTs + 1
    /\ lastCommittedTs' = persistedTs
    /\ committedWrites' = [ts \in 1..MaxTs |-> {}]
    /\ txState' = [t \in TxIds |->
                      IF txState[t] \in {"active", "committing"}
                      THEN "aborted"
                      ELSE txState[t]]
    /\ UNCHANGED <<persistedTs, store, txSnap, txWriteSet, txCommitTs, txObserved, txHistory>>

\* Valid terminal state once every transaction has committed or aborted.
Terminated ==
    /\ \A t \in TxIds : txState[t] \in {"committed", "aborted"}
    /\ UNCHANGED vars

\* ---------------------------------------------------------------------------
\* Next-State Relation
\* ---------------------------------------------------------------------------

Next ==
    \/ \E t \in TxIds : Begin(t)
    \/ \E t \in TxIds, k \in Keys : Read(t, k)
    \/ \E t \in TxIds, k \in Keys : BufferWrite(t, k)
    \/ \E t \in TxIds : StartCommit(t)
    \/ \E t \in TxIds : FinishCommit(t)
    \/ \E t \in TxIds : Rollback(t)
    \/ GcCommittedWrites
    \/ GcStoreVersions
    \/ CrashAndRecover
    \/ Terminated

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Safety Invariants
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ oracleTs \in 1..(MaxTs + 1)
    /\ persistedTs \in 0..MaxTs
    /\ lastCommittedTs \in 0..MaxTs
    /\ crashes \in 0..MaxCrashes
    /\ \A t \in TxIds :
        /\ txState[t] \in {"idle", "active", "committing", "committed", "aborted"}
        /\ txSnap[t] \in 0..MaxTs
        /\ txCommitTs[t] \in 0..MaxTs
        /\ txWriteSet[t] \subseteq Keys

\* Every stored version timestamp is strictly below oracleTs and <= persistedTs & lastCommittedTs.
\* Prevents timestamp reuse across crashes.
TimestampMonotonicity ==
    /\ persistedTs = lastCommittedTs
    /\ lastCommittedTs < oracleTs
    /\ \A k \in Keys : \A v \in store[k] :
        /\ v.ts <= persistedTs
        /\ v.ts <= lastCommittedTs
        /\ v.ts < oracleTs

\* No active transaction's snapshot can ever include an uncommitted in-flight commit_ts.
\* Prevents torn / non-repeatable snapshots across concurrent commits.
NoInFlightVisibility ==
    \A t, u \in TxIds :
        (txState[t] = "active" /\ txState[u] = "committing")
            => txSnap[t] < txCommitTs[u]

\* Any key already read by an active transaction still evaluates to the same value
\* at its snapshot_ts (repeatable reads, even across concurrent commits and GC).
RepeatableReads ==
    \A t \in TxIds :
        txState[t] = "active" =>
            \A k \in Keys :
                txObserved[t][k] # "unread" =>
                    ReadValueAt(k, txSnap[t]) = txObserved[t][k]

\* First-Committer-Wins: no two concurrent committed transactions write the same key.
FirstCommitterWins ==
    \A h1, h2 \in txHistory :
        (h1.tx # h2.tx /\ (h1.writes \cap h2.writes # {}))
            => (h1.commitTs <= h2.snap \/ h2.commitTs <= h1.snap)

\* Distinct committed transactions always receive distinct commit timestamps
\* (even across node crashes and restarts).
UniqueCommitTimestamps ==
    \A h1, h2 \in txHistory :
        h1.tx # h2.tx => h1.commitTs # h2.commitTs

\* No duplicate version timestamps for the same key in RocksDB.
NoTimestampCollisionInStore ==
    \A k \in Keys : \A v1, v2 \in store[k] :
        v1.ts = v2.ts => v1.val = v2.val

=============================================================================
