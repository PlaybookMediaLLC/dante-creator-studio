---- MODULE SpeechResourceArbiter ----
\* Faithful formal specification of `SpeechResourceArbiter`
\* (`Textream/Vendor/DanteSynthesisKit/Sources/DanteSynthesisKit/Core/SpeechResourceArbiter.swift`):
\* Models the 5-tier priority lattice (batchSynthesis=20, interactiveAudition=40, rehearsalTurn=60,
\* liveASR=80, recording=100), concurrent high-priority lease coexistence (liveASR + recording),
\* priority admission gating, synthesis preemption & proactive Core ML unload handlers, and OS
\* memory-pressure / thermal-state fail-closed watchdogs.
EXTENDS FiniteSets

MidPriorities == {40, 60}       \* interactiveAudition (40), rehearsalTurn (60)
HighPriorities == {80, 100}     \* liveASR (80), recording (100)
ThermalStates == {"nominal", "fair", "serious", "critical"}
LeaseStates == {"idle", "running", "preempting"}

VARIABLES
    batchState,      \* LeaseStates: .batchSynthesis (priority 20)
    midState,        \* [MidPriorities -> LeaseStates]: .interactiveAudition (40), .rehearsalTurn (60)
    highLeases,      \* SUBSET HighPriorities: active .liveASR (80) and/or .recording (100) leases
    memoryPressure,  \* BOOLEAN: isUnderMemoryPressure OS watchdog flag
    thermalState,    \* ThermalStates: ProcessInfo.ThermalState
    unloadTriggered  \* BOOLEAN: proactiveUnloadHandlers invoked for .recording or memory pressure

vars == <<batchState, midState, highLeases, memoryPressure, thermalState, unloadTriggered>>

ThermalBlocked == thermalState \in {"serious", "critical"}

TypeOK ==
    /\ batchState \in LeaseStates
    /\ midState \in [MidPriorities -> LeaseStates]
    /\ highLeases \subseteq HighPriorities
    /\ memoryPressure \in BOOLEAN
    /\ thermalState \in ThermalStates
    /\ unloadTriggered \in BOOLEAN

Init ==
    /\ batchState = "idle"
    /\ midState = [p \in MidPriorities |-> "idle"]
    /\ highLeases = {}
    /\ memoryPressure = FALSE
    /\ thermalState = "nominal"
    /\ unloadTriggered = FALSE

\* acquireLease(priority: .batchSynthesis) -- blocked by memoryPressure, serious/critical thermal, or any lease > 20
AcquireBatch ==
    /\ batchState = "idle"
    /\ ~memoryPressure
    /\ ~ThermalBlocked
    /\ highLeases = {}
    /\ \A p \in MidPriorities : midState[p] = "idle"
    /\ batchState' = "running"
    /\ UNCHANGED <<midState, highLeases, memoryPressure, thermalState, unloadTriggered>>

ReleaseBatch ==
    /\ batchState = "running"
    /\ batchState' = "idle"
    /\ UNCHANGED <<midState, highLeases, memoryPressure, thermalState, unloadTriggered>>

ReleasePreemptedBatch ==
    /\ batchState = "preempting"
    /\ batchState' = "idle"
    /\ UNCHANGED <<midState, highLeases, memoryPressure, thermalState, unloadTriggered>>

\* acquireLease(priority: .interactiveAudition | .rehearsalTurn) -- blocked whenever any >= .liveASR lease is active
AcquireMid(p) ==
    /\ p \in MidPriorities
    /\ midState[p] = "idle"
    /\ highLeases = {}
    /\ midState' = [midState EXCEPT ![p] = "running"]
    /\ UNCHANGED <<batchState, highLeases, memoryPressure, thermalState, unloadTriggered>>

ReleaseMid(p) ==
    /\ p \in MidPriorities
    /\ midState[p] = "running"
    /\ midState' = [midState EXCEPT ![p] = "idle"]
    /\ UNCHANGED <<batchState, highLeases, memoryPressure, thermalState, unloadTriggered>>

ReleasePreemptedMid(p) ==
    /\ p \in MidPriorities
    /\ midState[p] = "preempting"
    /\ midState' = [midState EXCEPT ![p] = "idle"]
    /\ UNCHANGED <<batchState, highLeases, memoryPressure, thermalState, unloadTriggered>>

\* acquireLease(priority: .liveASR | .recording) -- always admitted; liveASR & recording coexist.
\* Synchronously signals synthesisPreemptHandlers (and proactiveUnloadHandlers when priority == .recording).
AcquireHigh(h) ==
    /\ h \in HighPriorities
    /\ h \notin highLeases
    /\ highLeases' = highLeases \cup {h}
    /\ batchState' = IF batchState = "running" THEN "preempting" ELSE batchState
    /\ midState' = [p \in MidPriorities |-> IF midState[p] = "running" THEN "preempting" ELSE midState[p]]
    /\ unloadTriggered' = IF h = 100 THEN TRUE ELSE unloadTriggered
    /\ UNCHANGED <<memoryPressure, thermalState>>

ReleaseHigh(h) ==
    /\ h \in highLeases
    /\ highLeases' = highLeases \ {h}
    /\ UNCHANGED <<batchState, midState, memoryPressure, thermalState, unloadTriggered>>

\* handleMemoryPressure() -- sets flag, preempts active synthesis, and triggers proactive Core ML unload
EnterMemoryPressure ==
    /\ ~memoryPressure
    /\ memoryPressure' = TRUE
    /\ batchState' = IF batchState = "running" THEN "preempting" ELSE batchState
    /\ midState' = [p \in MidPriorities |-> IF midState[p] = "running" THEN "preempting" ELSE midState[p]]
    /\ unloadTriggered' = TRUE
    /\ UNCHANGED <<highLeases, thermalState>>

\* clearMemoryPressureFlag()
ClearMemoryPressure ==
    /\ memoryPressure
    /\ memoryPressure' = FALSE
    /\ UNCHANGED <<batchState, midState, highLeases, thermalState, unloadTriggered>>

\* handleThermalStateChange(t) -- serious/critical preempts active synthesis
SetThermalState(t) ==
    /\ t \in ThermalStates
    /\ t /= thermalState
    /\ thermalState' = t
    /\ IF t \in {"serious", "critical"}
       THEN /\ batchState' = IF batchState = "running" THEN "preempting" ELSE batchState
            /\ midState' = [p \in MidPriorities |-> IF midState[p] = "running" THEN "preempting" ELSE midState[p]]
       ELSE UNCHANGED <<batchState, midState>>
    /\ UNCHANGED <<highLeases, memoryPressure, unloadTriggered>>

\* Reset unload latch once neither .recording nor memory pressure is active
ResetUnloadLatch ==
    /\ unloadTriggered
    /\ 100 \notin highLeases
    /\ ~memoryPressure
    /\ unloadTriggered' = FALSE
    /\ UNCHANGED <<batchState, midState, highLeases, memoryPressure, thermalState>>

Next ==
    \/ AcquireBatch
    \/ ReleaseBatch
    \/ ReleasePreemptedBatch
    \/ \E p \in MidPriorities :
        \/ AcquireMid(p)
        \/ ReleaseMid(p)
        \/ ReleasePreemptedMid(p)
    \/ \E h \in HighPriorities :
        \/ AcquireHigh(h)
        \/ ReleaseHigh(h)
    \/ EnterMemoryPressure
    \/ ClearMemoryPressure
    \/ \E t \in ThermalStates : SetThermalState(t)
    \/ ResetUnloadLatch

\* Fairness applies ONLY to synthesis preemption-handler cleanup (never forces OS thermal/memory faults).
Fairness ==
    /\ WF_vars(ReleasePreemptedBatch)
    /\ \A p \in MidPriorities : WF_vars(ReleasePreemptedMid(p))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
\* Whenever .liveASR or .recording is active, no unpreempted lower-priority synthesis lease runs.
NoUnpreemptedSynthesisDuringHighPriority ==
    (highLeases /= {}) =>
        (batchState /= "running" /\ \A p \in MidPriorities : midState[p] /= "running")

\* Under OS memory pressure or serious/critical thermal state, .batchSynthesis never runs unpreempted.
BatchBlockedUnderMemoryOrThermalWatchdog ==
    (memoryPressure \/ ThermalBlocked) => (batchState /= "running")

\* Entering .recording (100) or OS memory pressure always triggers proactive Core ML unload.
ProactiveUnloadOnRecordingOrMemoryPressure ==
    (100 \in highLeases \/ memoryPressure) => unloadTriggered

\* ---- Temporal Liveness Properties ----
PreemptedBatchEventuallyReleases ==
    (batchState = "preempting") ~> (batchState = "idle")

PreemptedMidEventuallyReleases ==
    \A p \in MidPriorities : (midState[p] = "preempting") ~> (midState[p] = "idle")

====
