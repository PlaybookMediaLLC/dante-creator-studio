---- MODULE TakePersistenceCrashSafety ----
\* Formal specification for TakeHistoryStore (`Textream/Textream/TakeHistoryStore.swift`):
\* Enforces write-sidecar-before-index and delete-index-before-sidecar crash-safety ordering
\* so a power loss or process crash at ANY step never produces a dangling index reference.
EXTENDS Naturals

CONSTANTS Takes

VARIABLES
    sidecarExists,     \* [Takes -> BOOLEAN]: take payload JSON sidecar written durably on disk
    indexed,           \* [Takes -> BOOLEAN]: take entry present in index.json
    opState,           \* "ready" | "writing_sidecar" | "deleting_sidecar" | "crashed"
    activeTake         \* Takes \cup {"none"}

vars == <<sidecarExists, indexed, opState, activeTake>>

TypeOK ==
    /\ sidecarExists \in [Takes -> BOOLEAN]
    /\ indexed \in [Takes -> BOOLEAN]
    /\ opState \in {"ready", "writing_sidecar", "deleting_sidecar", "crashed"}
    /\ activeTake \in Takes \cup {"none"}

Init ==
    /\ sidecarExists = [t \in Takes |-> FALSE]
    /\ indexed = [t \in Takes |-> FALSE]
    /\ opState = "ready"
    /\ activeTake = "none"

\* Step 1 of Save: durably write sidecar file BEFORE updating index.json
BeginSaveWriteSidecar(t) ==
    /\ opState = "ready"
    /\ ~indexed[t]
    /\ sidecarExists' = [sidecarExists EXCEPT ![t] = TRUE]
    /\ opState' = "writing_sidecar"
    /\ activeTake' = t
    /\ UNCHANGED indexed

\* Step 2 of Save: atomically update index.json pointing to already-durable sidecar
CommitSaveUpdateIndex ==
    /\ opState = "writing_sidecar"
    /\ activeTake \in Takes
    /\ indexed' = [indexed EXCEPT ![activeTake] = TRUE]
    /\ opState' = "ready"
    /\ activeTake' = "none"
    /\ UNCHANGED sidecarExists

\* Step 1 of Delete: atomically remove take from index.json BEFORE deleting sidecar
BeginDeleteRemoveFromIndex(t) ==
    /\ opState = "ready"
    /\ indexed[t]
    /\ indexed' = [indexed EXCEPT ![t] = FALSE]
    /\ opState' = "deleting_sidecar"
    /\ activeTake' = t
    /\ UNCHANGED sidecarExists

\* Step 2 of Delete: unlink now-unreferenced sidecar file
FinishDeleteRemoveSidecar ==
    /\ opState = "deleting_sidecar"
    /\ activeTake \in Takes
    /\ sidecarExists' = [sidecarExists EXCEPT ![activeTake] = FALSE]
    /\ opState' = "ready"
    /\ activeTake' = "none"
    /\ UNCHANGED indexed

\* Process crash can occur at any non-crashed moment
Crash ==
    /\ opState /= "crashed"
    /\ opState' = "crashed"
    /\ activeTake' = "none"
    /\ UNCHANGED <<sidecarExists, indexed>>

\* Startup recovery sweeps any unindexed orphan sidecars while preserving all committed takes
RecoverFromCrash ==
    /\ opState = "crashed"
    /\ sidecarExists' = [t \in Takes |-> indexed[t]]
    /\ opState' = "ready"
    /\ activeTake' = "none"
    /\ UNCHANGED indexed

Next ==
    \/ \E t \in Takes :
        \/ BeginSaveWriteSidecar(t)
        \/ BeginDeleteRemoveFromIndex(t)
    \/ CommitSaveUpdateIndex
    \/ FinishDeleteRemoveSidecar
    \/ Crash
    \/ RecoverFromCrash

Fairness ==
    /\ WF_vars(RecoverFromCrash)
    /\ WF_vars(CommitSaveUpdateIndex \/ Crash)
    /\ WF_vars(FinishDeleteRemoveSidecar \/ Crash)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
\* Every indexed take MUST always have a durable sidecar on disk (even mid-crash!)
NoDanglingIndexEntry == \A t \in Takes : indexed[t] => sidecarExists[t]

\* ---- Temporal Liveness Properties ----
CrashEventuallyRecovers == (opState = "crashed") ~> (opState = "ready")

====
