---- MODULE ScriptTrashAndSync_Buggy ----
\* Deliberately defective single-action override using EXTENDS ScriptTrashAndSync:
\* Prunes a purged tombstone after retention expiry so the real SyncScript action
\* resurrects the purged script from an offline peer's stale active copy.
EXTENDS ScriptTrashAndSync

PruneTombstoneBuggy(d, s) ==
    /\ status[d][s] = "purged"
    \* DEFECT: drops tombstone (resets status to trashed at clock 0), allowing stale peer sync to resurrect
    /\ status' = [status EXCEPT ![d][s] = "trashed"]
    /\ updatedAt' = [updatedAt EXCEPT ![d][s] = 0]
    /\ UNCHANGED <<hasContent, purgedClock, staleResurrection>>

BuggyNext ==
    \/ Next
    \/ \E d \in Devices, s \in Scripts : PruneTombstoneBuggy(d, s)

BuggySpec == Init /\ [][BuggyNext]_vars

====
