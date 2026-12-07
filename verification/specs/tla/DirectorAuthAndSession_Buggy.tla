---- MODULE DirectorAuthAndSession_Buggy ----
\* Deliberately defective model: disabling HTTP forgets to revoke active webDirector sessions,
\* allowing an orphaned web session to remain connected when Director HTTP is turned off.
EXTENDS Naturals, FiniteSets

CONSTANTS Clients, MaxAuth

VARIABLES httpIncluded, clientTier

vars == <<httpIncluded, clientTier>>

Init ==
    /\ httpIncluded = TRUE
    /\ clientTier = [c \in Clients |-> "disconnected"]

Connect(c) ==
    /\ clientTier[c] = "disconnected"
    /\ clientTier' = [clientTier EXCEPT ![c] = "unauth"]
    /\ UNCHANGED httpIncluded

AuthWebToken(c) ==
    /\ clientTier[c] = "unauth"
    /\ httpIncluded = TRUE
    /\ clientTier' = [clientTier EXCEPT ![c] = "webDirector"]
    /\ UNCHANGED httpIncluded

\* DEFECT: disables HTTP without revoking existing webDirector sessions!
DisableHTTPBuggy ==
    /\ httpIncluded = TRUE
    /\ httpIncluded' = FALSE
    /\ UNCHANGED clientTier

Next ==
    \/ \E c \in Clients : Connect(c) \/ AuthWebToken(c)
    \/ DisableHTTPBuggy

Spec == Init /\ [][Next]_vars

NoWebSessionWhenHTTPDisabled == (~httpIncluded) => (\A c \in Clients : clientTier[c] /= "webDirector")

====
