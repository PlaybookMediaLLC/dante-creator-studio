---- MODULE LocalFileSync_Buggy ----
\* Deliberately defective single-action override using EXTENDS LocalFileSync:
\* Omits the `origin = "local"` guard on FlushLocalEditToDisk (violating S-6 NoRemoteWriteBack).
EXTENDS LocalFileSync

FlushRemoteEditBuggy ==
    /\ watcherCount = 1
    /\ origin = "remoteCloudKit"
    /\ appRev > lastSyncedRev
    /\ diskRev = lastSyncedRev
    /\ diskRev' = appRev
    /\ lastSyncedRev' = appRev
    /\ remoteWriteBack' = TRUE
    /\ UNCHANGED <<watcherCount, appRev, origin, pendingDiskChange, conflictCopies, divergedReconciliations>>

BuggyNext ==
    \/ Next
    \/ FlushRemoteEditBuggy

BuggySpec == Init /\ [][BuggyNext]_vars

====
