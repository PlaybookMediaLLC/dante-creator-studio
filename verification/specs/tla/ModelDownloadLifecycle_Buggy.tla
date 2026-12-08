---- MODULE ModelDownloadLifecycle_Buggy ----
\* Deliberately defective single-action override using EXTENDS ModelDownloadLifecycle:
\* Atomically moves .part file into installed path BEFORE SHA-256 verification completes.
EXTENDS ModelDownloadLifecycle

InstallWithoutSHA256Buggy ==
    /\ phase = "downloading"
    /\ partialFilePresent = TRUE
    \* DEFECT: installs unverified bytes without SHA-256 check
    /\ phase' = "installed"
    /\ partialFilePresent' = FALSE
    /\ continuationState' = "resumed"
    /\ UNCHANGED <<shaVerified, doubleResumeDetected>>

BuggyNext ==
    \/ Next
    \/ InstallWithoutSHA256Buggy

BuggySpec == Init /\ [][BuggyNext]_vars

====
