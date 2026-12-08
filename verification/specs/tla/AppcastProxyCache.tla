---- MODULE AppcastProxyCache ----
EXTENDS Naturals

CONSTANTS Workers, MaxHops

VARIABLES
    cacheState,        \* "empty" | "fresh" | "expired"
    cacheValidated,    \* BOOLEAN: cached XML passed Ed25519 + allowlist + DTD checks
    backoffActive,     \* BOOLEAN: 60s failure backoff active
    inflightCount,     \* Nat: number of concurrent upstream fetches in flight
    redirectHops,      \* 0..MaxHops
    workerState,       \* [Workers -> "idle" | "fetching" | "waiting_coalesced"]
    servedUntrusted    \* BOOLEAN: TRUE if an unvalidated payload was ever served

vars == <<cacheState, cacheValidated, backoffActive, inflightCount, redirectHops, workerState, servedUntrusted>>

TypeOK ==
    /\ cacheState \in {"empty", "fresh", "expired"}
    /\ cacheValidated \in BOOLEAN
    /\ backoffActive \in BOOLEAN
    /\ inflightCount \in 0..2
    /\ redirectHops \in 0..MaxHops
    /\ workerState \in [Workers -> {"idle", "fetching", "waiting_coalesced"}]
    /\ servedUntrusted \in BOOLEAN

Init ==
    /\ cacheState = "empty"
    /\ cacheValidated = FALSE
    /\ backoffActive = FALSE
    /\ inflightCount = 0
    /\ redirectHops = 0
    /\ workerState = [w \in Workers |-> "idle"]
    /\ servedUntrusted = FALSE

\* Fast path: fresh cache hit serves validated XML without upstream fetch
ServeFreshCache(w) ==
    /\ workerState[w] = "idle"
    /\ cacheState = "fresh"
    /\ servedUntrusted' = (servedUntrusted \/ ~cacheValidated)
    /\ UNCHANGED <<cacheState, cacheValidated, backoffActive, inflightCount, redirectHops, workerState>>

\* Fast path: backoff serves validated stale cache if present, else 503 (never untrusted)
ServeDuringBackoff(w) ==
    /\ workerState[w] = "idle"
    /\ cacheState /= "fresh"
    /\ backoffActive = TRUE
    /\ servedUntrusted' = IF cacheState = "expired" THEN (servedUntrusted \/ ~cacheValidated) ELSE servedUntrusted
    /\ UNCHANGED <<cacheState, cacheValidated, backoffActive, inflightCount, redirectHops, workerState>>

\* Start upstream fetch ONLY when no fetch is currently in flight (single-flight coalescing)
StartUpstreamFetch(w) ==
    /\ workerState[w] = "idle"
    /\ cacheState /= "fresh"
    /\ backoffActive = FALSE
    /\ inflightCount = 0
    /\ inflightCount' = inflightCount + 1
    /\ redirectHops' = 0
    /\ workerState' = [workerState EXCEPT ![w] = "fetching"]
    /\ UNCHANGED <<cacheState, cacheValidated, backoffActive, servedUntrusted>>

\* Concurrent caller joins existing inflightFetch instead of launching a duplicate request
JoinInflightFetch(w) ==
    /\ workerState[w] = "idle"
    /\ cacheState /= "fresh"
    /\ backoffActive = FALSE
    /\ inflightCount > 0
    /\ workerState' = [workerState EXCEPT ![w] = "waiting_coalesced"]
    /\ UNCHANGED <<cacheState, cacheValidated, backoffActive, inflightCount, redirectHops, servedUntrusted>>

\* Follow one allowlisted HTTPS redirect hop while within MAX_REDIRECT_HOPS
FollowAllowedRedirect(w) ==
    /\ workerState[w] = "fetching"
    /\ redirectHops < MaxHops
    /\ redirectHops' = redirectHops + 1
    /\ UNCHANGED <<cacheState, cacheValidated, backoffActive, inflightCount, workerState, servedUntrusted>>

\* Upstream returns valid signed XML: cache updated, backoff cleared, coalesced waiters released
CompleteFetchValid(w) ==
    /\ workerState[w] = "fetching"
    /\ cacheState' = "fresh"
    /\ cacheValidated' = TRUE
    /\ backoffActive' = FALSE
    /\ inflightCount' = inflightCount - 1
    /\ redirectHops' = 0
    /\ workerState' = [x \in Workers |-> IF x = w \/ workerState[x] = "waiting_coalesced" THEN "idle" ELSE workerState[x]]
    /\ UNCHANGED servedUntrusted

\* Upstream fails, redirects to untrusted host, exceeds hop cap, or returns invalid/oversized XML:
\* never caches invalid payload, activates backoff, serves validated stale if available else 502/503
CompleteFetchInvalidOrFailed(w) ==
    /\ workerState[w] = "fetching"
    /\ backoffActive' = TRUE
    /\ inflightCount' = inflightCount - 1
    /\ redirectHops' = 0
    /\ workerState' = [x \in Workers |-> IF x = w \/ workerState[x] = "waiting_coalesced" THEN "idle" ELSE workerState[x]]
    /\ servedUntrusted' = IF cacheState = "expired" THEN (servedUntrusted \/ ~cacheValidated) ELSE servedUntrusted
    /\ UNCHANGED <<cacheState, cacheValidated>>

\* TTL expiry transitions fresh cache -> expired (preserving validated stale payload)
ExpireCacheTTL ==
    /\ cacheState = "fresh"
    /\ cacheState' = "expired"
    /\ UNCHANGED <<cacheValidated, backoffActive, inflightCount, redirectHops, workerState, servedUntrusted>>

\* Failure backoff expires
ExpireBackoff ==
    /\ backoffActive = TRUE
    /\ backoffActive' = FALSE
    /\ UNCHANGED <<cacheState, cacheValidated, inflightCount, redirectHops, workerState, servedUntrusted>>

Next ==
    \/ \E w \in Workers :
        \/ ServeFreshCache(w)
        \/ ServeDuringBackoff(w)
        \/ StartUpstreamFetch(w)
        \/ JoinInflightFetch(w)
        \/ FollowAllowedRedirect(w)
        \/ CompleteFetchValid(w)
        \/ CompleteFetchInvalidOrFailed(w)
    \/ ExpireCacheTTL
    \/ ExpireBackoff

Fairness ==
    /\ \A w \in Workers : WF_vars(CompleteFetchValid(w) \/ CompleteFetchInvalidOrFailed(w))
    /\ WF_vars(ExpireBackoff)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
BoundedConcurrentUpstreamFetches == inflightCount <= 1
NoUntrustedPayloadServed == ~servedUntrusted
RedirectHopBound == redirectHops <= MaxHops
CacheImpliesValidated == (cacheState /= "empty") => cacheValidated

\* ---- Temporal Liveness Properties ----
InflightEventuallyCompletes == (inflightCount > 0) ~> (inflightCount = 0)
CoalescedWaitersEventuallyReleased ==
    \A w \in Workers : (workerState[w] = "waiting_coalesced") ~> (workerState[w] = "idle")

====
