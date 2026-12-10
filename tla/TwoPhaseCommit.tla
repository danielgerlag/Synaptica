--------------------------- MODULE TwoPhaseCommit ---------------------------
(*
 * Formal model of Synaptica's multi-partition Two-Phase Commit (2PC) protocol:
 *   - crates/synaptica-cluster/src/distributed_tx.rs (TwoPhaseCoordinator, DistributedTxLog)
 *
 * Models a 2PC coordinator with a durable WAL, multiple partition participants,
 * transient participant failures / message drops, coordinator crashes at any
 * step, and crash recovery replaying persisted decisions until completion.
 *
 * Protocol defects caught during modeling and fixed in Rust:
 *   1. abort() previously accepted transactions in Committing state (after
 *      LogEntry::Commit was written and some participants committed), allowing
 *      split-brain Commit+Abort across participants. Fixed by forbidding abort()
 *      once Committing/Committed is reached.
 *   2. commit() previously rejected retries from Committing state when a
 *      participant returned a transient error. Fixed by making commit()
 *      idempotently retryable from Committing (and abort() from Aborting).
 *   3. WAL previously lacked a Complete marker and coordinator recovery only
 *      reported Prepare-only in-doubt IDs without resolving Committing/Aborting
 *      transactions after a crash. Fixed with LogEntry::Complete and full WAL
 *      recovery (replay Commit, replay Abort, or Presumed Abort for Prepare-only).
 *)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Participants, \* Set of partition participants, e.g. {p1, p2, p3}
    MaxCrashes    \* Maximum coordinator crashes to model

ASSUME Participants # {} /\ MaxCrashes >= 0

VARIABLES
    coordState,  \* Coordinator state
    coordWal,    \* Durable WAL entries: SUBSET {"Prepare", "Commit", "Abort", "Complete"}
    votes,       \* [Participants -> {"none", "yes", "no"}] volatile coordinator knowledge
    acked,       \* [Participants -> BOOLEAN] volatile Phase-2 ack tracker
    partState,   \* [Participants -> {"Working", "Prepared", "Committed", "Aborted"}]
    crashes      \* Crash counter

vars == <<coordState, coordWal, votes, acked, partState, crashes>>

\* ---------------------------------------------------------------------------
\* Initial State
\* ---------------------------------------------------------------------------

Init ==
    /\ coordState = "Initiated"
    /\ coordWal = {}
    /\ votes = [p \in Participants |-> "none"]
    /\ acked = [p \in Participants |-> FALSE]
    /\ partState = [p \in Participants |-> "Working"]
    /\ crashes = 0

\* ---------------------------------------------------------------------------
\* Phase 1: Prepare
\* ---------------------------------------------------------------------------

\* Coordinator records Prepare intent durably in WAL before contacting participants.
StartPrepare ==
    /\ coordState = "Initiated"
    /\ coordState' = "Preparing"
    /\ coordWal' = coordWal \cup {"Prepare"}
    /\ UNCHANGED <<votes, acked, partState, crashes>>

\* Participant p prepares and votes YES (idempotent if already Prepared).
ParticipantVoteYes(p) ==
    /\ coordState = "Preparing"
    /\ votes[p] = "none"
    /\ partState[p] \in {"Working", "Prepared"}
    /\ partState' = [partState EXCEPT ![p] = "Prepared"]
    /\ votes' = [votes EXCEPT ![p] = "yes"]
    /\ UNCHANGED <<coordState, coordWal, acked, crashes>>

\* Participant p votes NO and locally aborts.
ParticipantVoteNo(p) ==
    /\ coordState = "Preparing"
    /\ votes[p] = "none"
    /\ partState[p] = "Working"
    /\ partState' = [partState EXCEPT ![p] = "Aborted"]
    /\ votes' = [votes EXCEPT ![p] = "no"]
    /\ UNCHANGED <<coordState, coordWal, acked, crashes>>

\* All participants voted YES -> coordinator moves to Prepared.
FinishPrepareYes ==
    /\ coordState = "Preparing"
    /\ \A p \in Participants : votes[p] = "yes"
    /\ coordState' = "Prepared"
    /\ UNCHANGED <<coordWal, votes, acked, partState, crashes>>

\* ---------------------------------------------------------------------------
\* Phase 2: Commit or Abort Decision
\* ---------------------------------------------------------------------------

\* Coordinator decides COMMIT: durably log Commit BEFORE contacting participants.
DecideCommit ==
    /\ coordState = "Prepared"
    /\ coordWal' = coordWal \cup {"Commit"}
    /\ coordState' = "Committing"
    /\ UNCHANGED <<votes, acked, partState, crashes>>

\* Coordinator decides ABORT: allowed ONLY before a Commit decision is logged
\* (Initiated, Preparing, or Prepared). Never allowed from Committing/Committed.
DecideAbort ==
    /\ coordState \in {"Initiated", "Preparing", "Prepared"}
    /\ "Commit" \notin coordWal
    /\ coordWal' = coordWal \cup {"Abort"}
    /\ coordState' = "Aborting"
    /\ UNCHANGED <<votes, acked, partState, crashes>>

\* Deliver idempotent Commit to participant p (retryable after transient failure/crash).
SendCommit(p) ==
    /\ coordState = "Committing"
    /\ ~acked[p]
    /\ partState[p] \in {"Prepared", "Committed"}
    /\ partState' = [partState EXCEPT ![p] = "Committed"]
    /\ acked' = [acked EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<coordState, coordWal, votes, crashes>>

\* All participants acknowledged Commit -> log Complete and transition to Committed.
FinishCommit ==
    /\ coordState = "Committing"
    /\ \A p \in Participants : acked[p]
    /\ coordWal' = coordWal \cup {"Complete"}
    /\ coordState' = "Committed"
    /\ UNCHANGED <<votes, acked, partState, crashes>>

\* Deliver idempotent Abort to participant p.
SendAbort(p) ==
    /\ coordState = "Aborting"
    /\ ~acked[p]
    /\ partState[p] \in {"Working", "Prepared", "Aborted"}
    /\ partState' = [partState EXCEPT ![p] = "Aborted"]
    /\ acked' = [acked EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<coordState, coordWal, votes, crashes>>

\* All participants acknowledged Abort -> log Complete and transition to Aborted.
FinishAbort ==
    /\ coordState = "Aborting"
    /\ \A p \in Participants : acked[p]
    /\ coordWal' = coordWal \cup {"Complete"}
    /\ coordState' = "Aborted"
    /\ UNCHANGED <<votes, acked, partState, crashes>>

\* ---------------------------------------------------------------------------
\* Coordinator Crash & WAL Recovery
\* ---------------------------------------------------------------------------

\* Coordinator crashes at any non-crashed state; volatile state is lost, WAL survives.
CoordinatorCrash ==
    /\ crashes < MaxCrashes
    /\ coordState # "Crashed"
    /\ crashes' = crashes + 1
    /\ coordState' = "Crashed"
    /\ votes' = [p \in Participants |-> "none"]
    /\ acked' = [p \in Participants |-> FALSE]
    /\ UNCHANGED <<coordWal, partState>>

\* Coordinator recovers from durable WAL:
\*   - Complete + Commit -> Committed
\*   - Complete + Abort  -> Aborted
\*   - Commit (not Complete) -> Committing (replay Commit to all participants)
\*   - Abort  (not Complete) -> Aborting   (replay Abort to all participants)
\*   - Prepare only (in-doubt) -> Presumed Abort: log Abort, enter Aborting
\*   - Empty WAL -> Aborted (no participant was ever contacted)
CoordinatorRecover ==
    /\ coordState = "Crashed"
    /\ IF "Complete" \in coordWal /\ "Commit" \in coordWal THEN
          /\ coordState' = "Committed"
          /\ UNCHANGED coordWal
       ELSE IF "Complete" \in coordWal /\ "Abort" \in coordWal THEN
          /\ coordState' = "Aborted"
          /\ UNCHANGED coordWal
       ELSE IF "Commit" \in coordWal THEN
          /\ coordState' = "Committing"
          /\ UNCHANGED coordWal
       ELSE IF "Abort" \in coordWal THEN
          /\ coordState' = "Aborting"
          /\ UNCHANGED coordWal
       ELSE IF "Prepare" \in coordWal THEN
          /\ coordWal' = coordWal \cup {"Abort"}
          /\ coordState' = "Aborting"
       ELSE
          /\ coordState' = "Aborted"
          /\ UNCHANGED coordWal
    /\ UNCHANGED <<votes, acked, partState, crashes>>

\* Valid terminal state once transaction has durably committed or aborted.
Terminated ==
    /\ coordState \in {"Committed", "Aborted"}
    /\ UNCHANGED vars

\* ---------------------------------------------------------------------------
\* Specification & Fairness
\* ---------------------------------------------------------------------------

Next ==
    \/ StartPrepare
    \/ \E p \in Participants : ParticipantVoteYes(p)
    \/ \E p \in Participants : ParticipantVoteNo(p)
    \/ FinishPrepareYes
    \/ DecideCommit
    \/ DecideAbort
    \/ \E p \in Participants : SendCommit(p)
    \/ FinishCommit
    \/ \E p \in Participants : SendAbort(p)
    \/ FinishAbort
    \/ CoordinatorCrash
    \/ CoordinatorRecover
    \/ Terminated

\* Weak fairness on recovery and Phase-2 delivery ensures every decided or
\* in-doubt transaction eventually completes (once crashes stop).
Fairness ==
    /\ WF_vars(CoordinatorRecover)
    /\ WF_vars(FinishCommit)
    /\ WF_vars(FinishAbort)
    /\ \A p \in Participants : WF_vars(SendCommit(p))
    /\ \A p \in Participants : WF_vars(SendAbort(p))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---------------------------------------------------------------------------
\* Safety Invariants
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ coordState \in {"Initiated", "Preparing", "Prepared", "Committing",
                       "Committed", "Aborting", "Aborted", "Crashed"}
    /\ coordWal \subseteq {"Prepare", "Commit", "Abort", "Complete"}
    /\ \A p \in Participants :
        /\ votes[p] \in {"none", "yes", "no"}
        /\ acked[p] \in BOOLEAN
        /\ partState[p] \in {"Working", "Prepared", "Committed", "Aborted"}
    /\ crashes \in 0..MaxCrashes

\* Atomicity: no two participants can ever reach opposite terminal outcomes.
Atomicity ==
    ~(\E p1, p2 \in Participants :
        partState[p1] = "Committed" /\ partState[p2] = "Aborted")

\* Decision stability: WAL never contains both Commit and Abort.
DecisionStability ==
    ~("Commit" \in coordWal /\ "Abort" \in coordWal)

\* Validity: Commit is never logged unless every participant reached Prepared/Committed.
CommitValidity ==
    ("Commit" \in coordWal) =>
        (\A p \in Participants : partState[p] \in {"Prepared", "Committed"})

\* No participant commits unless the coordinator durably logged Commit.
NoUnilateralCommit ==
    (\E p \in Participants : partState[p] = "Committed") =>
        ("Commit" \in coordWal)

\* Once Complete is logged, all participants agree on the logged terminal outcome.
CompleteAgreement ==
    ("Complete" \in coordWal) =>
        \/ ("Commit" \in coordWal /\ \A p \in Participants : partState[p] = "Committed")
        \/ ("Abort" \in coordWal  /\ \A p \in Participants : partState[p] = "Aborted")

\* ---------------------------------------------------------------------------
\* Liveness Properties
\* ---------------------------------------------------------------------------

\* Once Commit is logged, all participants eventually commit and coordinator finishes.
CommitEventuallyCompletes ==
    ("Commit" \in coordWal) ~>
        (coordState = "Committed" /\ \A p \in Participants : partState[p] = "Committed")

\* Once Abort is logged, all participants eventually abort and coordinator finishes.
AbortEventuallyCompletes ==
    ("Abort" \in coordWal) ~>
        (coordState = "Aborted" /\ \A p \in Participants : partState[p] = "Aborted")

=============================================================================
