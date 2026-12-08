---- MODULE SpeechResourceArbiter_Buggy ----
\* Deliberately defective single-action override using EXTENDS SpeechResourceArbiter:
\* Admits .batchSynthesis without checking memoryPressure / thermalState / highLeases guards,
\* violating BatchBlockedUnderMemoryOrThermalWatchdog and NoUnpreemptedSynthesisDuringHighPriority.
EXTENDS SpeechResourceArbiter

AcquireBatchIgnoringWatchdogsBuggy ==
    /\ batchState = "idle"
    /\ highLeases = {}
    /\ \A p \in MidPriorities : midState[p] = "idle"
    \* DEFECT: omits ~memoryPressure and ~ThermalBlocked OS watchdog guards
    /\ batchState' = "running"
    /\ UNCHANGED <<midState, highLeases, memoryPressure, thermalState, unloadTriggered>>

BuggyNext ==
    \/ Next
    \/ AcquireBatchIgnoringWatchdogsBuggy

BuggySpec == Init /\ [][BuggyNext]_vars

====
