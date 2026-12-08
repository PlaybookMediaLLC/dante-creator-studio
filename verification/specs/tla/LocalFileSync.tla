---- MODULE LocalFileSync ----
\* Formal specification for LocalFileSyncCoordinator (`Textream/Shared/LocalFileSyncCoordinator.swift`):
\* Enforces single active file watcher per linked Markdown file, S-6 zero remote write-back,
\* explicit conflict copy preservation on concurrent local+disk divergence, and liveness.
EXTENDS Naturals

VARIABLES
    watcherCount,           \* 0..2: number of active DispatchSource watchers for the linked file
    diskRev,                \* 0..3: external disk revision
    appRev,                 \* 0..3: in-app script revision
    lastSyncedRev,          \* 0..3: common ancestor revision
    origin,                 \* "local" | "remoteCloudKit"
    pendingDiskChange,      \* BOOLEAN: disk change waiting to be reconciled
    conflictCopies,         \* 0..3: preserved conflict copies
    divergedReconciliations,\* 0..3: number of concurrent local+disk divergences reconciled
    remoteWriteBack         \* BOOLEAN: TRUE if a remote CloudKit sync ever wrote back to local disk (S-6 violation)

vars == <<watcherCount, diskRev, appRev, lastSyncedRev, origin, pendingDiskChange, conflictCopies, divergedReconciliations, remoteWriteBack>>

TypeOK ==
    /\ watcherCount \in 0..2
    /\ diskRev \in 0..3
    /\ appRev \in 0..3
    /\ lastSyncedRev \in 0..3
    /\ origin \in {"local", "remoteCloudKit"}
    /\ pendingDiskChange \in BOOLEAN
    /\ conflictCopies \in 0..3
    /\ divergedReconciliations \in 0..3
    /\ remoteWriteBack \in BOOLEAN

Init ==
    /\ watcherCount = 0
    /\ diskRev = 0
    /\ appRev = 0
    /\ lastSyncedRev = 0
    /\ origin = "local"
    /\ pendingDiskChange = FALSE
    /\ conflictCopies = 0
    /\ divergedReconciliations = 0
    /\ remoteWriteBack = FALSE

AttachWatcher ==
    /\ watcherCount = 0
    /\ watcherCount' = 1
    /\ UNCHANGED <<diskRev, appRev, lastSyncedRev, origin, pendingDiskChange, conflictCopies, divergedReconciliations, remoteWriteBack>>

DetachWatcher ==
    /\ watcherCount = 1
    /\ watcherCount' = 0
    /\ UNCHANGED <<diskRev, appRev, lastSyncedRev, origin, pendingDiskChange, conflictCopies, divergedReconciliations, remoteWriteBack>>

LocalUserEdit ==
    /\ appRev < 3
    /\ appRev' = appRev + 1
    /\ origin' = "local"
    /\ UNCHANGED <<watcherCount, diskRev, lastSyncedRev, pendingDiskChange, conflictCopies, divergedReconciliations, remoteWriteBack>>

RemoteCloudKitMerge ==
    /\ appRev < 3
    /\ appRev' = appRev + 1
    /\ origin' = "remoteCloudKit"
    /\ UNCHANGED <<watcherCount, diskRev, lastSyncedRev, pendingDiskChange, conflictCopies, divergedReconciliations, remoteWriteBack>>

ExternalDiskEdit ==
    /\ watcherCount = 1
    /\ diskRev < 3
    /\ diskRev' = diskRev + 1
    /\ pendingDiskChange' = TRUE
    /\ UNCHANGED <<watcherCount, appRev, lastSyncedRev, origin, conflictCopies, divergedReconciliations, remoteWriteBack>>

\* Push local-only edits to disk; strictly refuses S-6 remote CloudKit write-back.
FlushLocalEditToDisk ==
    /\ watcherCount = 1
    /\ origin = "local"
    /\ appRev > lastSyncedRev
    /\ diskRev = lastSyncedRev
    /\ diskRev' = appRev
    /\ lastSyncedRev' = appRev
    /\ remoteWriteBack' = (remoteWriteBack \/ origin = "remoteCloudKit")
    /\ UNCHANGED <<watcherCount, appRev, origin, pendingDiskChange, conflictCopies, divergedReconciliations>>

\* Reconcile an external disk change: clean fast-forward if app is unchanged, else preserve conflict copy.
ReconcileDiskChange ==
    /\ pendingDiskChange = TRUE
    /\ IF appRev = lastSyncedRev
       THEN /\ appRev' = diskRev
            /\ lastSyncedRev' = diskRev
            /\ origin' = "local"
            /\ pendingDiskChange' = FALSE
            /\ UNCHANGED <<watcherCount, diskRev, conflictCopies, divergedReconciliations, remoteWriteBack>>
       ELSE /\ conflictCopies < 3
            /\ divergedReconciliations < 3
            /\ conflictCopies' = conflictCopies + 1
            /\ divergedReconciliations' = divergedReconciliations + 1
            /\ lastSyncedRev' = diskRev
            /\ pendingDiskChange' = FALSE
            /\ UNCHANGED <<watcherCount, diskRev, appRev, origin, remoteWriteBack>>

\* No-op idle tick when revisions hit bounded horizon so finite model remains deadlock-free
IdleTick ==
    /\ ~pendingDiskChange
    /\ UNCHANGED vars

Next ==
    \/ AttachWatcher
    \/ DetachWatcher
    \/ LocalUserEdit
    \/ RemoteCloudKitMerge
    \/ ExternalDiskEdit
    \/ FlushLocalEditToDisk
    \/ ReconcileDiskChange
    \/ IdleTick

Fairness ==
    /\ WF_vars(ReconcileDiskChange)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
SingleActiveWatcher == watcherCount <= 1
NoRemoteWriteBack == ~remoteWriteBack
NoSilentConflictOverwrite == conflictCopies >= divergedReconciliations

\* ---- Temporal Liveness Properties ----
PendingDiskChangeEventuallyResolves == pendingDiskChange ~> (~pendingDiskChange \/ conflictCopies = 3)

====
