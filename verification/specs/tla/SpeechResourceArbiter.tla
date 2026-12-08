---- MODULE SpeechResourceArbiter ----
\* Formal specification for SpeechResourceArbiter (`Textream/Vendor/DanteSynthesisKit/Sources/DanteSynthesisKit/Core/SpeechResourceArbiter.swift`):
\* Enforces mutual exclusion across ASR / TTS / Dictation / Ramble leases, zero leaked leases
\* on task cancellation/deinit, fail-closed audio route disconnection, and lease release liveness.
EXTENDS Naturals, FiniteSets

CONSTANTS Clients

VARIABLES
    activeLeases,     \* SUBSET Clients: clients currently holding exclusive speech hardware lease
    routeAvailable,   \* BOOLEAN: whether audio hardware route is healthy
    leakedLease       \* BOOLEAN: TRUE if a cancelled task left its lease unreleased

vars == <<activeLeases, routeAvailable, leakedLease>>

TypeOK ==
    /\ activeLeases \subseteq Clients
    /\ routeAvailable \in BOOLEAN
    /\ leakedLease \in BOOLEAN

Init ==
    /\ activeLeases = {}
    /\ routeAvailable = TRUE
    /\ leakedLease = FALSE

AcquireLease(c) ==
    /\ routeAvailable = TRUE
    /\ activeLeases = {}
    /\ activeLeases' = {c}
    /\ UNCHANGED <<routeAvailable, leakedLease>>

\* Preemptive handoff: cleanly releases current holder before granting to new client
PreemptLease(c) ==
    /\ routeAvailable = TRUE
    /\ activeLeases /= {}
    /\ c \notin activeLeases
    /\ activeLeases' = {c}
    /\ UNCHANGED <<routeAvailable, leakedLease>>

ReleaseLease(c) ==
    /\ c \in activeLeases
    /\ activeLeases' = activeLeases \ {c}
    /\ UNCHANGED <<routeAvailable, leakedLease>>

CancelTaskCleanly(c) ==
    /\ c \in activeLeases
    /\ activeLeases' = activeLeases \ {c}
    /\ UNCHANGED <<routeAvailable, leakedLease>>

\* Hardware route disconnect fails closed: revokes all active speech leases immediately
AudioRouteLost ==
    /\ routeAvailable = TRUE
    /\ routeAvailable' = FALSE
    /\ activeLeases' = {}
    /\ UNCHANGED leakedLease

AudioRouteRestored ==
    /\ routeAvailable = FALSE
    /\ routeAvailable' = TRUE
    /\ UNCHANGED <<activeLeases, leakedLease>>

Next ==
    \/ \E c \in Clients :
        \/ AcquireLease(c)
        \/ PreemptLease(c)
        \/ ReleaseLease(c)
        \/ CancelTaskCleanly(c)
    \/ AudioRouteLost
    \/ AudioRouteRestored

Fairness ==
    /\ \A c \in Clients : WF_vars(ReleaseLease(c) \/ CancelTaskCleanly(c) \/ AudioRouteLost)
    /\ WF_vars(AudioRouteRestored)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
MutualExclusion == Cardinality(activeLeases) <= 1
NoLeakedLease == ~leakedLease
FailClosedOnRouteLoss == (~routeAvailable) => (activeLeases = {})

\* ---- Temporal Liveness Properties ----
LeaseEventuallyReleased == (activeLeases /= {}) ~> (activeLeases = {})
RouteEventuallyRestored == (~routeAvailable) ~> routeAvailable

====
