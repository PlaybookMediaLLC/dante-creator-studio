---- MODULE ScriptTrashAndSync ----
EXTENDS Naturals, FiniteSets

CONSTANTS Devices, Scripts, MaxClock

VARIABLES
    status,                   \* [Devices -> [Scripts -> "active" | "trashed" | "purged"]]
    hasContent,               \* [Devices -> [Scripts -> BOOLEAN]]
    updatedAt,                \* [Devices -> [Scripts -> 0..MaxClock]]
    purgedClock,              \* [Scripts -> 0..MaxClock] (0 means never purged)
    staleResurrection         \* BOOLEAN: TRUE if a purged script ever became active via stale merge

vars == <<status, hasContent, updatedAt, purgedClock, staleResurrection>>

ActiveScripts(d) == {s \in Scripts : status[d][s] = "active"}

TypeOK ==
    /\ status \in [Devices -> [Scripts -> {"active", "trashed", "purged"}]]
    /\ hasContent \in [Devices -> [Scripts -> BOOLEAN]]
    /\ updatedAt \in [Devices -> [Scripts -> 0..MaxClock]]
    /\ purgedClock \in [Scripts -> 0..MaxClock]
    /\ staleResurrection \in BOOLEAN

Init ==
    /\ status = [d \in Devices |-> [s \in Scripts |-> "active"]]
    /\ hasContent = [d \in Devices |-> [s \in Scripts |-> TRUE]]
    /\ updatedAt = [d \in Devices |-> [s \in Scripts |-> 1]]
    /\ purgedClock = [s \in Scripts |-> 0]
    /\ staleResurrection = FALSE

\* Edit an active script on device d with strictly monotonic timestamp
EditActive(d, s) ==
    /\ status[d][s] = "active"
    /\ updatedAt[d][s] < MaxClock
    /\ updatedAt' = [updatedAt EXCEPT ![d][s] = @ + 1]
    /\ hasContent' = [hasContent EXCEPT ![d][s] = TRUE]
    /\ UNCHANGED <<status, purgedClock, staleResurrection>>

\* Soft-delete refuses if active count <= 1
SoftDelete(d, s) ==
    /\ status[d][s] = "active"
    /\ Cardinality(ActiveScripts(d)) > 1
    /\ updatedAt[d][s] < MaxClock
    /\ status' = [status EXCEPT ![d][s] = "trashed"]
    /\ updatedAt' = [updatedAt EXCEPT ![d][s] = @ + 1]
    /\ UNCHANGED <<hasContent, purgedClock, staleResurrection>>

\* Restore trashed (not purged) script
Restore(d, s) ==
    /\ status[d][s] = "trashed"
    /\ updatedAt[d][s] < MaxClock
    /\ status' = [status EXCEPT ![d][s] = "active"]
    /\ updatedAt' = [updatedAt EXCEPT ![d][s] = @ + 1]
    /\ UNCHANGED <<hasContent, purgedClock, staleResurrection>>

\* Permanent purge scrubs all content and records authoritative purgedClock
PermanentPurge(d, s) ==
    /\ status[d][s] = "trashed"
    /\ updatedAt[d][s] < MaxClock
    /\ LET newT == updatedAt[d][s] + 1 IN
       /\ status' = [status EXCEPT ![d][s] = "purged"]
       /\ hasContent' = [hasContent EXCEPT ![d][s] = FALSE]
       /\ updatedAt' = [updatedAt EXCEPT ![d][s] = newT]
       /\ purgedClock' = [purgedClock EXCEPT ![s] = IF newT > @ THEN newT ELSE @]
       /\ UNCHANGED staleResurrection

\* LWW sync from src -> dst: purged tombstones strictly dominate older or equal edits,
\* and dst always preserves >=1 active script.
SyncScript(src, dst, s) ==
    /\ src /= dst
    /\ LET srcSt == status[src][s]
           dstSt == status[dst][s]
           srcT  == updatedAt[src][s]
           dstT  == updatedAt[dst][s]
           \* Purged wins over non-purged regardless of clock skew if tombstone is retained
           srcWins ==
               \/ (srcSt = "purged" /\ dstSt /= "purged")
               \/ (dstSt /= "purged" /\ srcT > dstT)
               \/ (srcSt = "purged" /\ dstSt = "purged" /\ srcT > dstT)
           wouldEmptyActive == (dstSt = "active" /\ srcSt /= "active" /\ Cardinality(ActiveScripts(dst)) <= 1)
       IN
       IF srcWins /\ ~wouldEmptyActive
       THEN /\ status' = [status EXCEPT ![dst][s] = srcSt]
            /\ hasContent' = [hasContent EXCEPT ![dst][s] = IF srcSt = "purged" THEN FALSE ELSE hasContent[src][s]]
            /\ updatedAt' = [updatedAt EXCEPT ![dst][s] = srcT]
            /\ staleResurrection' = (staleResurrection \/ (purgedClock[s] > 0 /\ srcSt = "active" /\ srcT <= purgedClock[s]))
            /\ UNCHANGED purgedClock
       ELSE UNCHANGED vars

Next ==
    \/ \E d \in Devices, s \in Scripts :
        \/ EditActive(d, s)
        \/ SoftDelete(d, s)
        \/ Restore(d, s)
        \/ PermanentPurge(d, s)
    \/ \E src \in Devices, dst \in Devices, s \in Scripts :
        SyncScript(src, dst, s)

Fairness ==
    /\ \A src \in Devices, dst \in Devices, s \in Scripts :
        WF_vars(src /= dst /\ status[src][s] = "purged" /\ status[dst][s] /= "purged" /\ SyncScript(src, dst, s))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
AtLeastOneActiveScript == \A d \in Devices : Cardinality(ActiveScripts(d)) >= 1
PurgedContentAlwaysScrubbed == \A d \in Devices, s \in Scripts : status[d][s] = "purged" => ~hasContent[d][s]
NoStaleResurrection == ~staleResurrection

\* ---- Temporal Liveness Properties ----
PurgedEventuallyPropagates ==
    \A s \in Scripts :
        (\E d \in Devices : status[d][s] = "purged")
            ~> (\A d \in Devices : status[d][s] = "purged" \/ Cardinality(ActiveScripts(d)) = 1)

====
