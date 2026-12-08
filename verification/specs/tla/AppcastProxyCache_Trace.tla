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
       \* Precondition: no concurrent upstream fetch already in flight
       /\ inflightCount = 0
       \* Post-state: exactly 1 in-flight fetch, backoff clear, cacheValidated preserved
       /\ ev.inflightCount = 1
       /\ ev.backoffActive = FALSE
       /\ ev.cacheValidated = cacheValidated
       /\ (cacheState = "empty") => (ev.cacheState = "empty")
       /\ (cacheState /= "empty") => (ev.cacheState = "stale")
    \/ /\ ev.action = "CoalesceInflight"
       \* Precondition: an upstream fetch must already be in flight
       /\ inflightCount = 1
       \* Post-state: still 1 in-flight fetch, cache & backoff unchanged
       /\ ev.inflightCount = 1
       /\ ev.cacheValidated = cacheValidated
       /\ ev.backoffActive = backoffActive
    \/ /\ ev.action = "CompleteFetchValid"
       \* Precondition: must complete an in-flight upstream fetch
       /\ inflightCount = 1
       \* Post-state: fresh validated cache, backoff cleared, inflightCount returns to 0
       /\ ev.cacheState = "fresh"
       /\ ev.cacheValidated = TRUE
       /\ ev.backoffActive = FALSE
       /\ ev.inflightCount = 0
    \/ /\ ev.action = "CompleteFetchInvalidOrFailed"
       \* Precondition: must complete an in-flight upstream fetch
       /\ inflightCount = 1
       \* Post-state: backoff activated, inflightCount returns to 0, validated flag preserved
       /\ ev.backoffActive = TRUE
       /\ ev.inflightCount = 0
       /\ ev.cacheValidated = cacheValidated
       /\ (cacheState = "empty") => (ev.cacheState = "empty")
    \/ /\ ev.action = "ServeFreshCache"
       \* Precondition: validated fresh cache
       /\ cacheState = "fresh"
       /\ cacheValidated = TRUE
       \* Post-state: still fresh & validated, inflightCount unchanged
       /\ ev.cacheState = "fresh"
       /\ ev.cacheValidated = TRUE
       /\ ev.inflightCount = inflightCount
    \/ /\ ev.action = "ServeBackoffStale"
       \* Precondition: backoff active and previously validated cache exists
       /\ backoffActive = TRUE
       /\ cacheValidated = TRUE
       \* Post-state: backoff still active, stale validated cache served
       /\ ev.backoffActive = TRUE
       /\ ev.cacheValidated = TRUE
       /\ ev.cacheState = "stale"
       /\ ev.inflightCount = inflightCount
    \/ /\ ev.action = "ServeBackoffUnavailable"
       \* Precondition: backoff active and cache is empty
       /\ backoffActive = TRUE
       /\ cacheState = "empty"
       /\ cacheValidated = FALSE
       \* Post-state: backoff active, empty unvalidated cache
       /\ ev.backoffActive = TRUE
       /\ ev.cacheState = "empty"
       /\ ev.cacheValidated = FALSE
       /\ ev.inflightCount = inflightCount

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
