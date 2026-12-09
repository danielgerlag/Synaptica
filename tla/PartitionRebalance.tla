------------------------- MODULE PartitionRebalance -------------------------
(*
 * Formal design specification for Synaptica's future live partition rebalancing
 * / shard migration protocol:
 *   - crates/synaptica-cluster/src/rebalance.rs (compute_rebalance_plan)
 *   - crates/synaptica-cluster/src/partition.rs (PartitionMap)
 *   - crates/synaptica-cluster/src/routing.rs   (QueryRouter)
 *
 * Models moving a partition from a source node to a target node while clients
 * issue concurrent writes through a potentially stale router.
 *
 * Protocol phases:
 *   Idle -> CatchingUp (background snapshot/log stream while source serves writes)
 *        -> Frozen     (source fenced/frozen; final delta flushed to target)
 *        -> Cutover    (authoritative metadata advances epoch + owner atomically;
 *                       target begins accepting writes at new epoch)
 *        -> Idle       (source drops stale replica)
 *
 * Guarantees proved by TLC:
 *   - SingleActiveWriter: never split-brain writes on two nodes simultaneously.
 *   - ActiveWriterIsAuthoritative: only the current epoch's authoritative owner
 *     accepts writes; stale routers are rejected until refreshed.
 *   - NoLostCommittedWrites: every client-acknowledged write is preserved across
 *     every phase of migration and cutover.
 *   - EventualMigrationCompletion: any started migration eventually completes.
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Nodes,    \* Set of cluster nodes, e.g. {n1, n2, n3}
    Writes,   \* Set of client write operations, e.g. {w1, w2, w3}
    MaxEpoch  \* Upper bound on partition epoch for finite checking, e.g. 3

ASSUME Cardinality(Nodes) >= 2 /\ MaxEpoch >= 2

VARIABLES
    metaOwner,      \* Authoritative owner in cluster metadata (Nodes)
    metaEpoch,      \* Authoritative fencing epoch (1..MaxEpoch)
    migState,       \* {"Idle", "CatchingUp", "Frozen", "Cutover"}
    migSource,      \* Source node of current migration (Nodes \cup {"none"})
    migTarget,      \* Target node of current migration (Nodes \cup {"none"})
    nodeEpoch,      \* [Nodes -> 0..MaxEpoch] local fencing epoch per node
    nodeLog,        \* [Nodes -> SUBSET Writes] durable writes stored on node
    nodeAccepting,  \* [Nodes -> BOOLEAN] whether node accepts writes
    routerOwner,    \* Potentially stale cached owner on client router
    routerEpoch,    \* Potentially stale cached epoch on client router
    ackedWrites     \* SUBSET Writes acknowledged to clients

vars == <<metaOwner, metaEpoch, migState, migSource, migTarget,
          nodeEpoch, nodeLog, nodeAccepting, routerOwner, routerEpoch, ackedWrites>>

\* ---------------------------------------------------------------------------
\* Initial State
\* ---------------------------------------------------------------------------

InitOwner == CHOOSE n \in Nodes : TRUE

Init ==
    /\ metaOwner = InitOwner
    /\ metaEpoch = 1
    /\ migState = "Idle"
    /\ migSource = "none"
    /\ migTarget = "none"
    /\ nodeEpoch = [n \in Nodes |-> IF n = InitOwner THEN 1 ELSE 0]
    /\ nodeLog = [n \in Nodes |-> {}]
    /\ nodeAccepting = [n \in Nodes |-> n = InitOwner]
    /\ routerOwner = InitOwner
    /\ routerEpoch = 1
    /\ ackedWrites = {}

\* ---------------------------------------------------------------------------
\* Client & Router Actions
\* ---------------------------------------------------------------------------

\* Client submits write w via router's cached (routerOwner, routerEpoch).
\* Target node enforces fencing: accepts ONLY if nodeAccepting /\ epoch matches.
ClientWrite(w) ==
    /\ w \notin ackedWrites
    /\ LET target == routerOwner
       IN /\ nodeAccepting[target]
          /\ routerEpoch = nodeEpoch[target]
          /\ nodeLog' = [nodeLog EXCEPT ![target] = @ \cup {w}]
          /\ ackedWrites' = ackedWrites \cup {w}
          /\ UNCHANGED <<metaOwner, metaEpoch, migState, migSource, migTarget,
                         nodeEpoch, nodeAccepting, routerOwner, routerEpoch>>

\* Router refreshes its cached partition map from authoritative metadata.
RefreshRouter ==
    /\ (routerOwner # metaOwner \/ routerEpoch # metaEpoch)
    /\ routerOwner' = metaOwner
    /\ routerEpoch' = metaEpoch
    /\ UNCHANGED <<metaOwner, metaEpoch, migState, migSource, migTarget,
                   nodeEpoch, nodeLog, nodeAccepting, ackedWrites>>

\* ---------------------------------------------------------------------------
\* Migration Protocol Actions
\* ---------------------------------------------------------------------------

\* Begin migrating partition from metaOwner to target (source keeps serving writes).
StartMigration(target) ==
    /\ migState = "Idle"
    /\ target # metaOwner
    /\ metaEpoch < MaxEpoch
    /\ migState' = "CatchingUp"
    /\ migSource' = metaOwner
    /\ migTarget' = target
    /\ nodeLog' = [nodeLog EXCEPT ![target] = {}]
    /\ UNCHANGED <<metaOwner, metaEpoch, nodeEpoch, nodeAccepting,
                   routerOwner, routerEpoch, ackedWrites>>

\* Background catch-up: replicate a write from source to target while source is live.
StreamCatchUp(w) ==
    /\ migState = "CatchingUp"
    /\ w \in nodeLog[migSource]
    /\ w \notin nodeLog[migTarget]
    /\ nodeLog' = [nodeLog EXCEPT ![migTarget] = @ \cup {w}]
    /\ UNCHANGED <<metaOwner, metaEpoch, migState, migSource, migTarget,
                   nodeEpoch, nodeAccepting, routerOwner, routerEpoch, ackedWrites>>

\* Freeze source: stop accepting new writes on source so final delta is bounded.
FreezeSource ==
    /\ migState = "CatchingUp"
    /\ nodeAccepting' = [nodeAccepting EXCEPT ![migSource] = FALSE]
    /\ migState' = "Frozen"
    /\ UNCHANGED <<metaOwner, metaEpoch, migSource, migTarget,
                   nodeEpoch, nodeLog, routerOwner, routerEpoch, ackedWrites>>

\* Flush remaining delta from frozen source to target.
FinalDeltaSync ==
    /\ migState = "Frozen"
    /\ nodeLog[migTarget] # nodeLog[migSource]
    /\ nodeLog' = [nodeLog EXCEPT ![migTarget] = nodeLog[migSource]]
    /\ UNCHANGED <<metaOwner, metaEpoch, migState, migSource, migTarget,
                   nodeEpoch, nodeAccepting, routerOwner, routerEpoch, ackedWrites>>

\* Atomic metadata handoff: bump epoch, transfer ownership to migTarget, enable writes.
CommitHandoff ==
    /\ migState = "Frozen"
    /\ nodeLog[migTarget] = nodeLog[migSource]
    /\ LET nextEpoch == metaEpoch + 1
       IN /\ metaEpoch' = nextEpoch
          /\ metaOwner' = migTarget
          /\ nodeEpoch' = [nodeEpoch EXCEPT ![migTarget] = nextEpoch]
          /\ nodeAccepting' = [nodeAccepting EXCEPT ![migTarget] = TRUE]
          /\ migState' = "Cutover"
          /\ UNCHANGED <<migSource, migTarget, nodeLog, routerOwner, routerEpoch, ackedWrites>>

\* Cleanup old source replica and return migration state to Idle.
CleanupSource ==
    /\ migState = "Cutover"
    /\ nodeLog' = [nodeLog EXCEPT ![migSource] = {}]
    /\ nodeEpoch' = [nodeEpoch EXCEPT ![migSource] = 0]
    /\ migState' = "Idle"
    /\ migSource' = "none"
    /\ migTarget' = "none"
    /\ UNCHANGED <<metaOwner, metaEpoch, nodeAccepting, routerOwner, routerEpoch, ackedWrites>>

\* Valid terminal state once all writes are acked, router is current, and max epoch reached.
Terminated ==
    /\ migState = "Idle"
    /\ metaEpoch = MaxEpoch
    /\ ackedWrites = Writes
    /\ routerOwner = metaOwner
    /\ routerEpoch = metaEpoch
    /\ UNCHANGED vars

\* ---------------------------------------------------------------------------
\* Specification & Fairness
\* ---------------------------------------------------------------------------

Next ==
    \/ \E w \in Writes : ClientWrite(w)
    \/ RefreshRouter
    \/ \E n \in Nodes : StartMigration(n)
    \/ \E w \in Writes : StreamCatchUp(w)
    \/ FreezeSource
    \/ FinalDeltaSync
    \/ CommitHandoff
    \/ CleanupSource
    \/ Terminated

Fairness ==
    /\ WF_vars(FreezeSource)
    /\ WF_vars(FinalDeltaSync)
    /\ WF_vars(CommitHandoff)
    /\ WF_vars(CleanupSource)
    /\ WF_vars(RefreshRouter)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---------------------------------------------------------------------------
\* Safety Invariants
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ metaOwner \in Nodes
    /\ metaEpoch \in 1..MaxEpoch
    /\ migState \in {"Idle", "CatchingUp", "Frozen", "Cutover"}
    /\ migSource \in Nodes \cup {"none"}
    /\ migTarget \in Nodes \cup {"none"}
    /\ \A n \in Nodes :
        /\ nodeEpoch[n] \in 0..MaxEpoch
        /\ nodeLog[n] \subseteq Writes
        /\ nodeAccepting[n] \in BOOLEAN
    /\ routerOwner \in Nodes
    /\ routerEpoch \in 1..MaxEpoch
    /\ ackedWrites \subseteq Writes

\* No split-brain: at most one node ever accepts writes for the partition.
SingleActiveWriter ==
    Cardinality({n \in Nodes : nodeAccepting[n]}) <= 1

\* Any node accepting writes MUST be the authoritative owner at the latest epoch.
ActiveWriterIsAuthoritative ==
    \A n \in Nodes :
        nodeAccepting[n] => (n = metaOwner /\ nodeEpoch[n] = metaEpoch)

\* Every acknowledged client write is always durable on the authoritative owner.
NoLostCommittedWrites ==
    ackedWrites \subseteq nodeLog[metaOwner]

\* Once handoff occurs (Cutover/Idle), stale source never accepts writes.
StaleSourceFenced ==
    (migState = "Cutover") => ~nodeAccepting[migSource]

\* ---------------------------------------------------------------------------
\* Liveness Properties
\* ---------------------------------------------------------------------------

\* Any migration that starts eventually finishes and returns to Idle with a live writer.
EventualMigrationCompletion ==
    (migState # "Idle") ~> (migState = "Idle" /\ nodeAccepting[metaOwner])

=============================================================================
