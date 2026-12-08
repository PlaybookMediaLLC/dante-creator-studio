---- MODULE SpeechResourceArbiter_Buggy ----
\* Deliberately defective single-action override using EXTENDS SpeechResourceArbiter:
\* Grants a lease without checking `activeLeases = {}` or evicting existing holder (violates MutualExclusion).
EXTENDS SpeechResourceArbiter

AcquireWithoutMutexBuggy(c) ==
    /\ routeAvailable = TRUE
    /\ c \notin activeLeases
    \* DEFECT: inserts c alongside an existing active holder
    /\ activeLeases' = activeLeases \cup {c}
    /\ UNCHANGED <<routeAvailable, leakedLease>>

BuggyNext ==
    \/ Next
    \/ \E c \in Clients : AcquireWithoutMutexBuggy(c)

BuggySpec == Init /\ [][BuggyNext]_vars

====
