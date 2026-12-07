---- MODULE AppcastProxyCache_Buggy ----
\* Deliberately defective model reproducing the pre-fix cache stampede bug in appcast.ts
\* (missing inflightFetch coalescing). TLC MUST produce a counterexample violating
\* BoundedConcurrentUpstreamFetches when w1 and w2 both start upstream fetches concurrently.
EXTENDS Naturals

CONSTANTS Workers, MaxHops

VARIABLES
    cacheState,
    cacheValidated,
    backoffActive,
    inflightCount,
    redirectHops,
    workerState,
    servedUntrusted

vars == <<cacheState, cacheValidated, backoffActive, inflightCount, redirectHops, workerState, servedUntrusted>>

TypeOK ==
    /\ cacheState \in {"empty", "fresh", "expired"}
    /\ cacheValidated \in BOOLEAN
    /\ backoffActive \in BOOLEAN
    /\ inflightCount \in 0..2
    /\ redirectHops \in 0..MaxHops
    /\ workerState \in [Workers -> {"idle", "fetching"}]
    /\ servedUntrusted \in BOOLEAN

Init ==
    /\ cacheState = "empty"
    /\ cacheValidated = FALSE
    /\ backoffActive = FALSE
    /\ inflightCount = 0
    /\ redirectHops = 0
    /\ workerState = [w \in Workers |-> "idle"]
    /\ servedUntrusted = FALSE

\* DEFECT: omits `inflightCount = 0` check, allowing stampede!
StartUpstreamFetchBuggy(w) ==
    /\ workerState[w] = "idle"
    /\ cacheState /= "fresh"
    /\ backoffActive = FALSE
    /\ inflightCount' = inflightCount + 1
    /\ workerState' = [workerState EXCEPT ![w] = "fetching"]
    /\ UNCHANGED <<cacheState, cacheValidated, backoffActive, redirectHops, servedUntrusted>>

CompleteFetchValid(w) ==
    /\ workerState[w] = "fetching"
    /\ cacheState' = "fresh"
    /\ cacheValidated' = TRUE
    /\ backoffActive' = FALSE
    /\ inflightCount' = inflightCount - 1
    /\ workerState' = [workerState EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<redirectHops, servedUntrusted>>

Next ==
    \E w \in Workers : StartUpstreamFetchBuggy(w) \/ CompleteFetchValid(w)

Spec == Init /\ [][Next]_vars

BoundedConcurrentUpstreamFetches == inflightCount <= 1

====
