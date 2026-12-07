---- MODULE OBSSyncStateMachine_Buggy ----
\* Deliberately defective model reproducing the audit finding where BeginPrompterLaunch
\* resets syncedRecording to idle and re-issues StartRecord while OBS is still recording,
\* violating NoDuplicateOBSStart.
EXTENDS Naturals

VARIABLES state, obsRecording, duplicateStartIssued

vars == <<state, obsRecording, duplicateStartIssued>>

Init ==
    /\ state = "idle"
    /\ obsRecording = FALSE
    /\ duplicateStartIssued = FALSE

BeginStart ==
    /\ state = "idle"
    /\ state' = "awaitingOBSStart"
    /\ UNCHANGED <<obsRecording, duplicateStartIssued>>

OBSStarted ==
    /\ state = "awaitingOBSStart"
    /\ obsRecording' = TRUE
    /\ state' = "syncedRecording"
    /\ UNCHANGED duplicateStartIssued

\* DEFECT: allows re-launching while syncedRecording & obsRecording = TRUE!
BuggyReLaunchWhileSynced ==
    /\ state = "syncedRecording"
    /\ obsRecording = TRUE
    /\ duplicateStartIssued' = TRUE
    /\ state' = "awaitingOBSStart"
    /\ UNCHANGED obsRecording

Next == BeginStart \/ OBSStarted \/ BuggyReLaunchWhileSynced

Spec == Init /\ [][Next]_vars

NoDuplicateOBSStart == ~duplicateStartIssued

====
