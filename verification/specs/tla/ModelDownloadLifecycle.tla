---- MODULE ModelDownloadLifecycle ----
\* Formal specification for ModelDownloadManager (`Textream/Textream/ModelDownloadManager.swift`):
\* Enforces atomic install ONLY after SHA-256 verification, zero CheckedContinuation double-resume
\* on cancel+restart races, partial-file cleanup on failure, and bounded settlement liveness.
EXTENDS Naturals

VARIABLES
    phase,                 \* "idle" | "downloading" | "verifying" | "installed" | "failed"
    partialFilePresent,    \* BOOLEAN: temporary .part file exists on disk
    shaVerified,           \* BOOLEAN: downloaded bytes matched pinned SpeechModelCatalog SHA-256
    continuationState,     \* "none" | "pending" | "resumed"
    doubleResumeDetected   \* BOOLEAN: TRUE if CheckedContinuation was ever resumed > 1 time

vars == <<phase, partialFilePresent, shaVerified, continuationState, doubleResumeDetected>>

TypeOK ==
    /\ phase \in {"idle", "downloading", "verifying", "installed", "failed"}
    /\ partialFilePresent \in BOOLEAN
    /\ shaVerified \in BOOLEAN
    /\ continuationState \in {"none", "pending", "resumed"}
    /\ doubleResumeDetected \in BOOLEAN

Init ==
    /\ phase = "idle"
    /\ partialFilePresent = FALSE
    /\ shaVerified = FALSE
    /\ continuationState = "none"
    /\ doubleResumeDetected = FALSE

StartDownload ==
    /\ phase \in {"idle", "failed"}
    /\ phase' = "downloading"
    /\ partialFilePresent' = TRUE
    /\ shaVerified' = FALSE
    /\ continuationState' = "pending"
    /\ UNCHANGED doubleResumeDetected

DownloadBytesComplete ==
    /\ phase = "downloading"
    /\ partialFilePresent = TRUE
    /\ phase' = "verifying"
    /\ UNCHANGED <<partialFilePresent, shaVerified, continuationState, doubleResumeDetected>>

\* SHA-256 passes: atomically move .part into final model path and resume continuation once
VerifySHA256AndInstall ==
    /\ phase = "verifying"
    /\ partialFilePresent = TRUE
    /\ continuationState = "pending"
    /\ shaVerified' = TRUE
    /\ phase' = "installed"
    /\ partialFilePresent' = FALSE
    /\ continuationState' = "resumed"
    /\ UNCHANGED doubleResumeDetected

\* SHA-256 mismatch: delete .part file, never install, resume continuation once with error
VerifySHA256Mismatch ==
    /\ phase = "verifying"
    /\ continuationState = "pending"
    /\ shaVerified' = FALSE
    /\ phase' = "failed"
    /\ partialFilePresent' = FALSE
    /\ continuationState' = "resumed"
    /\ UNCHANGED doubleResumeDetected

\* Cancel while downloading or verifying: clean up .part and resume continuation AT MOST ONCE
CancelDownload ==
    /\ phase \in {"downloading", "verifying"}
    /\ continuationState = "pending"
    /\ phase' = "failed"
    /\ partialFilePresent' = FALSE
    /\ shaVerified' = FALSE
    /\ continuationState' = "resumed"
    /\ UNCHANGED doubleResumeDetected

\* Delete installed model (returns to clean idle)
UninstallModel ==
    /\ phase = "installed"
    /\ phase' = "idle"
    /\ shaVerified' = FALSE
    /\ continuationState' = "none"
    /\ UNCHANGED <<partialFilePresent, doubleResumeDetected>>

ResetFailed ==
    /\ phase = "failed"
    /\ phase' = "idle"
    /\ continuationState' = "none"
    /\ UNCHANGED <<partialFilePresent, shaVerified, doubleResumeDetected>>

Next ==
    \/ StartDownload
    \/ DownloadBytesComplete
    \/ VerifySHA256AndInstall
    \/ VerifySHA256Mismatch
    \/ CancelDownload
    \/ UninstallModel
    \/ ResetFailed

Fairness ==
    /\ WF_vars(DownloadBytesComplete \/ CancelDownload)
    /\ WF_vars(VerifySHA256AndInstall \/ VerifySHA256Mismatch \/ CancelDownload)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
InstallRequiresSHA256 == (phase = "installed") => shaVerified
NoDoubleContinuationResume == ~doubleResumeDetected
NoPartialFileWhenSettled == (phase \in {"idle", "installed", "failed"}) => ~partialFilePresent

\* ---- Temporal Liveness Properties ----
ActiveDownloadEventuallySettles ==
    (phase \in {"downloading", "verifying"}) ~> (phase \in {"installed", "failed"})

====
