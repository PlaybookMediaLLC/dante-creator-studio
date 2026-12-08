---- MODULE AppcastProxyCache_Buggy ----
\* Deliberately defective single-action override using EXTENDS AppcastProxyCache:
\* Removes the `inflightCount = 0` single-flight coalescing guard (re-introducing INC-001 stampede).
EXTENDS AppcastProxyCache

StartUpstreamFetchBuggy(w) ==
    /\ workerState[w] = "idle"
    /\ cacheState /= "fresh"
    /\ backoffActive = FALSE
    \* DEFECT: missing `inflightCount = 0` guard allows concurrent upstream stampede
    /\ inflightCount < 2
    /\ inflightCount' = inflightCount + 1
    /\ redirectHops' = 0
    /\ workerState' = [workerState EXCEPT ![w] = "fetching"]
    /\ UNCHANGED <<cacheState, cacheValidated, backoffActive, servedUntrusted>>

BuggyNext ==
    \/ Next
    \/ \E w \in Workers : StartUpstreamFetchBuggy(w)

BuggySpec == Init /\ [][BuggyNext]_vars

====
