---- MODULE AppcastProxyCache_Trace ----
\* Runtime Trace Validation Specification (`ADR-006`):
\* Replays a concrete runtime event sequence captured from `web/src/server/appcast.ts`
\* via `_setAppcastTraceSinkForTests(...)` and proves that EVERY observed runtime state
\* transition refines `AppcastProxyCache`'s safety invariants (`BoundedConcurrentUpstreamFetches`,
\* `CacheImpliesValidated`, and valid action preconditions).
EXTENDS Naturals, Sequences, AppcastRuntimeTrace

VARIABLES
    step,
    cacheState,
    cacheValidated,
    backoffActive,
    inflightCount,
    invalidStep

vars == <<step, cacheState, cacheValidated, backoffActive, inflightCount, invalidStep>>

Init ==
    /\ step = 0
    /\ cacheState = "empty"
    /\ cacheValidated = FALSE
    /\ backoffActive = FALSE
    /\ inflightCount = 0
    /\ invalidStep = FALSE

ValidTransition(ev) ==
    \/ /\ ev.action = "StartUpstreamFetch"
       /\ ev.inflightCount = 1
       /\ ev.backoffActive = FALSE
    \/ /\ ev.action = "CoalesceInflight"
       /\ ev.inflightCount = 1
    \/ /\ ev.action = "CompleteFetchValid"
       /\ ev.cacheState = "fresh"
       /\ ev.cacheValidated = TRUE
       /\ ev.backoffActive = FALSE
       /\ ev.inflightCount = 0
    \/ /\ ev.action = "CompleteFetchInvalidOrFailed"
       /\ ev.backoffActive = TRUE
       /\ ev.inflightCount = 0
    \/ /\ ev.action = "ServeFreshCache"
       /\ ev.cacheState = "fresh"
       /\ ev.cacheValidated = TRUE
    \/ /\ ev.action = "ServeBackoffStale"
       /\ ev.backoffActive = TRUE
       /\ ev.cacheValidated = TRUE
    \/ /\ ev.action = "ServeBackoffUnavailable"
       /\ ev.backoffActive = TRUE
       /\ ev.cacheState = "empty"

AdvanceTrace ==
    /\ step < Len(Trace)
    /\ LET ev == Trace[step + 1] IN
       /\ step' = step + 1
       /\ cacheState' = ev.cacheState
       /\ cacheValidated' = ev.cacheValidated
       /\ backoffActive' = ev.backoffActive
       /\ inflightCount' = ev.inflightCount
       /\ invalidStep' = (invalidStep \/ ~ValidTransition(ev))

TraceFinished ==
    /\ step = Len(Trace)
    /\ UNCHANGED vars

Next == AdvanceTrace \/ TraceFinished

Spec == Init /\ [][Next]_vars

\* ---- Trace Conformance Invariants ----
TraceTypeOK ==
    /\ step \in 0..Len(Trace)
    /\ cacheState \in {"empty", "fresh", "stale"}
    /\ cacheValidated \in BOOLEAN
    /\ backoffActive \in BOOLEAN
    /\ inflightCount \in 0..2
    /\ invalidStep \in BOOLEAN

TraceBoundedInflight == inflightCount <= 1
TraceCacheImpliesValidated == (cacheState /= "empty") => cacheValidated
TraceAllTransitionsValid == ~invalidStep

====
