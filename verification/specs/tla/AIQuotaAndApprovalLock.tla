---- MODULE AIQuotaAndApprovalLock ----
EXTENDS Naturals, FiniteSets

(*
 * Formal TLA+ specification for Dante Cloud SaaS Phase 5 safety guarantees:
 * 1. Anti-"AI Casino" Atomic AI Quota Reservation (`Reserve -> Commit | Release | ReapStale`):
 *    - Concurrent requests up to `MonthlyLimit` reserve a pending slot atomically with a
 *      monotonic attempt token (`reqAttempt`).
 *    - Duplicate idempotent submissions (`DuplicateIdempotentSubmit`) never double-reserve
 *      or double-charge an active/settled idempotency key.
 *    - Upstream failures or safety blocks (`Release`) settle into `"released"` with 0 units charged.
 *    - Crashed/hung pods (`ReapStale`) settle into the distinct `"reaped_stale"` state at 0 charge
 *      while marking `staleWorkerPresent[r] = TRUE`; any subsequent late worker completion
 *      (`RejectLateCommit`) is rejected without mutating quota or charging units.
 *    - `committed + pending <= MonthlyLimit` holds across all interleavings (`NoQuotaOvershoot`).
 * 2. Cryptographic Client Approval Lock (`open -> approved_locked -> stale_modified`):
 *    - Once an approver locks a script revision (`ApproveAndLock`), `lockedBy` and `lockedHash`
 *      are strictly immutable forever (`ImmutableApprovalLock`).
 *    - Any post-lock script modification monotonically enters `stale_modified` and can never
 *      revert (`StaleModificationIrreversible`).
 *)

CONSTANTS
    Requests,       \* Finite set of concurrent AI request identifiers (e.g. {r1, r2, r3})
    MonthlyLimit,   \* Non-negative monthly quota cap (e.g. 2)
    MaxAttempts,    \* Maximum reservation attempt tokens per request ID (e.g. 2)
    Approvers,      \* Finite set of client approver identities (e.g. {a1, a2})
    Revisions,      \* Finite set of script SHA-256 revision hashes (e.g. {h1, h2})
    NONE            \* Distinct sentinel model value representing unset lock metadata

ASSUME NONE \notin (Approvers \cup Revisions)
ASSUME MonthlyLimit \in Nat
ASSUME MaxAttempts \in Nat /\ MaxAttempts >= 1
ASSUME Cardinality(Revisions) >= 2

VARIABLES
    \* --- AI Quota Ledger State ---
    reqState,           \* [Requests -> {"idle", "pending", "committed", "released", "reaped_stale"}]
    reqCharged,         \* [Requests -> {0, 1}]
    reqAttempt,         \* [Requests -> 0..MaxAttempts]: monotonic attempt token per request ID
    staleWorkerPresent, \* [Requests -> BOOLEAN]: TRUE when a reaped worker may still attempt a late commit
    dupIdempotentSeen,  \* BOOLEAN: witnesses idempotent duplicate-submission deduplication
    pending,            \* 0..MonthlyLimit: count of active in-flight reservations
    committed,          \* 0..MonthlyLimit: count of settled billable units
    \* --- Cryptographic Approval Lock State ---
    scriptHash,         \* Revisions: current script revision digest
    approvalStatus,     \* "open" | "approved_locked" | "stale_modified"
    lockedBy,           \* Approvers \cup {NONE}
    lockedHash,         \* Revisions \cup {NONE}
    everLocked,         \* BOOLEAN: ghost witness that lock has been acquired
    initialLockedBy,    \* Approvers \cup {NONE}: ghost witness for immutability check
    initialLockedHash   \* Revisions \cup {NONE}: ghost witness for immutability check

quotaVars == <<reqState, reqCharged, reqAttempt, staleWorkerPresent, dupIdempotentSeen, pending, committed>>
lockVars  == <<scriptHash, approvalStatus, lockedBy, lockedHash, everLocked, initialLockedBy, initialLockedHash>>
vars      == <<reqState, reqCharged, reqAttempt, staleWorkerPresent, dupIdempotentSeen, pending, committed,
               scriptHash, approvalStatus, lockedBy, lockedHash, everLocked, initialLockedBy, initialLockedHash>>

TypeOK ==
    /\ reqState \in [Requests -> {"idle", "pending", "committed", "released", "reaped_stale"}]
    /\ reqCharged \in [Requests -> {0, 1}]
    /\ reqAttempt \in [Requests -> 0..MaxAttempts]
    /\ staleWorkerPresent \in [Requests -> BOOLEAN]
    /\ dupIdempotentSeen \in BOOLEAN
    /\ pending \in 0..MonthlyLimit
    /\ committed \in 0..MonthlyLimit
    /\ scriptHash \in Revisions
    /\ approvalStatus \in {"open", "approved_locked", "stale_modified"}
    /\ lockedBy \in Approvers \cup {NONE}
    /\ lockedHash \in Revisions \cup {NONE}
    /\ everLocked \in BOOLEAN
    /\ initialLockedBy \in Approvers \cup {NONE}
    /\ initialLockedHash \in Revisions \cup {NONE}

Init ==
    /\ reqState = [r \in Requests |-> "idle"]
    /\ reqCharged = [r \in Requests |-> 0]
    /\ reqAttempt = [r \in Requests |-> 0]
    /\ staleWorkerPresent = [r \in Requests |-> FALSE]
    /\ dupIdempotentSeen = FALSE
    /\ pending = 0
    /\ committed = 0
    /\ scriptHash \in Revisions
    /\ approvalStatus = "open"
    /\ lockedBy = NONE
    /\ lockedHash = NONE
    /\ everLocked = FALSE
    /\ initialLockedBy = NONE
    /\ initialLockedHash = NONE

\* ---- AI Quota Reservation Actions ----

\* Atomically reserve 1 pending unit if `committed + pending < MonthlyLimit`.
Reserve(r) ==
    /\ reqState[r] = "idle"
    /\ reqAttempt[r] < MaxAttempts
    /\ committed + pending < MonthlyLimit
    /\ reqState' = [reqState EXCEPT ![r] = "pending"]
    /\ reqCharged' = [reqCharged EXCEPT ![r] = 0]
    /\ reqAttempt' = [reqAttempt EXCEPT ![r] = @ + 1]
    /\ pending' = pending + 1
    /\ UNCHANGED <<staleWorkerPresent, dupIdempotentSeen, committed, lockVars>>

\* Duplicate idempotent submission for an already-pending or already-committed request key:
\* deduplicated safely with ZERO additional pending reservation or double charge.
DuplicateIdempotentSubmit(r) ==
    /\ reqState[r] \in {"pending", "committed"}
    /\ dupIdempotentSeen' = TRUE
    /\ UNCHANGED <<reqState, reqCharged, reqAttempt, staleWorkerPresent, pending, committed, lockVars>>

\* Retry a previously failed/released or stale-reaped request with a fresh attempt token.
RetryReleased(r) ==
    /\ reqState[r] \in {"released", "reaped_stale"}
    /\ reqAttempt[r] < MaxAttempts
    /\ committed + pending < MonthlyLimit
    /\ reqState' = [reqState EXCEPT ![r] = "pending"]
    /\ reqCharged' = [reqCharged EXCEPT ![r] = 0]
    /\ reqAttempt' = [reqAttempt EXCEPT ![r] = @ + 1]
    /\ pending' = pending + 1
    /\ UNCHANGED <<staleWorkerPresent, dupIdempotentSeen, committed, lockVars>>

\* Upstream returned a usable 2xx AI candidate for the live attempt token -> commit 1 billable unit.
Commit(r) ==
    /\ reqState[r] = "pending"
    /\ reqAttempt[r] >= 1
    /\ reqState' = [reqState EXCEPT ![r] = "committed"]
    /\ reqCharged' = [reqCharged EXCEPT ![r] = 1]
    /\ pending' = pending - 1
    /\ committed' = committed + 1
    /\ UNCHANGED <<reqAttempt, staleWorkerPresent, dupIdempotentSeen, lockVars>>

\* Upstream returned 429/5xx, timeout, or safety-blocked empty candidate -> release at 0 charge.
Release(r) ==
    /\ reqState[r] = "pending"
    /\ reqState' = [reqState EXCEPT ![r] = "released"]
    /\ reqCharged' = [reqCharged EXCEPT ![r] = 0]
    /\ pending' = pending - 1
    /\ UNCHANGED <<reqAttempt, staleWorkerPresent, dupIdempotentSeen, committed, lockVars>>

\* Background stale-reservation reaper (5m TTL) moves crashed/slow pending slot into distinct
\* `"reaped_stale"` state at 0 charge while recording that the slow worker may still arrive late.
ReapStale(r) ==
    /\ reqState[r] = "pending"
    /\ reqState' = [reqState EXCEPT ![r] = "reaped_stale"]
    /\ reqCharged' = [reqCharged EXCEPT ![r] = 0]
    /\ staleWorkerPresent' = [staleWorkerPresent EXCEPT ![r] = TRUE]
    /\ pending' = pending - 1
    /\ UNCHANGED <<reqAttempt, dupIdempotentSeen, committed, lockVars>>

\* Slow/zombie worker from a reaped attempt arrives late with an expired attempt token:
\* server rejects the late commit cleanly without charging or mutating active reservation state.
RejectLateCommit(r) ==
    /\ staleWorkerPresent[r] = TRUE
    /\ staleWorkerPresent' = [staleWorkerPresent EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<reqState, reqCharged, reqAttempt, dupIdempotentSeen, pending, committed, lockVars>>

\* ---- Cryptographic Client Approval Lock Actions ----

\* Creator edits script freely while review link is still open (unlocked).
EditScriptBeforeLock(h) ==
    /\ approvalStatus = "open"
    /\ h \in Revisions
    /\ h /= scriptHash
    /\ scriptHash' = h
    /\ UNCHANGED <<quotaVars, approvalStatus, lockedBy, lockedHash, everLocked, initialLockedBy, initialLockedHash>>

\* Client signs off on the current script revision -> acquires immutable SHA-256 lock.
ApproveAndLock(a) ==
    /\ approvalStatus = "open"
    /\ a \in Approvers
    /\ approvalStatus' = "approved_locked"
    /\ lockedBy' = a
    /\ lockedHash' = scriptHash
    /\ everLocked' = TRUE
    /\ initialLockedBy' = a
    /\ initialLockedHash' = scriptHash
    /\ UNCHANGED <<quotaVars, scriptHash>>

\* Any post-lock script edit monotonically transitions (or keeps) the lock in `stale_modified`
\* while keeping `lockedBy` and `lockedHash` completely immutable.
EditScriptAfterLock(h) ==
    /\ approvalStatus \in {"approved_locked", "stale_modified"}
    /\ h \in Revisions
    /\ h /= scriptHash
    /\ scriptHash' = h
    /\ approvalStatus' = "stale_modified"
    /\ UNCHANGED <<quotaVars, lockedBy, lockedHash, everLocked, initialLockedBy, initialLockedHash>>

Next ==
    \/ \E r \in Requests :
        \/ Reserve(r)
        \/ DuplicateIdempotentSubmit(r)
        \/ RetryReleased(r)
        \/ Commit(r)
        \/ Release(r)
        \/ ReapStale(r)
        \/ RejectLateCommit(r)
    \/ \E h \in Revisions :
        \/ EditScriptBeforeLock(h)
        \/ EditScriptAfterLock(h)
    \/ \E a \in Approvers :
        ApproveAndLock(a)

Fairness ==
    \A r \in Requests : WF_vars(ReapStale(r))

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety Invariants ----

NoQuotaOvershoot ==
    committed + pending <= MonthlyLimit

ZeroChargeOnFailure ==
    \A r \in Requests :
        /\ (reqState[r] \in {"idle", "pending", "released", "reaped_stale"} => reqCharged[r] = 0)
        /\ (reqState[r] = "committed" => reqCharged[r] = 1)

QuotaAccountingConsistent ==
    /\ pending = Cardinality({r \in Requests : reqState[r] = "pending"})
    /\ committed = Cardinality({r \in Requests : reqState[r] = "committed"})
    /\ committed = Cardinality({r \in Requests : reqCharged[r] = 1})

ImmutableApprovalLock ==
    /\ (~everLocked) =>
        /\ approvalStatus = "open"
        /\ lockedBy = NONE
        /\ lockedHash = NONE
        /\ initialLockedBy = NONE
        /\ initialLockedHash = NONE
    /\ everLocked =>
        /\ approvalStatus \in {"approved_locked", "stale_modified"}
        /\ lockedBy /= NONE
        /\ lockedHash /= NONE
        /\ lockedBy = initialLockedBy
        /\ lockedHash = initialLockedHash
        /\ (approvalStatus = "approved_locked" => scriptHash = lockedHash)

\* ---- Temporal Properties ----

PendingEventuallySettled ==
    \A r \in Requests :
        (reqState[r] = "pending") ~> (reqState[r] \in {"committed", "released", "reaped_stale"})

StaleModificationIrreversible ==
    [](approvalStatus = "stale_modified" => [](approvalStatus = "stale_modified"))

====
