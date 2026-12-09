-------------------------- MODULE RaftStorageCrash --------------------------
(*
 * Formal model of Synaptica's RocksDB-backed Raft storage & crash recovery:
 *   - crates/synaptica-cluster/src/log_store.rs (RocksLogStore)
 *   - crates/synaptica-cluster/src/state_machine.rs (StateMachineApplier)
 *
 * Models crash boundaries across:
 *   1. append_to_log (atomic log append)
 *   2. apply_to_state_machine (data apply -> persist LAST_APPLIED; atomic
 *      LAST_MEMBERSHIP + LAST_APPLIED WriteBatch for membership entries)
 *   3. build_snapshot / install_snapshot (durable snapshot persistence in RocksDB
 *      + atomic state/metadata update)
 *   4. purge_logs_upto (guarded by durable snapshot; persist LAST_PURGED before
 *      deleting log entries)
 *
 * Protocol defects caught during modeling and fixed in Rust:
 *   1. apply_to_state_machine previously wrote LAST_APPLIED_KEY *before*
 *      executing applier.apply(req) or writing LAST_MEMBERSHIP_KEY; a crash in
 *      between permanently skipped the entry on restart (state-machine divergence).
 *      Fixed by applying data first (then advancing LAST_APPLIED_KEY) and writing
 *      LAST_MEMBERSHIP_KEY + LAST_APPLIED_KEY in a single atomic WriteBatch.
 *   2. current_snapshot was stored only in an in-memory RwLock, so after
 *      purge_logs_upto + node restart, the node had purged logs and no snapshot.
 *      Fixed by persisting snapshots durably in RAFT_META and restoring them on open.
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxIndex,    \* Highest Raft log index to explore, e.g. 4
    MaxCrashes   \* Maximum node crashes to explore, e.g. 2

ASSUME MaxIndex >= 2 /\ MaxCrashes >= 0

VARIABLES
    committedIdx,    \* Highest index committed by Raft consensus (0..MaxIndex)
    entryKind,       \* [1..MaxIndex -> {"none", "data", "membership"}] ground truth log
    raftLog,         \* [1..MaxIndex -> BOOLEAN] whether index is stored in RAFT_LOG CF
    lastPurged,      \* LAST_PURGED_KEY in RAFT_META (0..MaxIndex)
    lastApplied,     \* LAST_APPLIED_KEY in RAFT_META (0..MaxIndex)
    smData,          \* SUBSET (1..MaxIndex): data entries applied to graph CFs
    smMembershipIdx, \* LAST_MEMBERSHIP_KEY log index in RAFT_META (0..MaxIndex)
    durableSnapIdx,  \* Durable snapshot index stored in RAFT_META (0..MaxIndex)
    inMemSnapIdx,    \* Cached snapshot index in memory (0..MaxIndex)
    applyPhase,      \* {"idle", "data_applied", "purging"} models mid-operation crash windows
    pendingIdx,      \* Target index for multi-step apply or purge (0..MaxIndex)
    crashes          \* Crash counter

vars == <<committedIdx, entryKind, raftLog, lastPurged, lastApplied, smData,
          smMembershipIdx, durableSnapIdx, inMemSnapIdx, applyPhase, pendingIdx, crashes>>

\* ---------------------------------------------------------------------------
\* Helper Operators
\* ---------------------------------------------------------------------------

ExpectedDataUpto(k) ==
    {i \in 1..k : entryKind[i] = "data"}

ExpectedMembershipUpto(k) ==
    LET mems == {i \in 1..k : entryKind[i] = "membership"}
    IN IF mems = {}
       THEN 0
       ELSE CHOOSE m \in mems : \A j \in mems : m >= j

\* ---------------------------------------------------------------------------
\* Initial State
\* ---------------------------------------------------------------------------

Init ==
    /\ committedIdx = 0
    /\ entryKind = [i \in 1..MaxIndex |-> "none"]
    /\ raftLog = [i \in 1..MaxIndex |-> FALSE]
    /\ lastPurged = 0
    /\ lastApplied = 0
    /\ smData = {}
    /\ smMembershipIdx = 0
    /\ durableSnapIdx = 0
    /\ inMemSnapIdx = 0
    /\ applyPhase = "idle"
    /\ pendingIdx = 0
    /\ crashes = 0

\* ---------------------------------------------------------------------------
\* Actions
\* ---------------------------------------------------------------------------

\* Raft appends and commits the next log entry (either "data" or "membership").
AppendAndCommit(kind) ==
    /\ applyPhase = "idle"
    /\ committedIdx < MaxIndex
    /\ kind \in {"data", "membership"}
    /\ LET nextIdx == committedIdx + 1
       IN /\ committedIdx' = nextIdx
          /\ entryKind' = [entryKind EXCEPT ![nextIdx] = kind]
          /\ raftLog' = [raftLog EXCEPT ![nextIdx] = TRUE]
          /\ UNCHANGED <<lastPurged, lastApplied, smData, smMembershipIdx,
                         durableSnapIdx, inMemSnapIdx, applyPhase, pendingIdx, crashes>>

\* Step 1 of applying a Normal (data) entry: mutate RocksDB graph CFs FIRST.
\* A crash right after this step leaves lastApplied unchanged so restart replays
\* the entry rather than skipping it. (Models idempotent apply; exact-once for
\* non-idempotent GQL INSERTs requires transactional single-WriteBatch execution.)
ApplyDataStep1 ==
    /\ applyPhase = "idle"
    /\ lastApplied < committedIdx
    /\ LET idx == lastApplied + 1
       IN /\ raftLog[idx] = TRUE
          /\ entryKind[idx] = "data"
          /\ smData' = smData \cup {idx}
          /\ applyPhase' = "data_applied"
          /\ pendingIdx' = idx
          /\ UNCHANGED <<committedIdx, entryKind, raftLog, lastPurged, lastApplied,
                         smMembershipIdx, durableSnapIdx, inMemSnapIdx, crashes>>

\* Step 2 of applying a Normal (data) entry: advance LAST_APPLIED_KEY AFTER apply.
ApplyDataStep2 ==
    /\ applyPhase = "data_applied"
    /\ lastApplied' = pendingIdx
    /\ applyPhase' = "idle"
    /\ pendingIdx' = 0
    /\ UNCHANGED <<committedIdx, entryKind, raftLog, lastPurged, smData,
                   smMembershipIdx, durableSnapIdx, inMemSnapIdx, crashes>>

\* Applying a Membership entry: write LAST_MEMBERSHIP_KEY and LAST_APPLIED_KEY
\* together in a single atomic RocksDB WriteBatch.
ApplyMembershipAtomic ==
    /\ applyPhase = "idle"
    /\ lastApplied < committedIdx
    /\ LET idx == lastApplied + 1
       IN /\ raftLog[idx] = TRUE
          /\ entryKind[idx] = "membership"
          /\ lastApplied' = idx
          /\ smMembershipIdx' = idx
          /\ UNCHANGED <<committedIdx, entryKind, raftLog, lastPurged, smData,
                         durableSnapIdx, inMemSnapIdx, applyPhase, pendingIdx, crashes>>

\* Build a snapshot at lastApplied and persist it durably in RocksDB before caching.
BuildSnapshot ==
    /\ applyPhase = "idle"
    /\ lastApplied > durableSnapIdx
    /\ durableSnapIdx' = lastApplied
    /\ inMemSnapIdx' = lastApplied
    /\ UNCHANGED <<committedIdx, entryKind, raftLog, lastPurged, lastApplied,
                   smData, smMembershipIdx, applyPhase, pendingIdx, crashes>>

\* Install a snapshot from leader covering index s (> lastApplied, <= committedIdx):
\* persists snapshot + state + LAST_APPLIED + LAST_MEMBERSHIP atomically.
InstallSnapshot(s) ==
    /\ applyPhase = "idle"
    /\ s \in (lastApplied + 1)..committedIdx
    /\ smData' = ExpectedDataUpto(s)
    /\ smMembershipIdx' = ExpectedMembershipUpto(s)
    /\ lastApplied' = s
    /\ durableSnapIdx' = s
    /\ inMemSnapIdx' = s
    /\ UNCHANGED <<committedIdx, entryKind, raftLog, lastPurged,
                   applyPhase, pendingIdx, crashes>>

\* Step 1 of purge_logs_upto(p): allowed only when durable snapshot covers p.
\* Persist LAST_PURGED_KEY FIRST so a crash before deleting entries leaves no gap.
PurgeLogsStep1(p) ==
    /\ applyPhase = "idle"
    /\ p \in (lastPurged + 1)..durableSnapIdx
    /\ lastPurged' = p
    /\ applyPhase' = "purging"
    /\ pendingIdx' = p
    /\ UNCHANGED <<committedIdx, entryKind, raftLog, lastApplied, smData,
                   smMembershipIdx, durableSnapIdx, inMemSnapIdx, crashes>>

\* Step 2 of purge_logs_upto: delete entries <= pendingIdx from RAFT_LOG.
PurgeLogsStep2 ==
    /\ applyPhase = "purging"
    /\ raftLog' = [i \in 1..MaxIndex |-> IF i <= pendingIdx THEN FALSE ELSE raftLog[i]]
    /\ applyPhase' = "idle"
    /\ pendingIdx' = 0
    /\ UNCHANGED <<committedIdx, entryKind, lastPurged, lastApplied, smData,
                   smMembershipIdx, durableSnapIdx, inMemSnapIdx, crashes>>

\* Node crash & restart: volatile state resets, inMemSnapIdx reloads from durableSnapIdx.
CrashAndRecover ==
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ applyPhase' = "idle"
    /\ pendingIdx' = 0
    /\ inMemSnapIdx' = durableSnapIdx
    /\ UNCHANGED <<committedIdx, entryKind, raftLog, lastPurged, lastApplied,
                   smData, smMembershipIdx, durableSnapIdx>>

\* Valid terminal state once all MaxIndex entries are committed and applied.
Terminated ==
    /\ committedIdx = MaxIndex
    /\ lastApplied = MaxIndex
    /\ applyPhase = "idle"
    /\ UNCHANGED vars

\* ---------------------------------------------------------------------------
\* Next-State Relation
\* ---------------------------------------------------------------------------

Next ==
    \/ AppendAndCommit("data")
    \/ AppendAndCommit("membership")
    \/ ApplyDataStep1
    \/ ApplyDataStep2
    \/ ApplyMembershipAtomic
    \/ BuildSnapshot
    \/ \E s \in 1..MaxIndex : InstallSnapshot(s)
    \/ \E p \in 1..MaxIndex : PurgeLogsStep1(p)
    \/ PurgeLogsStep2
    \/ CrashAndRecover
    \/ Terminated

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Safety Invariants
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ committedIdx \in 0..MaxIndex
    /\ lastPurged \in 0..MaxIndex
    /\ lastApplied \in 0..MaxIndex
    /\ smMembershipIdx \in 0..MaxIndex
    /\ durableSnapIdx \in 0..MaxIndex
    /\ inMemSnapIdx \in 0..MaxIndex
    /\ applyPhase \in {"idle", "data_applied", "purging"}
    /\ pendingIdx \in 0..MaxIndex
    /\ crashes \in 0..MaxCrashes

\* Every committed data entry <= lastApplied MUST be present in the state machine.
\* (Violated if LAST_APPLIED_KEY is written before applier.apply!)
NoLostAppliedData ==
    ExpectedDataUpto(lastApplied) \subseteq smData

\* Membership metadata ALWAYS matches the latest membership entry <= lastApplied.
\* (Violated if LAST_APPLIED_KEY and LAST_MEMBERSHIP_KEY are not written atomically!)
MembershipMatchesApplied ==
    smMembershipIdx = ExpectedMembershipUpto(lastApplied)

\* Log continuity: every index strictly after lastPurged up to committedIdx exists
\* in RAFT_LOG (no gaps caused by crash during purge).
NoLogGap ==
    \A i \in (lastPurged + 1)..committedIdx : raftLog[i] = TRUE

\* Purged logs are ALWAYS covered by a durable snapshot that survives restarts.
SnapshotCoversPurged ==
    /\ lastPurged <= durableSnapIdx
    /\ durableSnapIdx <= lastApplied
    /\ inMemSnapIdx = durableSnapIdx

\* Next entry to apply (if any) is always available in RAFT_LOG.
NextEntryAvailable ==
    lastApplied < committedIdx => raftLog[lastApplied + 1] = TRUE

=============================================================================
