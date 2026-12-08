---- MODULE OBSSyncStateMachine ----
EXTENDS Naturals

VARIABLES
    state,                    \* 6-state loop-free OBSSyncCoordinator
    obsConnected,             \* BOOLEAN
    obsRecording,             \* BOOLEAN
    initiatedByDante,         \* BOOLEAN
    desktopAudioSafe,         \* BOOLEAN: FALSE when disconnected or unaudited (fail-closed #101a)
    duplicateStartIssued,     \* BOOLEAN: TRUE if StartRecord issued while already recording
    unauthorizedStopIssued    \* BOOLEAN: TRUE if StopRecord issued for non-Dante recording

vars == <<state, obsConnected, obsRecording, initiatedByDante, desktopAudioSafe, duplicateStartIssued, unauthorizedStopIssued>>

States == {"idle", "awaitingOBSStart", "cancellingOBSStart", "syncedRecording", "awaitingOBSStop", "awaitingOBSStopThenStart"}

TypeOK ==
    /\ state \in States
    /\ obsConnected \in BOOLEAN
    /\ obsRecording \in BOOLEAN
    /\ initiatedByDante \in BOOLEAN
    /\ desktopAudioSafe \in BOOLEAN
    /\ duplicateStartIssued \in BOOLEAN
    /\ unauthorizedStopIssued \in BOOLEAN

Init ==
    /\ state = "idle"
    /\ obsConnected = TRUE
    /\ obsRecording = FALSE
    /\ initiatedByDante = FALSE
    /\ desktopAudioSafe = FALSE
    /\ duplicateStartIssued = FALSE
    /\ unauthorizedStopIssued = FALSE

CompleteDesktopAudioAudit ==
    /\ obsConnected = TRUE
    /\ desktopAudioSafe' = TRUE
    /\ UNCHANGED <<state, obsConnected, obsRecording, initiatedByDante, duplicateStartIssued, unauthorizedStopIssued>>

\* Explicit user Start Prompter when idle and OBS not recording -> request OBS StartRecord
BeginPrompterLaunch ==
    /\ state = "idle"
    /\ obsConnected = TRUE
    /\ obsRecording = FALSE
    /\ state' = "awaitingOBSStart"
    /\ duplicateStartIssued' = (duplicateStartIssued \/ obsRecording)
    /\ UNCHANGED <<obsConnected, obsRecording, initiatedByDante, desktopAudioSafe, unauthorizedStopIssued>>

\* User cancels while waiting for OBS StartRecord
CancelDuringStartWait ==
    /\ state = "awaitingOBSStart"
    /\ state' = "cancellingOBSStart"
    /\ UNCHANGED <<obsConnected, obsRecording, initiatedByDante, desktopAudioSafe, duplicateStartIssued, unauthorizedStopIssued>>

\* OBS emits OUTPUT_STARTED while awaiting start -> enters syncedRecording owned by Dante
OBSStartedWhileAwaiting ==
    /\ state = "awaitingOBSStart"
    /\ obsConnected = TRUE
    /\ obsRecording' = TRUE
    /\ initiatedByDante' = TRUE
    /\ state' = "syncedRecording"
    /\ UNCHANGED <<obsConnected, desktopAudioSafe, duplicateStartIssued, unauthorizedStopIssued>>

\* OBS emits OUTPUT_STARTED after user already cancelled -> immediately stop Dante-owned recording
OBSStartedWhileCancelling ==
    /\ state = "cancellingOBSStart"
    /\ obsConnected = TRUE
    /\ obsRecording' = TRUE
    /\ initiatedByDante' = TRUE
    /\ state' = "awaitingOBSStop"
    /\ UNCHANGED <<obsConnected, desktopAudioSafe, duplicateStartIssued, unauthorizedStopIssued>>

\* Start wait times out or OBS rejects StartRecord -> fallback to local-only idle
StartWaitTimeoutOrError ==
    /\ state \in {"awaitingOBSStart", "cancellingOBSStart"}
    /\ state' = "idle"
    /\ UNCHANGED <<obsConnected, obsRecording, initiatedByDante, desktopAudioSafe, duplicateStartIssued, unauthorizedStopIssued>>

\* Duplicate OUTPUT_STARTED event while already syncedRecording is idempotent (loop-free)
DuplicateOBSStarted ==
    /\ state = "syncedRecording"
    /\ obsRecording = TRUE
    /\ UNCHANGED vars

\* External OBS recording starts while Dante is idle (NOT initiatedByDante)
ExternalOBSRecordStarted ==
    /\ state = "idle"
    /\ obsConnected = TRUE
    /\ obsRecording = FALSE
    /\ obsRecording' = TRUE
    /\ initiatedByDante' = FALSE
    /\ UNCHANGED <<state, obsConnected, desktopAudioSafe, duplicateStartIssued, unauthorizedStopIssued>>

\* Prompter ends -> stop OBS ONLY if initiatedByDante = TRUE
PrompterStopped ==
    /\ state = "syncedRecording"
    /\ obsConnected = TRUE
    /\ IF initiatedByDante
       THEN /\ state' = "awaitingOBSStop"
            /\ unauthorizedStopIssued' = (unauthorizedStopIssued \/ ~initiatedByDante)
       ELSE /\ state' = "idle"
            /\ UNCHANGED unauthorizedStopIssued
    /\ UNCHANGED <<obsConnected, obsRecording, initiatedByDante, desktopAudioSafe, duplicateStartIssued>>

\* Restart take during syncedRecording -> stop previous Dante-owned recording then start new one
RestartTakeSynced ==
    /\ state = "syncedRecording"
    /\ obsConnected = TRUE
    /\ initiatedByDante = TRUE
    /\ state' = "awaitingOBSStopThenStart"
    /\ unauthorizedStopIssued' = (unauthorizedStopIssued \/ ~initiatedByDante)
    /\ UNCHANGED <<obsConnected, obsRecording, initiatedByDante, desktopAudioSafe, duplicateStartIssued>>

\* OBS emits OUTPUT_STOPPED
OBSStopped ==
    /\ obsRecording = TRUE
    /\ obsRecording' = FALSE
    /\ initiatedByDante' = FALSE
    /\ state' = IF state = "awaitingOBSStopThenStart" /\ obsConnected
                THEN "awaitingOBSStart"
                ELSE "idle"
    /\ duplicateStartIssued' = (duplicateStartIssued \/ (state' = "awaitingOBSStart" /\ obsRecording'))
    /\ UNCHANGED <<obsConnected, desktopAudioSafe, unauthorizedStopIssued>>

\* Unexpected disconnect forces fail-closed desktopAudioSafe = FALSE BEFORE releasing synced state
OBSDisconnected ==
    /\ obsConnected = TRUE
    /\ obsConnected' = FALSE
    /\ obsRecording' = FALSE
    /\ initiatedByDante' = FALSE
    /\ desktopAudioSafe' = FALSE
    /\ state' = "idle"
    /\ UNCHANGED <<duplicateStartIssued, unauthorizedStopIssued>>

OBSReconnected ==
    /\ obsConnected = FALSE
    /\ obsConnected' = TRUE
    /\ desktopAudioSafe' = FALSE
    /\ UNCHANGED <<state, obsRecording, initiatedByDante, duplicateStartIssued, unauthorizedStopIssued>>

Next ==
    \/ CompleteDesktopAudioAudit
    \/ BeginPrompterLaunch
    \/ CancelDuringStartWait
    \/ OBSStartedWhileAwaiting
    \/ OBSStartedWhileCancelling
    \/ StartWaitTimeoutOrError
    \/ DuplicateOBSStarted
    \/ ExternalOBSRecordStarted
    \/ PrompterStopped
    \/ RestartTakeSynced
    \/ OBSStopped
    \/ OBSDisconnected
    \/ OBSReconnected

Fairness ==
    /\ WF_vars(OBSStartedWhileAwaiting \/ StartWaitTimeoutOrError \/ OBSDisconnected)
    /\ WF_vars(OBSStartedWhileCancelling \/ StartWaitTimeoutOrError \/ OBSDisconnected)
    /\ WF_vars(OBSStopped \/ OBSDisconnected)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
NoDuplicateOBSStart == ~duplicateStartIssued
StopOnlyOwnedRecording == ~unauthorizedStopIssued
DisconnectClearsSyncedState == (~obsConnected) => (state = "idle" /\ ~initiatedByDante)
FailClosedDesktopAudio == (~obsConnected) => (~desktopAudioSafe)

\* ---- Temporal Liveness Properties ----
AwaitingStartEventuallyResolves ==
    (state = "awaitingOBSStart") ~> (state \in {"syncedRecording", "idle", "cancellingOBSStart"})
CancellingEventuallyResolves ==
    (state = "cancellingOBSStart") ~> (state \in {"awaitingOBSStop", "idle"})
AwaitingStopEventuallyResolves ==
    (state = "awaitingOBSStop") ~> (state = "idle")

====
