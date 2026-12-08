---- MODULE TakePersistenceCrashSafety_Buggy ----
\* Deliberately defective single-action override using EXTENDS TakePersistenceCrashSafety:
\* Writes index.json entry BEFORE durably writing the take sidecar file -> dangling index on crash.
EXTENDS TakePersistenceCrashSafety

WriteIndexBeforeSidecarBuggy(t) ==
    /\ opState = "ready"
    /\ ~indexed[t]
    /\ ~sidecarExists[t]
    \* DEFECT: updates index before sidecar exists on disk
    /\ indexed' = [indexed EXCEPT ![t] = TRUE]
    /\ UNCHANGED <<sidecarExists, opState, activeTake>>

BuggyNext ==
    \/ Next
    \/ \E t \in Takes : WriteIndexBeforeSidecarBuggy(t)

BuggySpec == Init /\ [][BuggyNext]_vars

====
