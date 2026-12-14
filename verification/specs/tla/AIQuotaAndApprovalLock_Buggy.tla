---- MODULE AIQuotaAndApprovalLock_Buggy ----
\* Deliberately defective single-action override using EXTENDS AIQuotaAndApprovalLock:
\* Releases a failed pending AI reservation WITHOUT zeroing the charge,
\* violating ZeroChargeOnFailure ("AI Casino" bug).
EXTENDS AIQuotaAndApprovalLock

ReleaseWithChargeLeakBuggy(r) ==
    /\ reqState[r] = "pending"
    /\ reqState' = [reqState EXCEPT ![r] = "released"]
    \* DEFECT: charges 1 unit even though the AI request failed and was released
    /\ reqCharged' = [reqCharged EXCEPT ![r] = 1]
    /\ pending' = pending - 1
    /\ UNCHANGED <<reqAttempt, staleWorkerPresent, dupIdempotentSeen, committed, lockVars>>

BuggyNext ==
    \/ Next
    \/ \E r \in Requests : ReleaseWithChargeLeakBuggy(r)

BuggySpec == Init /\ [][BuggyNext]_vars

====
