---- MODULE DirectorAuthAndSession_Buggy ----
\* Deliberately defective single-action override using EXTENDS DirectorAuthAndSession:
\* Disables HTTP without revoking active webDirector sessions (reproducing RISK-011).
EXTENDS DirectorAuthAndSession

DisableHTTPBuggy ==
    /\ httpIncluded = TRUE
    /\ httpIncluded' = FALSE
    \* DEFECT: forgets to revoke active webDirector client sessions
    /\ UNCHANGED <<clientTier, failedPINCount, pinLocked, pinOnlyByWeb, unauthCommandRan>>

BuggyNext ==
    \/ Next
    \/ DisableHTTPBuggy

BuggySpec == Init /\ [][BuggyNext]_vars

====
