---- MODULE OBSSyncStateMachine_Buggy ----
\* Deliberately defective single-action override using EXTENDS OBSSyncStateMachine:
\* Allows BeginPrompterLaunch while already syncedRecording (issuing duplicate StartRecord).
EXTENDS OBSSyncStateMachine

BeginPrompterLaunchBuggy ==
    /\ state = "syncedRecording"
    /\ obsConnected = TRUE
    \* DEFECT: re-enters awaitingOBSStart while obsRecording is already TRUE
    /\ state' = "awaitingOBSStart"
    /\ duplicateStartIssued' = (duplicateStartIssued \/ obsRecording)
    /\ UNCHANGED <<obsConnected, obsRecording, initiatedByDante, desktopAudioSafe, unauthorizedStopIssued>>

BuggyNext ==
    \/ Next
    \/ BeginPrompterLaunchBuggy

BuggySpec == Init /\ [][BuggyNext]_vars

====
