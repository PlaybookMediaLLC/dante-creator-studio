---- MODULE SpeechResourceArbiter ----
\* Formal specification for SpeechResourceArbiter (`Textream/Vendor/DanteSynthesisKit/Sources/DanteSynthesisKit/Core/SpeechResourceArbiter.swift`):
\* Enforces mutual exclusion across ASR / TTS / Dictation / Ramble leases, zero leaked leases
\* on task cancellation/deinit, fail-closed audio route disconnection, and lease release liveness.
EXTENDS Naturals, FiniteSets

CONSTANTS Clients

VARIABLES
    activeLeases,     \* SUBSET Clients: clients currently holding exclusive speech hardware lease
    cancelledClients, \* SUBSET Clients: clients whose most recent task was cancelled
    routeAvailable,   \* BOOLEAN: whether audio hardware route is healthy
    preemptChain      \* 0..2: bounded consecutive preemptive handoffs before clean release

vars == <<activeLeases, cancelledClients, routeAvailable, preemptChain>>

TypeOK ==
    /\ activeLeases \subseteq Clients
    /\ cancelledClients \subseteq Clients
    /\ routeAvailable \in BOOLEAN
    /\ preemptChain \in 0..2

Init ==
    /\ activeLeases = {}
    /\ cancelledClients = {}
    /\ routeAvailable = TRUE
    /\ preemptChain = 0

AcquireLease(c) ==
    /\ routeAvailable = TRUE
    /\ activeLeases = {}
    /\ activeLeases' = {c}
    /\ cancelledClients' = cancelledClients \ {c}
    /\ UNCHANGED <<routeAvailable, preemptChain>>

\* Preemptive handoff: cleanly releases current holder before granting to new client
PreemptLease(c) ==
    /\ routeAvailable = TRUE
    /\ activeLeases /= {}
    /\ c \notin activeLeases
    /\ preemptChain < 2
    /\ activeLeases' = {c}
    /\ cancelledClients' = cancelledClients \ {c}
    /\ preemptChain' = preemptChain + 1
    /\ UNCHANGED routeAvailable

ReleaseLease(c) ==
    /\ c \in activeLeases
    /\ activeLeases' = activeLeases \ {c}
    /\ preemptChain' = 0
    /\ UNCHANGED <<cancelledClients, routeAvailable>>

CancelTaskCleanly(c) ==
    /\ c \in activeLeases
    /\ activeLeases' = activeLeases \ {c}
    /\ cancelledClients' = cancelledClients \cup {c}
    /\ preemptChain' = 0
    /\ UNCHANGED routeAvailable

\* Hardware route disconnect fails closed: revokes all active speech leases immediately
AudioRouteLost ==
    /\ routeAvailable = TRUE
    /\ routeAvailable' = FALSE
    /\ activeLeases' = {}
    /\ preemptChain' = 0
    /\ UNCHANGED cancelledClients

AudioRouteRestored ==
    /\ routeAvailable = FALSE
    /\ routeAvailable' = TRUE
    /\ UNCHANGED <<activeLeases, cancelledClients, preemptChain>>

Next ==
    \/ \E c \in Clients :
        \/ AcquireLease(c)
        \/ PreemptLease(c)
        \/ ReleaseLease(c)
        \/ CancelTaskCleanly(c)
    \/ AudioRouteLost
    \/ AudioRouteRestored

\* Fairness assumes only normal release/cancel progress and route recovery (never forces hardware fault AudioRouteLost).
Fairness ==
    /\ \A c \in Clients : WF_vars(ReleaseLease(c) \/ CancelTaskCleanly(c))
    /\ WF_vars(AudioRouteRestored)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
MutualExclusion == Cardinality(activeLeases) <= 1
NoLeakedLease == (cancelledClients \cap activeLeases) = {}
FailClosedOnRouteLoss == (~routeAvailable) => (activeLeases = {})

\* ---- Temporal Liveness Properties ----
LeaseEventuallyReleased == (activeLeases /= {}) ~> (activeLeases = {})
RouteEventuallyRestored == (~routeAvailable) ~> routeAvailable

====
