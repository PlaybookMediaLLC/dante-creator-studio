---- MODULE ScriptTrashAndSync_Buggy ----
\* Deliberately defective model reproducing the audit finding where pruning an expired
\* purged tombstone allows an offline device's stale active copy to resurrect the script.
EXTENDS Naturals

VARIABLES d1Status, d2Status, everPurged, resurrected

vars == <<d1Status, d2Status, everPurged, resurrected>>

Init ==
    /\ d1Status = "active"
    /\ d2Status = "active"
    /\ everPurged = FALSE
    /\ resurrected = FALSE

PurgeOnD1 ==
    /\ d1Status = "active"
    /\ d1Status' = "purged"
    /\ everPurged' = TRUE
    /\ UNCHANGED <<d2Status, resurrected>>

\* DEFECT: D1 prunes tombstone after 30 days while D2 was offline
PruneTombstoneOnD1 ==
    /\ d1Status = "purged"
    /\ d1Status' = "absent"
    /\ UNCHANGED <<d2Status, everPurged, resurrected>>

\* Offline D2 reconnects and pushes stale active script back to D1 -> resurrection!
SyncFromOfflineD2 ==
    /\ d1Status = "absent"
    /\ d2Status = "active"
    /\ d1Status' = "active"
    /\ resurrected' = everPurged
    /\ UNCHANGED <<d2Status, everPurged>>

Next == PurgeOnD1 \/ PruneTombstoneOnD1 \/ SyncFromOfflineD2

Spec == Init /\ [][Next]_vars

NoStaleResurrection == ~resurrected

====
