---- MODULE DirectorAuthAndSession ----
EXTENDS Naturals, FiniteSets

CONSTANTS Clients, MaxAuth, MaxFailedPIN

VARIABLES
    httpIncluded,                 \* BOOLEAN: whether Web Director HTTP surface is enabled
    clientTier,                   \* [Clients -> "disconnected" | "unauth" | "webDirector" | "studioRemotePIN"]
    failedPINCount,               \* 0..MaxFailedPIN
    pinLocked,                    \* BOOLEAN: 30s lockout after MaxFailedPIN failures
    pinOnlyByWeb,                 \* BOOLEAN: TRUE if .webDirector ever ran a PIN-only command
    unauthCommandRan              \* BOOLEAN: TRUE if unauth client ever ran a command

vars == <<httpIncluded, clientTier, failedPINCount, pinLocked, pinOnlyByWeb, unauthCommandRan>>

AuthClients == {c \in Clients : clientTier[c] \in {"webDirector", "studioRemotePIN"}}

TypeOK ==
    /\ httpIncluded \in BOOLEAN
    /\ clientTier \in [Clients -> {"disconnected", "unauth", "webDirector", "studioRemotePIN"}]
    /\ failedPINCount \in 0..MaxFailedPIN
    /\ pinLocked \in BOOLEAN
    /\ pinOnlyByWeb \in BOOLEAN
    /\ unauthCommandRan \in BOOLEAN

Init ==
    /\ httpIncluded = TRUE
    /\ clientTier = [c \in Clients |-> "disconnected"]
    /\ failedPINCount = 0
    /\ pinLocked = FALSE
    /\ pinOnlyByWeb = FALSE
    /\ unauthCommandRan = FALSE

Connect(c) ==
    /\ clientTier[c] = "disconnected"
    /\ clientTier' = [clientTier EXCEPT ![c] = "unauth"]
    /\ UNCHANGED <<httpIncluded, failedPINCount, pinLocked, pinOnlyByWeb, unauthCommandRan>>

AuthWebToken(c) ==
    /\ clientTier[c] = "unauth"
    /\ httpIncluded = TRUE
    /\ Cardinality(AuthClients) < MaxAuth
    /\ clientTier' = [clientTier EXCEPT ![c] = "webDirector"]
    /\ UNCHANGED <<httpIncluded, failedPINCount, pinLocked, pinOnlyByWeb, unauthCommandRan>>

AuthPINSuccess(c) ==
    /\ clientTier[c] = "unauth"
    /\ pinLocked = FALSE
    /\ Cardinality(AuthClients) < MaxAuth
    /\ clientTier' = [clientTier EXCEPT ![c] = "studioRemotePIN"]
    /\ failedPINCount' = 0
    /\ UNCHANGED <<httpIncluded, pinLocked, pinOnlyByWeb, unauthCommandRan>>

AuthPINFailure(c) ==
    /\ clientTier[c] = "unauth"
    /\ pinLocked = FALSE
    /\ clientTier' = [clientTier EXCEPT ![c] = "disconnected"]
    /\ IF failedPINCount + 1 >= MaxFailedPIN
       THEN /\ failedPINCount' = 0
            /\ pinLocked' = TRUE
       ELSE /\ failedPINCount' = failedPINCount + 1
            /\ pinLocked' = FALSE
    /\ UNCHANGED <<httpIncluded, pinOnlyByWeb, unauthCommandRan>>

ExpireLockout ==
    /\ pinLocked = TRUE
    /\ pinLocked' = FALSE
    /\ UNCHANGED <<httpIncluded, clientTier, failedPINCount, pinOnlyByWeb, unauthCommandRan>>

\* Execute PIN-only command (syncScripts / listScripts / startScript / speakProducerCue)
ExecutePINOnlyCommand(c) ==
    /\ clientTier[c] = "studioRemotePIN"
    /\ pinOnlyByWeb' = (pinOnlyByWeb \/ clientTier[c] = "webDirector")
    /\ unauthCommandRan' = (unauthCommandRan \/ clientTier[c] \in {"disconnected", "unauth"})
    /\ UNCHANGED <<httpIncluded, clientTier, failedPINCount, pinLocked>>

\* Execute web-allowed command (setText / updateText)
ExecuteWebCommand(c) ==
    /\ clientTier[c] \in {"webDirector", "studioRemotePIN"}
    /\ (clientTier[c] = "webDirector") => httpIncluded
    /\ unauthCommandRan' = (unauthCommandRan \/ clientTier[c] \in {"disconnected", "unauth"})
    /\ UNCHANGED <<httpIncluded, clientTier, failedPINCount, pinLocked, pinOnlyByWeb>>

\* Disabling HTTP revokes all active webDirector sessions while preserving paired studioRemotePIN clients
DisableHTTP ==
    /\ httpIncluded = TRUE
    /\ httpIncluded' = FALSE
    /\ clientTier' = [c \in Clients |-> IF clientTier[c] = "webDirector" THEN "disconnected" ELSE clientTier[c]]
    /\ UNCHANGED <<failedPINCount, pinLocked, pinOnlyByWeb, unauthCommandRan>>

EnableHTTP ==
    /\ httpIncluded = FALSE
    /\ httpIncluded' = TRUE
    /\ UNCHANGED <<clientTier, failedPINCount, pinLocked, pinOnlyByWeb, unauthCommandRan>>

Disconnect(c) ==
    /\ clientTier[c] /= "disconnected"
    /\ clientTier' = [clientTier EXCEPT ![c] = "disconnected"]
    /\ UNCHANGED <<httpIncluded, failedPINCount, pinLocked, pinOnlyByWeb, unauthCommandRan>>

Next ==
    \/ \E c \in Clients :
        \/ Connect(c)
        \/ AuthWebToken(c)
        \/ AuthPINSuccess(c)
        \/ AuthPINFailure(c)
        \/ ExecutePINOnlyCommand(c)
        \/ ExecuteWebCommand(c)
        \/ Disconnect(c)
    \/ ExpireLockout
    \/ DisableHTTP
    \/ EnableHTTP

Fairness ==
    /\ WF_vars(ExpireLockout)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----
WebTokenNeverExecutesPINCommands == ~pinOnlyByWeb
UnauthenticatedNeverExecutesCommands == ~unauthCommandRan
AuthenticatedPoolBounded == Cardinality(AuthClients) <= MaxAuth
NoWebSessionWhenHTTPDisabled == (~httpIncluded) => (\A c \in Clients : clientTier[c] /= "webDirector")

\* ---- Temporal Liveness Properties ----
LockoutEventuallyExpires == pinLocked ~> ~pinLocked

====
