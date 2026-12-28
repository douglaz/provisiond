import Provisiond.Meter
import Provisiond.Runway
import Provisiond.Claim
import Provisiond.Tables
import Provisiond.StopRecord
import Provisiond.Migration
import Provisiond.Fence
import Provisiond.Restore
import Provisiond.Reconcile
import Provisiond.Ledger
import Provisiond.Funding
import Provisiond.Period
import Provisiond.Wire
import Provisiond.Rescue
import Provisiond.Rehost
import Provisiond.Admission
import Provisiond.AccountStatus
import Provisiond.ProviderTraffic
import Provisiond.PayFirstPilot
import Provisiond.PilotStop
import Provisiond.SpendCap
import Provisiond.PayFirst
import Provisiond.Selection
import Provisiond.Payables
import Provisiond.Cleanup
import Provisiond.Startup
import Provisiond.Solvency
/-! Historical defects as executable witnesses. Each one looked correct, was nearly built or was
built, and broke; each is retained here so the trap cannot be re-laid without a red build.

How a proof here may be trusted is `ADR-0025`'s trust policy, enforced by `Gate.lean`. -/

open Std

namespace Provisiond.Witnesses
open Provisiond.Meter Provisiond.Claim Provisiond.Tables

/-! ## The claim model -/

/-- `OPS-6`'s trace, "stated so it can be checked": execution A claims (number 1) and defers, its
write commits and the reply is lost; execution B claims (number 2); A repeats its defer under
`OPS-49`, still holding 1. -/
def staleDeferTrace (g : Guards) : Row :=
  let r0 : Row := { status := .queued, claim := ⟨0⟩, record := 0, revision := 0 }
  let r1 := (claim true r0).1
  let r2 := defer g r1 ⟨1⟩
  let r3 := (claim true r2).1
  defer g r3 ⟨1⟩

/-- With the claim term, B's operation stays `running` under number 2, at the revision B's claim
wrote. -/
@[req "OPS-6"]
theorem stale_defer_refused :
    staleDeferTrace current = { status := .running, claim := ⟨2⟩, record := 0, revision := 3 } := by
  decide

/-- Without it — the guard as it stood until 2026-09-12 — A's stale defer pulls B's operation back
to `queued` mid-execution: the negative witness for `ADR-0022`'s term. -/
@[req "OPS-6"]
theorem stale_defer_admitted_without_claim_term :
    (staleDeferTrace { current with claimTerm := false }).status = .queued := by decide

/-- A successful execution: claim, settle, done — the number returned is the one the write
carries, the row settles `succeeded`, and `revision` advanced once per status change. The model
refuses nothing vacuously. -/
@[req "OPS-5"]
theorem successful_execution_witness :
    let r0 : Row := { status := .queued, claim := ⟨0⟩, record := 0, revision := 4 }
    let (r1, n) := claim true r0
    n = some ⟨1⟩ ∧
    workerWrite current r1 { written := .succeeded, record := 7, mine := ⟨1⟩ } =
      { status := .succeeded, claim := ⟨1⟩, record := 7, revision := 6 } := by decide

/-- `OPS-22`'s lost-reply repeat on the concrete transaction: the whole-transaction retry posts
100 once and reports `repeated`; the prohibited last-statement retry posts 160. -/
@[req "OPS-49"]
theorem double_post_witness :
    let s : Store := { row := { status := .running, claim := ⟨1⟩, record := 0, revision := 0 },
                       ledger := 0 }
    let t : Txn := { status := { written := .succeeded, record := 7, mine := ⟨1⟩ },
                     money := [40, 60] }
    retryWhole current s t [.committed false, .committed true] =
      ({ row := { status := .succeeded, claim := ⟨1⟩, record := 7, revision := 1 },
         ledger := 100 }, some .repeated) ∧
    (retryLast current s t [.committed false]).1.ledger = 160 := by decide

/-- Exhaustion is not always a thrown-away outcome: a lost reply on the bound's last try leaves
the row written and the money posted once, and the engine exits knowing nothing of it. `OPS-15`'s
`running` guard then finds no row to classify. -/
@[req "OPS-49"]
theorem exhaustion_after_lost_reply :
    let s : Store := { row := { status := .running, claim := ⟨1⟩, record := 0, revision := 0 },
                       ledger := 0 }
    let t : Txn := { status := { written := .succeeded, record := 7, mine := ⟨1⟩ },
                     money := [40, 60] }
    retryWhole current s t [.refused, .committed false] =
      ({ row := { status := .succeeded, claim := ⟨1⟩, record := 7, revision := 1 },
         ledger := 100 }, none) := by decide

/-- One settlement of 100 under a bound of 3, over the tries given: the money it posted and how the
loop ended. -/
def retryLoop (g : RetryGuards) (tries : List RetryTry) : Int × RetryEnding :=
  let (s, ending) := retryBounded g 3 current
    { row := { status := .running, claim := ⟨1⟩, record := 0, revision := 0 }, ledger := 0 }
    { status := { written := .succeeded, record := 7, mine := ⟨1⟩ }, money := [40, 60] } tries
  (s.ledger, ending)

/-- A store error that spends the whole bound, then a try that would commit. -/
def storeErrorPastBound (g : RetryGuards) : Int × RetryEnding :=
  retryLoop g [{ result := .storeError, elapsed := 3 }, { result := .acknowledged }]

/-- `OPS-49`'s bound: the loop exits and the second try never runs. -/
@[req "OPS-49"]
theorem spent_bound_exits_witness :
    storeErrorPastBound currentRetry = (0, .exited) := by decide

/-- Without the bound it runs, so a stuck store repeats without end or alarm. -/
@[req "OPS-49"]
theorem spent_bound_repeats_without_guard :
    storeErrorPastBound { currentRetry with bounded := false } = (100, .acknowledged) := by decide

/-- A COMMIT that waited 4 of its 5 units for the synchronous standby, committed, and lost its
reply; then the repeat. -/
def standbyWaitThenRepeat (g : RetryGuards) : Int × RetryEnding :=
  retryLoop g [{ result := .lostReply true, elapsed := 5, standby := 4 },
    { result := .acknowledged }]

/-- The observed standby wait is not charged, so the repeat runs and finds the money posted once. -/
@[req "OPS-49"]
theorem standby_wait_not_charged_witness :
    standbyWaitThenRepeat currentRetry = (100, .acknowledged) := by decide

/-- Charged, the wait alone spends the bound and the engine exits over a commit that landed. -/
@[req "OPS-49"]
theorem standby_wait_exits_without_guard :
    standbyWaitThenRepeat { currentRetry with bounded := true, excludeStandby := false } =
      (100, .exited) := by decide

/-- A serialization failure longer than the whole bound, then a try that commits. -/
def serializationThenCommit (g : RetryGuards) : Int × RetryEnding :=
  retryLoop g [{ result := .serialization, elapsed := 5 }, { result := .acknowledged }]

/-- `OPS-49` says "A serialization failure is repeated at once", and it does not consume the
bound. -/
@[req "OPS-49"]
theorem serialization_repeat_free_witness :
    serializationThenCommit currentRetry = (100, .acknowledged) := by decide

/-- Handled as a store error, it spends the bound and the outcome in hand is thrown away. -/
@[req "OPS-49"]
theorem serialization_exits_without_guard :
    serializationThenCommit { currentRetry with bounded := true, freeSerialization := false } =
      (0, .exited) := by decide

/-- A refused generation check with time left, then a try that would commit. -/
def supersededThenCommit (g : RetryGuards) : Int × RetryEnding :=
  retryLoop g [{ result := .superseded }, { result := .acknowledged }]

/-- `OPS-50`'s refusal ends the loop at once. -/
@[req "OPS-49"]
theorem generation_refusal_exits_witness :
    supersededThenCommit currentRetry = (0, .exited) := by decide

/-- Handled as a store error, a superseded engine begins another transaction. -/
@[req "OPS-49"]
theorem generation_refusal_repeats_without_guard :
    supersededThenCommit { currentRetry with generationRefusal := false } =
      (100, .acknowledged) := by decide

/-- `F52` #1 (`LDG-38`, 2026-09-12): 0.4 sat consumed in each of two periods posts `1, 0`
carrying the credit and `1, 1` resetting it. The sentence that said the reset was "in the
customer's favour" was backwards. -/
@[req "LDG-38"]
theorem period_reset_witness :
    debits [2/5, 2/5] 0 = [1, 0] ∧
    postedDebit (2/5) 0 = 1 ∧ postedDebit (2/5) 0 = 1 := by
  decide +kernel

/-- `LDG-38`'s reason for existing: per-tick rounding makes the price depend on the metering
cadence. Sixty one-minute increments of 1/60 sat post one satoshi under the recurrence and sixty
under per-tick `ceil`. -/
@[req "LDG-38"]
theorem per_tick_rounding_witness :
    (debits (List.replicate 60 (1/60)) 0).foldl (· + ·) 0 = 1 ∧
    ((List.replicate 60 ((1:Rat)/60)).map Rat.ceil).foldl (· + ·) 0 = 60 := by
  decide +kernel

/-- `LDG-31`/`LDG-38` (the 2026-09-02 double charge): computed 100 against 30 remaining posts 30
to the tenant and 70 as operator deficiency; the next computed 50 is 50, not 120, because the
recurrence advances on the computed debit and the clamp never touches `r`. -/
@[req "LDG-31"]
theorem clamp_leaves_credit_witness :
    debits [100, 50] 0 = [100, 50] ∧ Ledger.clamp 30 100 = (30, 70) := by
  decide +kernel

/-- `OPS-41` (2026-09-04): the withdrawn `usable_sats > 0` predicate on the historical input, a
machine with no mark whose date is now. -/
@[req "OPS-41"]
theorem sub_second_runway_witness :
    Runway.runwaySeconds 1 0 2 = 0 ∧ Runway.abortSats 1 0 2 = true ∧
    Runway.abortDate Runway.current 0 none 1 0 2 = false := by
  decide

/-! ## The cancellation fence

Every trace puts `fenceWrite` after `fenceTxn`. Under `current` the transaction already wrote and
the step is inert; under the split variant it is the write. The one schedule runs both designs,
so a witness pair differs on the property and not on the events offered. Each of `ci.yml`'s
controls flips one field of `Fence.current` and expects exactly one theorem here red, so a
witness asserts the fields its own parameter decides and not the ones a neighbour's does. -/

section Fence
open Provisiond.Fence

/-- A machine at the end of its runway on a tenant with balance to extend it: one satoshi per
second, nothing protected, nothing reserved, the stored date already reached, no outage, the
tenant not suspended. The maximum tolerated outage in force is a hundred seconds, and the start
an outage would be read from is the clock's zero. -/
def fenceWorld : World :=
  { m := { commitment := 0, runwayUntil := 0, fence := none,
           destroyed := false, gone := false },
    balance := 1000, now := 0, rate := some 1, prot := 0, suspended := false,
    outageOpen := false, outageStart := 0, maxOutage := 100,
    episode := none, attempt := none, phase := .idle, nextId := 1 }

/-- The same tenant's machine funded for a hundred seconds, its stored date written. -/
def fundedWorld : World :=
  { fenceWorld with m := { fenceWorld.m with commitment := 100, runwayUntil := 100 } }

/-- `OPS-41`'s 2026-09-04 input inside the lifecycle: one satoshi at two satoshis per second. -/
def subSecondWorld : World :=
  { fenceWorld with m := { fenceWorld.m with commitment := 1 }, rate := some 2 }

/-- A funded machine whose stored date is stale — a price cut the re-derivation has not yet
written, say — so the sweep routes it and the re-check finds it funded. -/
def staleDateWorld : World :=
  { fenceWorld with m := { fenceWorld.m with commitment := 100 } }

/-- The stale-date machine with a cancellation enqueued against it at `50` — an earlier pass's, or
`API-58`'s fan-out's — and the trace's own sweep pass fifty seconds later, at `100`. What it
traps: the sweep joins the open episode and enqueues nothing, and the abort's date write is
derived at the re-check's own clock, `OPS-41`'s "write that re-derived `runway_until` to the
machine row" — a hundred seconds of runway from `100`, so `200`, where a date derived from the
enqueue would be `150`. -/
def agedWorld : World :=
  { enqueue { staleDateWorld with now := 50 } .exhausted with now := 100 }

/-- The outage witnesses fix the guards of `OPS-41`'s 2026-10-02 order and of the outage's other
rules, which their traces run through, so a flip of one has its own red build — the witness that
runs under `Fence.current` and names that guard — and not these. The values are `current`'s, not
an alternative rule. -/
def outageGuards (p : Params) : Params :=
  { p with outageWrite := true, goneOrClosedFirst := true, noRateWaits := true,
           absentRecordProceeds := true, boundReachesAll := true, sweepNeedsRate := true,
           extendNeedsRate := true }

/-- The fresh outage: a live machine whose stored date has passed, its exhaustion episode open and
its attempt queued while a rate existed, and then no rate. The outage began at the clock's zero,
the bound in force puts its deadline at `100`, and the meter has opened no `rate_outage` record
for the machine. -/
def freshOutageWorld : World := { enqueue fenceWorld .exhausted with rate := none }

/-- The same outage on the stale-date machine: a hundred satoshis committed, so that a rate of
one, once it returns, funds it for a hundred seconds. -/
def fundedOutageWorld : World := { enqueue staleDateWorld .exhausted with rate := none }

/-- The sweep routes, the worker claims, the fence transaction reads unfunded and wins, the
provider deletes, the attempt settles. -/
def cancellationTrace : List Fence.Event :=
  [.sweep, .claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- The actual fence/dispatch prefix, then known dated acceptance and one read-back.
The provider's physical `applied` input is independent of acceptance and the read answer. -/
def datedCancellationTrace (applied : Bool) (answer : Fence.ReadBack) : List Fence.Event :=
  [.sweep, .claim, .fenceTxn, .fenceWrite, .providerDelete applied none,
   .datedAccepted 10, .readBack answer, .settle]

/-- Pin independent fence guards used by the prefix; leave the targeted dated guard live. -/
def datedGuards (p : Params) : Params :=
  { p with recheckInsideFence := true, fenceHolds := .episodeId, fenceOnOpenEpisode := true,
           abortPredicate := .date, suspensionKey := .currentState, sweepNeedsRate := true,
           ownIdClause := true, goneOrClosedFirst := true }

/-- Isolation for the scheduling guard: the read-back policy is enabled independently. -/
def datedFailurePolicy (p : Params) : Params :=
  { datedGuards p with datedReadBack := true }

/-- Isolation for the read-back guard: the dated scheduling policy is enabled independently. -/
def datedAbsencePolicy (p : Params) : Params :=
  { datedGuards p with datedAcceptanceSchedules := true }

/-- `PRV-13`: "Read failure does not turn the accepted dated cancellation into
`needs_reconciliation` or establish absence". The physical machine remains present. -/
@[req "PRV-13"]
theorem dated_failure_guarded :
    let w := run (datedFailurePolicy Fence.current) fenceWorld (datedCancellationTrace false .failed)
    w.attempt.map (·.row.status) = some .succeeded ∧
    w.episode.map (·.state) = some .scheduled ∧
    w.m.fence = some (.episode ⟨1⟩) ∧ w.m.gone = false ∧ w.m.destroyed = false ∧
    w.effectiveDate = some 10 := by decide

/-- Changing only the dated scheduling guard restores ADR-0037 Q22's rejected
"`now` is immediate" policy, closing and clearing while the physical machine remains. -/
@[req "PRV-13"]
theorem dated_failure_unguarded :
    let p := datedFailurePolicy { Fence.current with datedAcceptanceSchedules := false }
    let w := run p fenceWorld (datedCancellationTrace false .failed)
    w.attempt.map (·.row.status) = some .succeeded ∧
    w.episode.map (·.state) = some (.closed .resourceGone) ∧
    w.m.fence = none ∧ w.m.gone = true ∧ w.m.destroyed = false := by decide

/-- The mapped absence answer reaches the existing gone settlement at the read-back,
without a visibility-window wait or another confirmation. Physical deletion is supplied. -/
@[req "PRV-13"]
theorem dated_absence_guarded :
    let w := run (datedAbsencePolicy Fence.current) fenceWorld (datedCancellationTrace true .mappedNotFound)
    w.attempt.map (·.row.status) = some .succeeded ∧
    w.episode.map (·.state) = some (.closed .resourceGone) ∧
    w.m.fence = none ∧ w.m.gone = true ∧ w.m.destroyed = true ∧ w.now = 0 := by decide

/-- Changing only consumption of the read-back skips available absence evidence; the
physically destroyed machine remains recorded scheduled with its date and its fence. -/
@[req "PRV-13"]
theorem dated_absence_unguarded :
    let p := datedAbsencePolicy { Fence.current with datedReadBack := false }
    let w := run p fenceWorld (datedCancellationTrace true .mappedNotFound)
    w.attempt.map (·.row.status) = some .succeeded ∧
    w.episode.map (·.state) = some .scheduled ∧
    w.m.fence = some (.episode ⟨1⟩) ∧ w.m.gone = false ∧ w.m.destroyed = true ∧
    w.effectiveDate = some 10 := by decide

/-- Both guards pinned here: their current switches are tested only by their designated pairs.
Every result in this fixture starts with actual dispatch and dated acceptance. -/
def datedLifecyclePolicy : Params :=
  { datedGuards Fence.current with datedAcceptanceSchedules := true, datedReadBack := true }

/-- Present and failed answers reach identical scheduled worlds, including the returned date.
Acceptance alone and a second read are inert; an unknown response keeps its ordinary path. -/
@[req "PRV-13"]
theorem dated_present_and_failed_witness :
    let p := datedLifecyclePolicy
    let w := run p fenceWorld (datedCancellationTrace false .failed)
    let accepted := run p fenceWorld [.sweep, .claim, .fenceTxn, .fenceWrite,
      .providerDelete false none, .datedAccepted 10]
    let answered := readBack p accepted .failed
    w = run p fenceWorld (datedCancellationTrace false .present) ∧
    w.effectiveDate = some 10 ∧ accepted.m.destroyed = false ∧ accepted.m.gone = false ∧
    settle p accepted = accepted ∧ readBack p answered .mappedNotFound = answered ∧
    (run p fenceWorld [.sweep, .claim, .fenceTxn, .fenceWrite,
      .providerDelete false none, .settle]).attempt.map (·.row.status) =
        some .needsReconciliation := by decide

/-- `STO-8a`: "Passing the date alone does not establish absence." From a scheduled execution,
time before, at and after the date keeps the episode and actual fence; a later evidenced
gone-write closes and clears on either side of the date through the existing lifecycle. -/
@[req "OPS-48"]
theorem dated_episode_lifecycle_witness :
    let p := datedLifecyclePolicy
    let scheduled := run p fenceWorld (datedCancellationTrace false .failed)
    let before := run p scheduled [.advance 5]
    let atDate := run p scheduled [.advance 10]
    let after := run p scheduled [.advance 20]
    [before, atDate, after].all (fun w => w.episode.map (·.state) == some .scheduled &&
      w.m.fence == scheduled.m.fence && !w.m.gone && w.effectiveDate == some 10) = true ∧
    [goneWrite before, goneWrite after].all (fun w =>
      w.episode.map (·.state) == some (.closed .resourceGone) &&
      w.m.fence == none && w.m.gone) = true := by decide

/-- A gone-write wins while the accepted result awaits settlement. The later scheduled
settlement succeeds with its date, preserving the permanent resource-gone close and null fence. -/
@[req "OPS-48"]
theorem dated_late_settlement_witness :
    let p := datedLifecyclePolicy
    let w := run p fenceWorld [.sweep, .claim, .fenceTxn, .fenceWrite,
      .providerDelete false none, .datedAccepted 10, .readBack .failed, .goneWrite, .settle]
    w.episode.map (·.state) = some (.closed .resourceGone) ∧
    w.m.fence = none ∧ w.m.gone = true ∧ w.m.destroyed = false ∧
    w.attempt.map (·.row.status) = some .succeeded ∧ w.effectiveDate = some 10 := by decide

/-- The sweep routes, the worker claims, the re-check aborts, the attempt settles. -/
def abortTrace : List Fence.Event := [.sweep, .claim, .fenceTxn, .fenceWrite, .settle]

/-- The cancellation, with `LDG-62` committing between the fence transaction's read and its
write. -/
def paidMachineTrace : List Fence.Event :=
  [.sweep, .claim, .fenceTxn, .extend 100, .fenceWrite, .providerDelete true (some true), .settle]

/-- The extension lands before the worker's fence transaction. -/
def extensionFirstTrace : List Fence.Event :=
  [.sweep, .claim, .extend 100, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- A first attempt sets the fence, calls the provider and is refused; the attempt settles
`failed` and the episode stalls with the fence kept (`OPS-48`); `retry` issues a fresh attempt on
the same episode, which contends for the fence and executes. -/
def retryTrace : List Fence.Event :=
  [.sweep, .claim, .fenceTxn, .fenceWrite, .providerDelete false (some false), .settle,
   .retry, .claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- A deterministic refusal followed by a favorable rate: no timer reverses the decision. -/
def priceFundedStall : List Fence.Event :=
  [.sweep, .claim, .fenceTxn, .fenceWrite, .providerDelete false (some false), .settle,
   .rateRestored 1, .rederive 1 (some 1)]

/-- Pin the independent old guards so each new amendment has exactly its own refutation. -/
def operatorGuards (p : Params) : Params :=
  { p with
    recheckInsideFence := true, fenceHolds := .episodeId, fenceOnOpenEpisode := true,
    abortPredicate := .date, abortWritesDate := true, extendWritesDate := true,
    suspensionKey := .currentState, ownIdClause := true, retryGuard := true,
    goneOrClosedFirst := true, sweepNeedsRate := true }

/-- Actual interrupted lifecycle prefix: no transition assumes a fence. -/
def interruptedRetryPrefix : List Fence.Event :=
  [.sweep, .claim, .interrupt, .resolve .notApplied]

/-- Isolate the Q14 guard from the independent old guards. -/
def interruptedRetryGuards (p : Params) : Params :=
  { operatorGuards p with
    retryDeletes := true, rederiveFirst := true, pausedGraceInFence := true,
    extendNeedsRate := true, graceAtClaim := true }

/-- The admitted extension wins before the retry's deciding transaction. -/
def interruptedRetry : List Fence.Event :=
  interruptedRetryPrefix ++ [.extend 100, .retry, .claim, .fenceTxn, .fenceWrite,
    .providerDelete true (some true), .settle]

/-- The withdrawn retry-fence invariant is false: open retry and null fence are reachable.
The abstract worker failure supplies the same stalled shape without resolution. -/
@[req "OPS-48"]
theorem interrupted_retry_prefix_witness :
    let p := { interruptedRetryGuards Fence.current with retryNeedsFence := true }
    let stalled := run p fenceWorld interruptedRetryPrefix
    let retried := retry p stalled
    let failed := run p fenceWorld [.sweep, .claim, .failBeforeFence]
    stalled.episode.map (·.state) = some .stalled ∧ stalled.m.fence = none ∧
    stalled.attempt.map (·.row.status) = some .failed ∧ stalled.m.destroyed = false ∧
    retried.episode.map (·.state) = some .attempting ∧ retried.m.fence = none ∧
    retried.attempt.map (·.retried) = some true ∧
    failed.episode.map (·.state) = some .stalled ∧ failed.m.fence = none := by decide

@[req "OPS-41"]
theorem interrupted_retry_guarded :
    let w := run (interruptedRetryGuards Fence.current) fenceWorld interruptedRetry
    w.m.destroyed = false ∧ w.m.fence = none ∧ w.m.commitment = 100 ∧
    w.episode.map (·.state) = some (.closed .funded) ∧
    w.attempt.map (·.row.status) = some .succeeded := by decide

/-- Changing only retryNeedsFence reintroduces destruction of the funded machine. -/
@[req "OPS-41"]
theorem interrupted_retry_unguarded :
    let p := { interruptedRetryGuards Fence.current with retryNeedsFence := false }
    (run p fenceWorld interruptedRetry).m.destroyed = true := by decide

/-- The funded stalled retry reaches the provider; removing the retry exemption revives it.
The same trace after resume is below; ordinary attempts retain the suspension-key witness. -/
@[req "API-64"]
theorem retry_deletes_funded_witness :
    let p := operatorGuards Fence.current
    let tail : List Fence.Event := [.retry, .claim, .fenceTxn, .fenceWrite,
      .providerDelete true (some true), .settle]
    let w := run p subSecondWorld (priceFundedStall ++ tail)
    let old := run { p with retryDeletes := false } subSecondWorld (priceFundedStall ++ tail)
    w.m.destroyed = true ∧ old.m.destroyed = false := by decide

/-- Keep writes the derived date, clears only with a kept close, and moves no money.
The old stored date is zero while the current derivation is one. -/
@[req "API-68"]
theorem keep_writes_date_witness :
    let p := operatorGuards Fence.current
    let stalled := run p subSecondWorld priceFundedStall
    let w := keep p { stalled with m := { stalled.m with runwayUntil := 0 } }
    let old := keep { p with keepWritesDate := false }
      { stalled with m := { stalled.m with runwayUntil := 0 } }
    w.m.runwayUntil = 1 ∧ old.m.runwayUntil = 0 ∧ w.m.fence = none ∧
    w.episode.map (·.state) = some (.closed .kept) ∧
    w.m.commitment = 1 ∧ w.balance = 1000 := by decide

/-- Retry wins the conditional-write race before keep. Pin all other controls used by
this trace, especially the independent date write, to isolate eligibility. -/
def keepEligibilityGuards (p : Params) : Params :=
  operatorGuards { p with retryDeletes := true, keepWritesDate := true }

def keepAfterRetry (p : Params) : World :=
  let stalled := run p subSecondWorld priceFundedStall
  retry p { stalled with m := { stalled.m with runwayUntil := 0 } }

/-- `API-68`'s "admissible only in `stalled`": the losing keep is wholly inert. -/
@[req "API-68"]
theorem keep_eligibility_guarded :
    let p := keepEligibilityGuards Fence.current
    let before := keepAfterRetry p
    before.episode.map (·.state) = some .attempting ∧
    before.m.fence = some (.episode ⟨1⟩) ∧ before.m.runwayUntil = 0 ∧
    keep p before = before := by decide

/-- Without only the conditional write, keep overwrites the retry's attempting state,
clears its fence and writes the date. The table must not silently reapply eligibility. -/
@[req "API-68"]
theorem keep_eligibility_unguarded :
    let p := keepEligibilityGuards { Fence.current with keepGuard := false }
    let before := keepAfterRetry p
    let after := keep p before
    before.episode.map (·.state) = some .attempting ∧
    before.m.fence = some (.episode ⟨1⟩) ∧ before.m.runwayUntil = 0 ∧
    after.episode.map (·.state) = some (.closed .kept) ∧
    after.m.fence = none ∧ after.m.runwayUntil = 1 ∧
    after.attempt = before.attempt ∧ after.m.commitment = before.m.commitment ∧
    after.balance = before.balance := by decide

/-- Timer stability across funding and another lapse, explicit retry after resume, and keep's
unfunded route back. These traces pin the new guards; their removal is tested separately. -/
@[req "OPS-48"]
theorem operator_episode_cases :
    let p := operatorGuards { Fence.current with
      retryDeletes := true, keepWritesDate := true, keepGuard := true }
    let stalled := run p subSecondWorld priceFundedStall
    let swept := run p stalled [.sweep, .sweep, .advance 2, .sweep, .extend 100]
    let resumed := run p fundedWorld [.suspend, .claim, .fenceTxn,
      .providerDelete false (some false), .settle, .resume, .retry, .claim, .fenceTxn,
      .providerDelete true (some true), .settle]
    let unfunded := { stalled with m := { stalled.m with commitment := 0 } }
    let kept := keep p unfunded
    let routed := sweep p kept
    swept.episode.map (·.state) = some .stalled ∧ swept.attempt = stalled.attempt ∧
    swept.m.fence = stalled.m.fence ∧ swept.balance = stalled.balance ∧
    resumed.m.destroyed = true ∧ kept.m.commitment = 0 ∧ kept.balance = unfunded.balance ∧
    routed.episode.map (·.state) = some .attempting ∧ routed.nextId > kept.nextId ∧
    keep p (goneWrite stalled) = goneWrite stalled ∧
    keep p (retry p stalled) = retry p stalled ∧
    keep p (keep p stalled) = keep p stalled ∧
    (extend p (keep p stalled) 100).m.commitment = 101 := by decide

/-- `OPS-41`'s 2026-09-05 trace: the tenant is suspended, its fan-out enqueues the delete, the
tenant is resumed and funds the machine before the worker claims, and the worker re-checks. -/
def resumedTenantTrace : List Fence.Event :=
  [.suspend, .resume, .extend 100, .claim, .fenceTxn, .fenceWrite,
   .providerDelete true (some true), .settle]

/-- A suspension's delete on a funded machine, the tenant still suspended at the re-check. -/
def suspendedTenantTrace : List Fence.Event :=
  [.suspend, .claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- A machine funded for a hundred seconds at the bound of an outage: no rate since the clock's
zero, the deadline reached at `100`, the meter's `rate_outage` record open, and the bound's
cancellation enqueued. -/
def boundWorld : World :=
  enqueue { fundedWorld with rate := none, outageOpen := true, now := 100 } .rateOutageBound

/-- `OPS-41`'s interleaving at the bound: the worker claims, its fence transaction reads no rate
past the deadline, and restoration commits before that transaction's conditional write. -/
def restoredRateTrace : List Fence.Event :=
  [.claim, .fenceTxn (some 1), .fenceWrite, .providerDelete true (some true), .settle]

/-- The same, with no rate returning: the write affects the open record's row. -/
def outageCancelTrace : List Fence.Event :=
  [.claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- `OPS-42`'s 2026-09-09 race: the gone-write lands "between the claim and this write". -/
def goneRaceTrace : List Fence.Event :=
  [.sweep, .claim, .goneWrite, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- `ADR-0021`'s first hole in the lifecycle: the episode stalled with the fence set, then the
machine recorded gone. -/
def goneAfterStallTrace : List Fence.Event :=
  [.sweep, .claim, .fenceTxn, .fenceWrite, .providerDelete false (some false), .settle, .goneWrite]

/-- A successful cancellation: the machine destroyed and recorded gone, the episode closed
`resource_gone` under its one reason, the fence cleared in that transaction, the row settled
`succeeded` under the number the claim returned, and the next sweep pass enqueues nothing against
it. -/
@[req "OPS-42"]
theorem successful_cancellation_witness :
    let w := run Fence.current fenceWorld cancellationTrace
    w.m = { commitment := 0, runwayUntil := 0, fence := none,
            destroyed := true, gone := true } ∧
    w.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    w.attempt = some { op := ⟨2⟩, ep := ⟨1⟩,
                       row := { status := .succeeded, claim := ⟨1⟩, record := 0, revision := 2 } } ∧
    w.phase = .idle ∧ sweep Fence.current w = w := by decide

/-- A successful extension: the commitment grown from available and the re-derived date written,
so the next sweep pass does not route the machine. Without `LDG-62`'s 2026-09-05 date write the
commitment grows and the stored date stays in the past, and the next pass routes the machine the
customer has just funded. -/
@[req "LDG-62"]
theorem successful_extension_witness :
    let w := run Fence.current fenceWorld [.extend 100]
    let w' := run { Fence.current with extendWritesDate := false } fenceWorld [.extend 100]
    w.m = { commitment := 100, runwayUntil := 100, fence := none,
            destroyed := false, gone := false } ∧
    w.balance = 900 ∧ sweep Fence.current w = w ∧
    w'.m.commitment = 100 ∧ w'.m.runwayUntil = 0 ∧ sweep Fence.current w' ≠ w' := by decide

/-- Pin the date-write counterfactual and the extension's rate rule. -/
def extensionWithoutDateParams : Fence.Params :=
  { Fence.current with extendWritesDate := false, extendNeedsRate := true }

/-- Refutes `Provisiond.Fence.extend_admitted` without `hd : p.extendWritesDate = true`.
The trace is the disabled half of `Provisiond.Witnesses.successful_extension_witness`, with
the retained hypotheses and the expected date evaluated explicitly. -/
@[req "LDG-62"]
theorem extension_without_date_refutes_extend_admitted :
    let p := extensionWithoutDateParams
    fenceWorld.rate = some 1 ∧ fenceWorld.suspended = false ∧ fenceWorld.m.fence = none ∧
    100 ≤ fenceWorld.balance ∧
    (extend p fenceWorld 100).m.runwayUntil = 0 ∧
    fenceWorld.now + Runway.runwaySeconds (fenceWorld.m.commitment + 100) fenceWorld.prot 1 = 100 := by
  decide

/-- `OPS-42`'s "Extension first": the worker's read sees the grown commitment, aborts, makes no
provider call, settles `succeeded` closing the episode `funded`, and the customer has what it
paid for. -/
@[req "OPS-42"]
theorem extension_first_witness :
    let w := run Fence.current fenceWorld extensionFirstTrace
    w.m = { commitment := 100, runwayUntil := 100, fence := none,
            destroyed := false, gone := false } ∧
    w.balance = 900 ∧
    w.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } := by decide

/-- `OPS-42`'s "Fence first", on the paid-machine trace under `current`: the read and the write are
one transaction, the extension after it is refused — no commitment, no balance moved — and the
unfunded machine is destroyed. -/
@[req "OPS-42"]
theorem fence_first_witness :
    let w := run Fence.current fenceWorld paidMachineTrace
    w.m = { commitment := 0, runwayUntil := 0, fence := none,
            destroyed := true, gone := true } ∧
    w.balance = 1000 := by decide

/-- The 2026-09-02 amendment's trace, "the worker reads *unfunded*, the extension commits and grows
the commitment, the worker's `IS NULL` write then succeeds because nothing has touched that
column, and the machine the customer has just paid for is destroyed": with the re-check outside
the fence transaction it is reachable. The customer paid 100 and the disk is gone. -/
@[req "OPS-42"]
theorem paid_machine_deleted_without_recheck_inside_fence :
    let w := run { Fence.current with recheckInsideFence := false } fenceWorld paidMachineTrace
    w.m.commitment = 100 ∧ w.m.destroyed = true ∧ w.balance = 900 := by decide

/-- With the fence holding the episode and the guard's own-id clause, the retry's attempt
"contends on the same id and executes": the machine is destroyed on the second attempt. -/
@[req "OPS-42"]
theorem retry_executes_witness :
    let w := run Fence.current fenceWorld retryTrace
    w.m.destroyed = true ∧
    w.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    w.attempt = some { op := ⟨3⟩, ep := ⟨1⟩,
                       row := { status := .succeeded, claim := ⟨1⟩, record := 0, revision := 2 }, retried := true } := by
  decide

/-- The 2026-09-08 amendment's trace, with the column holding the attempt's id — and the same
trace under the guard as it stood until 2026-09-02, "`IS NULL` alone": either way the retry's
write "affected no row, read that as "another actor won", and settled `succeeded` recording that
no mutation was required — resolving the episode on a machine still running and still billing".
The episode closes `funded` on a machine whose stored date is still today. -/
@[req "OPS-42"]
theorem retry_refused_with_attempt_id :
    let w := run { Fence.current with fenceHolds := .attemptId } fenceWorld retryTrace
    let w' := run { Fence.current with ownIdClause := false } fenceWorld retryTrace
    w.m = { commitment := 0, runwayUntil := 0, fence := none,
            destroyed := false, gone := false } ∧
    w.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    w'.m.destroyed = false ∧
    w'.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } := by decide

/-- `OPS-41`'s 2026-09-04 defect inside the lifecycle: under the date predicate the sub-second
machine is routed, read unfunded, and the worker goes to the provider; under the withdrawn
`usable_sats > 0` it is routed, aborted, settled `succeeded` "saying no mutation was needed",
the episode closed `funded`, the fence cleared — and the machine row is exactly what it was, so
the next pass routes it again and the same trace runs again on a fresh episode, "once per sweep,
each cycle minting a tenant-visible operation that claims to be done". The abort has no fixed
point. -/
@[req "OPS-41"]
theorem withdrawn_predicate_loops_in_lifecycle :
    let p := { Fence.current with abortPredicate := .sats }
    let w := run p subSecondWorld abortTrace
    (run Fence.current subSecondWorld [.sweep, .claim, .fenceTxn, .fenceWrite]).phase =
      .fenced ⟨1⟩ ∧
    w.m = subSecondWorld.m ∧
    w.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    (run p w abortTrace).m = subSecondWorld.m ∧
    (run p w abortTrace).episode =
      some { id := ⟨3⟩, state := .closed .funded, reasons := [.exhausted] } := by decide

/-- `OPS-41`'s 2026-09-05 date write: the abort re-derives a date a hundred seconds out and
writes it, so the sweep does not route the machine again; on `agedWorld` the date is a hundred
seconds from the re-check's clock. Without the write, "an abort that re-derived a future date and
wrote nothing left the stored one in the past — so the next pass routed the same machine, the
worker aborted again". -/
@[req "OPS-41"]
theorem abort_without_date_write_reroutes :
    let w := run Fence.current staleDateWorld abortTrace
    let w' := run { Fence.current with abortWritesDate := false } staleDateWorld abortTrace
    w.m.runwayUntil = 100 ∧
    w.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    sweep Fence.current w = w ∧
    (run Fence.current agedWorld abortTrace).m.runwayUntil = 200 ∧
    (run Fence.current agedWorld abortTrace).episode =
      some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    w'.m.runwayUntil = 0 ∧ sweep Fence.current w' ≠ w' := by decide

/-- The stored date a hundred seconds past. -/
def pastDateWorld : World := { fenceWorld with now := 100 }

/-- The same, and no rate for the machine's currency. -/
def pastDateNoRateWorld : World := { pastDateWorld with rate := none }

/-- `LDG-16`: "The exhaustion sweep MUST route a machine where its stored `runway_until` has
passed and its currency has a rate (`LDG-59`) and it is not recorded gone, and MUST NOT route it
otherwise." With no rate a
past date routes nothing — the sweep enqueues no cancellation and opens no episode — and once the
rate has returned the same date routes; with a rate, a date reached routes and a future one does
not. Under the predicate `LDG-16`'s note withdrew on 2026-10-02, "MUST route a machine where its
stored `runway_until` has passed, and MUST NOT route it otherwise", the sweep opens an episode on
the date alone, which is `LDG-65`'s withdrawn "A machine whose runway expires mid-outage is
cancelled normally". -/
@[req "LDG-16"]
theorem routed_on_date_and_rate_witness :
    sweep Fence.current pastDateNoRateWorld = pastDateNoRateWorld ∧
    pastDateNoRateWorld.routed Fence.current = false ∧
    (run Fence.current pastDateNoRateWorld [.rateRestored 1, .sweep]).episode =
      some { id := ⟨1⟩, state := .attempting, reasons := [.exhausted] } ∧
    pastDateWorld.routed Fence.current = true ∧
    ({ pastDateWorld with m := { pastDateWorld.m with runwayUntil := 100 } }).routed
      Fence.current = true ∧
    ({ pastDateWorld with m := { pastDateWorld.m with runwayUntil := 101 } }).routed
      Fence.current = false ∧
    (sweep { outageGuards Fence.current with sweepNeedsRate := false } pastDateNoRateWorld).episode =
      some { id := ⟨1⟩, state := .attempting, reasons := [.exhausted] } := by decide

/-- `ADR-0026`'s sources in `ADR-0027`'s window: honest `100`s, and a poisoned `103` as the
newest pass. The stale-date machine is the pin: a hundred satoshis committed, so at `100` the
re-check derives one second of runway and at `103` none. -/
def poisonedPassTrace : List Fence.Event := .pass [100, 100, 100, 103] 0 :: cancellationTrace

/-- The median control fixes the abort's two guards, which its trace runs through, so a flip of
either has its own red build and not this one. The values are `current`'s, not an alternative
rule. -/
def medianGuards (p : Params) : Params := { p with abortPredicate := .date, abortWritesDate := true }

/-- `LDG-58`: "The rate is the lower median of the rate observations for its currency". The
poisoned pass moves the lower median nowhere — `LDG-16`: "No single rate observation moves the
rate outside the range the window's other observations carry" — the re-check derives at `100`,
aborts, writes the date, and the episode closes `funded`. Under the rule that stood before
`ADR-0027`, one pass's observation is the rate: the re-check derives at `103`, the cancellation
proceeds, and the disk is destroyed on one observation. -/
@[req "LDG-58"]
theorem window_median_witness :
    let p := medianGuards Fence.current
    let good := run p staleDateWorld poisonedPassTrace
    let bad := run { p with rateIsWindowMedian := false } staleDateWorld poisonedPassTrace
    good.rate = some 100 ∧ good.m.destroyed = false ∧ good.m.runwayUntil = 1 ∧
    good.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    bad.rate = some 103 ∧ bad.m.destroyed = true := by decide

/-- `OPS-41`'s suspension key. Keyed on the tenant's current state, a suspended tenant's funded
machine is cancelled regardless of funding, and a resumed tenant's machine, funded before the
worker claimed, is found funded and kept: the episode closes `funded` under its one reason,
`tenant_suspended`. Keyed on the episode's `reasons` set — "the reason is history" — the same
resumed tenant "still had `tenant_suspended` on the episode, and a later attempt skipped the
funding check and destroyed a machine its live tenant had paid for". -/
@[req "OPS-41"]
theorem suspension_keyed_on_current_state_witness :
    let w := run Fence.current fenceWorld resumedTenantTrace
    let s := run Fence.current fundedWorld suspendedTenantTrace
    let w' := run { Fence.current with suspensionKey := .episodeReasons } fenceWorld
      resumedTenantTrace
    w.m.destroyed = false ∧ w.m.commitment = 100 ∧ w.balance = 900 ∧ w.m.fence = none ∧
    w.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.tenantSuspended] } ∧
    s.m.destroyed = true ∧ s.m.commitment = 100 ∧
    w'.m.destroyed = true ∧ w'.balance = 900 := by decide

/-- Pin the historical suspension key, the retained retry guard, and the guards the
holding-then-extend trace reads. Other controls must refute only their own witness. -/
def holdingExtensionParams : Fence.Params :=
  { operatorGuards Fence.current with
    suspensionKey := .episodeReasons,
    retryDeletes := true, retryNeedsFence := true, graceAtClaim := true,
    pausedGraceInFence := true, pauseFundingGrace := true, extendNeedsRate := true }

/-- Refutes `Provisiond.Fence.extension_first` without `hk : p.suspensionKey = .currentState`.
The worker is already holding its claim when the resumed tenant extends; the historical
episode reason then fences a funded machine despite every retained hypothesis. -/
@[req "OPS-42"]
theorem holding_extension_with_episode_reasons :
    let p := holdingExtensionParams
    let w := run p fenceWorld [.suspend, .resume, .claim]
    let a : Attempt :=
      { op := ⟨2⟩, ep := ⟨1⟩,
        row := { status := .running, claim := ⟨1⟩, record := 0, revision := 1 } }
    p.retryNeedsFence = true ∧ w.phase = .holding ⟨1⟩ ∧ w.rate = some 1 ∧
    w.attempt = some a ∧ a.retried = false ∧ w.suspended = false ∧ w.m.fence = none ∧
    100 ≤ w.balance ∧ p.abort w.now (w.m.commitment + 100) w.prot 1 = true ∧
    (fenceTxn p (extend p w 100) none).phase = .fenced ⟨1⟩ := by decide

/-- Pin every fence parameter read by the holding retry's extension and transaction. -/
def holdingRetryWithoutFenceParams : Fence.Params :=
  { holdingExtensionParams with
    suspensionKey := .currentState, retryNeedsFence := false,
    rederiveFirst := true }

/-- Refutes `Provisiond.Fence.extension_first` without `hguard : p.retryNeedsFence = true`.
The retry already holds its claim, its fence is null, and its extension is funded. -/
@[req "OPS-42"]
theorem holding_retry_without_fence_refutes_extension_first :
    let p := holdingRetryWithoutFenceParams
    let a : Attempt :=
      { op := ⟨2⟩, ep := ⟨1⟩,
        row := { status := .running, claim := ⟨1⟩, record := 0, revision := 1 }, retried := true }
    let w : World :=
      { fenceWorld with
        phase := .holding ⟨1⟩, attempt := some a,
        episode := some { id := ⟨1⟩, state := .attempting, reasons := [.exhausted] } }
    p.retryNeedsFence = false ∧ p.suspensionKey = .currentState ∧
    w.phase = .holding ⟨1⟩ ∧ w.rate = some 1 ∧ w.attempt = some a ∧
    w.suspended = false ∧ w.m.fence = none ∧ 100 ≤ w.balance ∧
    p.abort w.now (w.m.commitment + 100) w.prot 1 = true ∧
    (fenceTxn p (extend p w 100) none).phase = .fenced ⟨1⟩ := by decide

/-- `OPS-41`'s fifth step on a machine carrying an open record. With no rate returning, the
conditional write affects the record's row and the cancellation proceeds: the funded machine is
destroyed at the bound. With restoration committing after the fence transaction read no rate and
before its conditional write, the write affects no row, "the worker takes step 3 at that returned
rate", and the machine funded at the restored rate is kept with no
provider call. Without the write the transaction's read is taken at its word, which `OPS-41`
says "would let the worker delete a funded fleet on stale evidence". -/
@[req "OPS-41"]
theorem conditional_write_at_the_bound_witness :
    let c := run Fence.current boundWorld outageCancelTrace
    let w := run Fence.current boundWorld restoredRateTrace
    let w' := run { Fence.current with outageWrite := false } boundWorld restoredRateTrace
    c.m.destroyed = true ∧
    c.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.rateOutageBound] } ∧
    w.m.destroyed = false ∧ w.m.fence = none ∧ w.rate = some 1 ∧
    w.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.rateOutageBound] } ∧
    w'.m.destroyed = true ∧ w'.rate = some 1 := by decide

/-- The order as it stood on 2026-09-09, before `OPS-41`'s first step was put in front of it. The
gone-race control fixes that one guard off so that `OPS-42`'s open-episode term is what decides
its trace; the withdrawn position is the trap that term was written for, not a current rule. -/
def beforeFirstStep (p : Params) : Params := { p with goneOrClosedFirst := false }

/-- `ADR-0021`'s gone-write in the lifecycle. On a stalled, fenced episode it closes the episode
`resource_gone` and clears the fence in one step. Racing the fence write, under the 2026-09-09
open-episode term the write affects no row, the worker aborts, and the attempt settles under a
closed episode that stays closed with no fence. Without the term the write is admitted on a
closed episode: the provider is called on a machine already gone, the terminal transaction finds
the episode closed and clears nothing, and "a fence set under a closed episode would clear
never" — every extension is refused, and the invariant that a set fence names an open episode is
false.

The race runs under `beforeFirstStep`, the order as it stood on 2026-09-09. Since
2026-10-02 `OPS-41`'s first step reads the same closed episode in the same transaction and
settles the attempt before the write is reached (`gone_settles_first_witness`), so with it on the
write's term decides nothing on this trace; `OPS-42` keeps the term, and pinning the newer step
off is what lets this witness go red for the term's removal and for nothing else. -/
@[req "OPS-48"]
theorem gone_write_witness :
    let g := run Fence.current fenceWorld goneAfterStallTrace
    let w := run (beforeFirstStep Fence.current) fenceWorld goneRaceTrace
    let w' := run (beforeFirstStep { Fence.current with fenceOnOpenEpisode := false }) fenceWorld
      goneRaceTrace
    g.m.fence = none ∧ g.m.gone = true ∧
    g.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    w.m.fence = none ∧ w.m.destroyed = false ∧
    w.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    w.attempt = some { op := ⟨2⟩, ep := ⟨1⟩,
                       row := { status := .succeeded, claim := ⟨1⟩, record := 0, revision := 2 } } ∧
    w'.m.fence.isSome = true ∧ w'.m.destroyed = true ∧
    w'.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    extend Fence.current w' 100 = w' ∧
    fenceNamesOpenEpisode w' = false := by decide

/-- `ADR-0021`'s other guard: `retry` as "a conditional write on `(id, state = stalled)`". After
the gone-write closed the stalled episode, a retry affects no row: the episode stays closed and no
attempt is enqueued. As a plain write it reopens the closed episode `attempting` with a fresh
attempt against a machine recorded gone, and "a close is permanent" is false. -/
@[req "OPS-48"]
theorem retry_guard_witness :
    let w := run Fence.current fenceWorld (goneAfterStallTrace ++ [.retry])
    let w' := run { Fence.current with retryGuard := false } fenceWorld
      (goneAfterStallTrace ++ [.retry])
    w.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    (w.attempt.map (·.op)) = some ⟨2⟩ ∧
    w'.episode = some { id := ⟨1⟩, state := .attempting, reasons := [.exhausted] } ∧
    (w'.attempt.map (·.op)) = some ⟨3⟩ ∧ w'.m.gone = true := by decide

/-- Pin the guards read on the way to the closed episode, retaining both close guards until
the individual refutation overrides one. -/
def closedEpisodeRefutationParams : Fence.Params :=
  { operatorGuards Fence.current with
    rederiveFirst := true, retryDeletes := true,
    retryNeedsFence := true, graceAtClaim := true, pausedGraceInFence := true,
    pauseFundingGrace := true, keepGuard := true, keepWritesDate := true }

def closedRetryRefutationParams : Fence.Params :=
  { closedEpisodeRefutationParams with retryGuard := false }

/-- Refutes `Provisiond.Fence.closed_step` without `hg : p.retryGuard = true`, retaining
`hkeep : p.keepGuard = true`. The reopened episode keeps id 1 rather than the next id 3. -/
@[req "OPS-48"]
theorem retry_reopens_closed_episode :
    let p := closedRetryRefutationParams
    let w := run p fenceWorld goneAfterStallTrace
    p.keepGuard = true ∧
    w.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    w.nextId = 3 ∧
    (step p w .retry).episode =
      some { id := ⟨1⟩, state := .attempting, reasons := [.exhausted] } := by decide

def closedKeepRefutationParams : Fence.Params :=
  { closedEpisodeRefutationParams with keepGuard := false }

/-- Refutes `Provisiond.Fence.closed_step` without `hkeep : p.keepGuard = true`, retaining
`hg : p.retryGuard = true`. Keep replaces an existing close instead of preserving its row
or opening an attempting episode under the next id. -/
@[req "OPS-48"]
theorem keep_rewrites_closed_episode :
    let p := closedKeepRefutationParams
    let w := run p fenceWorld goneAfterStallTrace
    p.retryGuard = true ∧ w.phase = .idle ∧
    w.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    w.nextId = 3 ∧
    (step p w .keep).episode =
      some { id := ⟨1⟩, state := .closed .kept, reasons := [.exhausted] } := by decide

/-! ### The rate outage (`ADR-0029`)

One outage, begun at the clock's zero under a bound of a hundred seconds. Each guard of
2026-10-02 has one witness that runs under `Fence.current` and pairs it with its off position,
and that off position is built on `outageGuards`, so that it differs from the current rule in the
named field alone. The other traces run under `outageGuards`, with any older guard their trace
turns on fixed beside it and named in the docstring. The exception is
`the_no_rate_branch_as_it_stood_witness`, which is `pv-gip.23`'s defect: it is no guard's pair,
and on `outageGuards` it turns off every field that defect needed, each named in its docstring,
and not all in one `Params`. -/

/-- A claim, the fence transaction, and whatever the worker would do had it fenced. -/
def freshOutageTrace : List Fence.Event :=
  [.claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- `OPS-41`'s fourth step on the fresh outage: "The claim defers: the operation is returned to
`queued` by `OPS-8`'s ordinary short delay, and no fence is written." The row is `queued` again
under the number the claim took, the machine row is untouched, no provider call was made, the
attempt has not settled and the episode is open. Under the wording `OPS-41`'s note withdrew,
"**Where there is no rate, the cancellation proceeds.**", the conditional write is reached before
the deadline: it affects no row with still no rate, the cancellation proceeds, and the live
machine is fenced and destroyed on a stored date that passed with no rate, its episode closed
`resource_gone`.

Changed with `old`, which turned `absentRecordProceeds` off as well as `noRateWaits` and so
asserted what the two withdrawn readings did together — the attempt settled with no mutation and
the sweep queued the machine again. That trace is `the_no_rate_branch_as_it_stood_witness`'s now,
and this pair differs in `noRateWaits` alone. -/
@[req "OPS-41"]
theorem fresh_outage_waits_witness :
    let w := run Fence.current freshOutageWorld freshOutageTrace
    let old := run { outageGuards Fence.current with noRateWaits := false }
      freshOutageWorld freshOutageTrace
    w.m = freshOutageWorld.m ∧ w.phase = .idle ∧
    w.episode = some { id := ⟨1⟩, state := .attempting, reasons := [.exhausted] } ∧
    w.attempt = some { op := ⟨2⟩, ep := ⟨1⟩,
                       row := { status := .queued, claim := ⟨1⟩, record := 0, revision := 2 } } ∧
    old.rate = none ∧ old.deadlinePassed Fence.current = false ∧ old.m.destroyed = true ∧
    old.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } := by
  decide

/-- `pv-gip.23`'s defect, the no-rate branch as it stood before 2026-10-02 — not a pair: it turns
off every field the defect needed, each a rule of that day in the off position
`Fence.Params`'s docstring gives it. `noRateWaits`, so that the conditional write is reached
before the deadline. `absentRecordProceeds`, so that the write affecting no row, with still no
rate, settles as the no-mutation case. And `sweepNeedsRate`, in the last conjunct's sweep alone,
so that the sweep routes on the stored date with no rate. `ADR-0029` has it: "The write affects
no row, and `OPS-41` reads zero rows as the machine's meter having stopped: the cancellation
settles as the no-mutation case, the episode closes, and the sweep queues it again." In the fresh
outage the live machine's attempt settles `succeeded` with the machine kept, its episode closes
`funded`, and the sweep, on the date alone as it then routed, opens the next episode against the
same machine. -/
@[req "OPS-41"]
theorem the_no_rate_branch_as_it_stood_witness :
    let old := run { outageGuards Fence.current with noRateWaits := false,
                                                     absentRecordProceeds := false }
      freshOutageWorld freshOutageTrace
    old.m.destroyed = false ∧
    old.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    (old.attempt.map (·.row.status)) = some .succeeded ∧
    (sweep { outageGuards Fence.current with sweepNeedsRate := false } old).episode =
      some { id := ⟨3⟩, state := .attempting, reasons := [.exhausted] } := by decide

/-- The deferred attempt, the clock at the deadline, and the next claim. -/
def waitEndsAtBoundTrace : List Fence.Event :=
  [.advance 100, .claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- `OPS-39`: "The wait `OPS-41`'s order gives a cancellation while its machine's currency has no
rate is a delay and not a denial: it ends at the rate's return or at `LDG-64`'s bound". One
attempt, deferred and then let through, at an unchanged bound: claimed in the fresh outage it
defers, with the machine row untouched and the row `queued`; a hundred seconds on, with no rate
returned and the maximum what it was, the deadline it deferred against has passed, the next claim
proceeds, and the machine is destroyed, its episode closed `resource_gone`. The rate's return is
`returned_rate_decides_on_the_predicate_witness`'s. This is no guard's pair: it runs under
`outageGuards`, and no older guard decides anything on its trace. -/
@[req "OPS-39"]
theorem the_wait_ends_at_the_bound_witness :
    let p := outageGuards Fence.current
    let waiting := run p freshOutageWorld [.claim, .fenceTxn]
    let ended := run p waiting waitEndsAtBoundTrace
    waiting.deadlinePassed Fence.current = false ∧ waiting.phase = .idle ∧ waiting.m = freshOutageWorld.m ∧
    (waiting.attempt.map (·.row.status)) = some .queued ∧
    ended.rate = none ∧ ended.deadline = waiting.deadline ∧ ended.maxOutage = waiting.maxOutage ∧
    ended.deadlinePassed Fence.current = true ∧ ended.m.destroyed = true ∧
    ended.episode =
      some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } := by decide

/-- The two models on one question — which system cancellation waits with no rate, and which
continues — on the two traces where the reason an attempt was enqueued under and its tenant's
state at the re-check point opposite ways. `OPS-41`'s exemption is "keyed on the tenant's current
state, not on the reason the operation was enqueued under". An attempt enqueued `exhausted`,
whose tenant is suspended before the claim: the worker's re-check proceeds, and the matrix's row
for a funding cancellation under a suspended tenant continues. An attempt enqueued
`tenant_suspended`, whose tenant is resumed before the claim: the re-check defers, and the
matrix's row for a suspension's cancellation under an active tenant waits. The suspension key is
fixed beside `outageGuards`, since the second trace is the one its withdrawn form decides. -/
@[req "OPS-41"]
theorem the_matrix_and_the_worker_agree_witness :
    let p := { outageGuards Fence.current with suspensionKey := .currentState }
    let joined := run p freshOutageWorld [.suspend, .claim]
    let resumed := run p { fenceWorld with rate := none } [.suspend, .resume, .claim]
    joined.episode = some { id := ⟨1⟩, state := .attempting,
                            reasons := [.tenantSuspended, .exhausted] } ∧
    joined.attempt.map (recheck p joined · none) = some (.proceed none) ∧
    Admission.underNoRate Admission.current
      (if joined.suspended then Admission.TenantState.suspended else Admission.TenantState.active)
      .fundingCancellation = .continues ∧
    resumed.episode = some { id := ⟨1⟩, state := .attempting, reasons := [.tenantSuspended] } ∧
    resumed.attempt.map (recheck p resumed · none) = some .defer ∧
    Admission.underNoRate Admission.current
      (if resumed.suspended then Admission.TenantState.suspended else Admission.TenantState.active)
      .suspensionCancellation = .waits := by decide

/-- `OPS-41`: the worker decides "inside the fence transaction and on what that transaction
reads, never on its claim snapshot". An attempt claimed while a rate existed, whose rate is lost
before its fence transaction, defers; and one claimed with no rate, whose rate is restored before
its fence transaction, reads that rate, re-derives at it and keeps the machine it funds, with no
conditional write on a record to make. -/
@[req "OPS-41"]
theorem the_transaction_decides_witness :
    let p := outageGuards Fence.current
    let lost := run p (enqueue fenceWorld .exhausted) [.claim, .rateLost 0, .fenceTxn, .fenceWrite]
    let back := run p fundedOutageWorld
      [.claim, .rateRestored 1, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]
    lost.phase = .idle ∧ lost.m.fence = none ∧
    (lost.attempt.map (·.row.status)) = some .queued ∧
    lost.episode = some { id := ⟨1⟩, state := .attempting, reasons := [.exhausted] } ∧
    back.m.destroyed = false ∧ back.m.fence = none ∧
    back.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } := by
  decide

/-- `OPS-41`: "each later eligible claim decides again from step 1, so a suspension that joins the episode,
a rate that returns and a machine recorded gone are each seen at the next claim". A suspension
joining the deferred attempt's episode: the next claim proceeds to the provider call, with still
no rate and the deadline not passed. -/
@[req "OPS-41"]
theorem suspension_joins_the_wait_witness :
    let w := run (outageGuards Fence.current) freshOutageWorld
      [.claim, .fenceTxn, .suspend, .claim, .fenceTxn, .fenceWrite,
       .providerDelete true (some true), .settle]
    w.rate = none ∧ w.deadlinePassed Fence.current = false ∧ w.m.destroyed = true ∧
    w.episode = some { id := ⟨1⟩, state := .closed .resourceGone,
                       reasons := [.tenantSuspended, .exhausted] } := by decide

/-- The deferred attempt, the clock moved on, the rate back at one, and the next claim. -/
def rateReturnsTrace (later : Nat) : List Fence.Event :=
  [.claim, .fenceTxn, .advance later, .rateRestored 1, .claim, .fenceTxn, .fenceWrite,
   .providerDelete true (some true), .settle]

/-- The rate returning before the deadline, at `50`, and one second after it, at `101`: either
way the next claim reads a rate — `OPS-41`'s third step, "The worker re-derives and applies the
predicate above" — so the unfunded machine is cancelled and the funded one is kept, its episode
closed `funded`. The deadline decides nothing once a rate exists. -/
@[req "OPS-41"]
theorem returned_rate_decides_on_the_predicate_witness :
    let p := outageGuards Fence.current
    (run p freshOutageWorld (rateReturnsTrace 50)).m.destroyed = true ∧
    (run p fundedOutageWorld (rateReturnsTrace 50)).m.destroyed = false ∧
    (run p fundedOutageWorld (rateReturnsTrace 50)).episode =
      some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    (run p freshOutageWorld (rateReturnsTrace 101)).m.destroyed = true ∧
    (run p fundedOutageWorld (rateReturnsTrace 101)).m.destroyed = false ∧
    (run p fundedOutageWorld (rateReturnsTrace 101)).episode =
      some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } := by decide

/-- The machine recorded gone mid-outage, and the queued attempt's next claim. -/
def goneMidOutageTrace : List Fence.Event :=
  [.goneWrite, .claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- `OPS-41`'s first step: "**The machine is recorded gone, or its episode is closed.**" The next
claim after the gone-write makes no provider call and settles `succeeded` under the episode the
gone-write closed, with no rate and with one; and "**It writes no `runway_until`**" — the stored
date is what it was, though with a rate the clock has moved fifty seconds past it. Without the
step the order begins at the suspension read, and with no rate and the deadline not passed the
attempt of a machine already gone defers, and goes on deferring until the bound. -/
@[req "OPS-41"]
theorem gone_settles_first_witness :
    let w := run Fence.current freshOutageWorld goneMidOutageTrace
    let r := run Fence.current (enqueue fenceWorld .exhausted) (.advance 50 :: goneMidOutageTrace)
    let old := run { outageGuards Fence.current with goneOrClosedFirst := false } freshOutageWorld
      goneMidOutageTrace
    w.m.destroyed = false ∧ w.m.fence = none ∧ w.m.runwayUntil = 0 ∧
    w.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    (w.attempt.map (·.row.status)) = some .succeeded ∧
    r.m.destroyed = false ∧ r.m.runwayUntil = 0 ∧
    (r.attempt.map (·.row.status)) = some .succeeded ∧
    (old.attempt.map (·.row.status)) = some .queued := by decide

/-- The clock reaches the deadline, and the queued attempt is claimed. -/
def unrecordedBoundTrace : List Fence.Event :=
  [.advance 100, .claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- `OPS-41`'s fifth step, the deadline passed with still no rate: the next claim writes the
fence and cancels, for a machine the meter opened no record for — "Where it affects no row and
there is still no rate, the machine carries no open record and the cancellation proceeds as
well" — and for one whose record the meter opened. Under the reading `OPS-41`'s note withdrew,
"the machine's own meter stopped (`LDG-74`), there is nothing left to cancel, and it settles as
the no-mutation case", the live machine with no record is kept past the bound and its episode
closes `funded`. -/
@[req "OPS-41"]
theorem deadline_passed_cancels_witness :
    let w := run Fence.current freshOutageWorld unrecordedBoundTrace
    let opened := run Fence.current freshOutageWorld [.meterOpens]
    let recorded := run Fence.current opened unrecordedBoundTrace
    let old := run { outageGuards Fence.current with absentRecordProceeds := false }
      freshOutageWorld unrecordedBoundTrace
    w.outageOpen = false ∧ w.rate = none ∧ w.m.destroyed = true ∧
    w.episode = some { id := ⟨1⟩, state := .closed .resourceGone, reasons := [.exhausted] } ∧
    opened.outageOpen = true ∧ recorded.m.destroyed = true ∧
    old.m.destroyed = false ∧
    old.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } := by
  decide

/-- `OPS-41`: "**One case is left unordered, and it is accepted** (`ADR-0029`): for a machine with
no record nothing orders the worker against a rate returning at that instant". The funded machine
with no record, claimed at the deadline, with the rate returning at one. Where the worker's read
after its write sees the return, it re-derives and the machine is kept; where the return commits
straight after the transaction, unseen, the cancellation has proceeded and the machine is
destroyed with a rate in force that funds it. The model has both traces and prefers neither. -/
@[req "OPS-41"]
theorem unordered_return_at_the_bound_witness :
    let p := outageGuards Fence.current
    let seen := run p fundedOutageWorld
      [.advance 100, .claim, .fenceTxn (some 1), .fenceWrite, .providerDelete true (some true),
       .settle]
    let unseen := run p fundedOutageWorld
      [.advance 100, .claim, .fenceTxn, .rateRestored 1, .fenceWrite,
       .providerDelete true (some true), .settle]
    seen.rate = some 1 ∧ seen.m.destroyed = false ∧
    seen.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    unseen.rate = some 1 ∧ unseen.m.destroyed = true := by decide

/-- A funded machine a hundred seconds into the outage, at its deadline, with no record: one the
meter never posted for. -/
def unrecordedWorld : World := { fundedWorld with rate := none, now := 100 }

/-- `LDG-64`'s canceller, once. -/
def boundCancellerTrace : List Fence.Event := [.outageBound]

/-- `LDG-64`: "The bound's cancellation reaches every machine not recorded gone priced in the
outage's currency, except a pay-first machine,
whether or not the meter opened a `rate_outage` record for it". At the deadline the canceller
opens the machine's episode under `rate_outage_bound`, record or no record, and one second before
it enqueues nothing. Under the scope `OPS-41`'s note withdrew, "A `rate_outage_bound`
cancellation is enqueued only for a machine carrying such a record", the machine with no record
is passed over at the bound and one with a record is not. -/
@[req "LDG-64"]
theorem bound_reaches_every_machine_witness :
    let w := run Fence.current unrecordedWorld boundCancellerTrace
    let old := { outageGuards Fence.current with boundReachesAll := false }
    w.episode = some { id := ⟨1⟩, state := .attempting, reasons := [.rateOutageBound] } ∧
    (run Fence.current { unrecordedWorld with now := 99 } boundCancellerTrace).episode = none ∧
    (run old unrecordedWorld boundCancellerTrace).episode = none ∧
    (run old { unrecordedWorld with outageOpen := true } boundCancellerTrace).episode =
      some { id := ⟨1⟩, state := .attempting, reasons := [.rateOutageBound] } := by decide

/-- `LDG-64`'s canceller, and then a worker with whatever it would do had it fenced. -/
def payFirstBoundTrace : List Fence.Event := .outageBound :: freshOutageTrace

/-- `unrecordedWorld`'s machine, at the outage's deadline, as a pay-first one. -/
def payFirstWorld : World := { unrecordedWorld with payFirst := true }

/-- A pay-first machine at the same deadline with a funding cancellation already queued. -/
def payFirstQueuedWorld : World := { freshOutageWorld with payFirst := true, now := 100 }

/-- `LDG-64`: "A pay-first machine (`PRV-51`) has no deadline." At the outage's bound the canceller
opens nothing for it, and a funding cancellation already queued for it still defers. Without the
exception both machines are destroyed inside a period the provider was already paid for. The other
rules of the outage are pinned by `outageGuards`, because the queued machine's trace also turns on
`noRateWaits`. -/
@[req "LDG-64"]
theorem pay_first_outlives_the_bound_witness :
    let p := outageGuards Fence.current
    let paid := run p payFirstWorld payFirstBoundTrace
    let queued := run p payFirstQueuedWorld payFirstBoundTrace
    let old := { p with payFirstExempt := false }
    paid = payFirstWorld ∧
    queued.m = payFirstQueuedWorld.m ∧ queued.attempt.map (·.row.status) = some .queued ∧
    (run old payFirstWorld payFirstBoundTrace).m.destroyed = true ∧
    (run old payFirstQueuedWorld payFirstBoundTrace).m.destroyed = true := by decide

/-- `OVR-19`: the maximum tolerated outage is "read at the value in force when `LDG-64`'s
deadline is computed, for an outage already open too". Fifty seconds into the outage the attempt
has deferred twice against a deadline of `100`. Lowered to thirty, below the time already run,
the deadline is `30` and the next claim proceeds with no further wait; raised to three hundred
instead, a claim at the old deadline defers against the new one. -/
@[req "OVR-19"]
theorem bound_is_the_setting_in_force_witness :
    let p := outageGuards Fence.current
    let waiting := run p freshOutageWorld [.claim, .fenceTxn, .advance 50, .claim, .fenceTxn]
    let lowered := run p waiting
      [.setMaxOutage 30, .claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]
    let raised := run p waiting
      [.setMaxOutage 300, .advance 50, .claim, .fenceTxn, .fenceWrite,
       .providerDelete true (some true), .settle]
    waiting.deadline = 100 ∧ waiting.phase = .idle ∧ waiting.m.fence = none ∧
    lowered.deadline = 30 ∧ lowered.m.destroyed = true ∧
    raised.deadline = 300 ∧ raised.m.destroyed = false ∧ raised.m.fence = none ∧
    (raised.attempt.map (·.row.status)) = some .queued := by decide

/-- A hundred satoshis asked of the tenant's balance. -/
def haltedExtensionTrace : List Fence.Event := [.extend 100]

/-- `LDG-40`: "With no rate for the machine's currency, an extension of runway MUST halt as a
create does". With no rate the extension leaves the world as it was — `LDG-62`: "The halted
extension opens or grows no commitment and moves no balance" — and once the rate is back it is
admitted as before. Without the rule, the model as it stood before 2026-10-02: the commitment
grows at no rate at all, the balance is taken, and the stored date stays in the past. -/
@[req "LDG-40"]
theorem extension_halts_without_a_rate_witness :
    let w := run Fence.current freshOutageWorld haltedExtensionTrace
    let back := run Fence.current freshOutageWorld (.rateRestored 1 :: haltedExtensionTrace)
    let old := run { outageGuards Fence.current with extendNeedsRate := false } freshOutageWorld
      haltedExtensionTrace
    w = freshOutageWorld ∧ back.m.commitment = 100 ∧ back.balance = 900 ∧
    old.m.commitment = 100 ∧ old.balance = 900 ∧ old.m.runwayUntil = 0 := by decide

end Fence

/-! ## Restore

The first live history has a backup that predates all of it: the engine claims a create, the provider
applies it and it settles; a delete is claimed, applied and settled; the tenant extends the
machine to 100 and revokes its token; the fan-out parent that was running settles. Then the crash.
A separate history below backs up after the create claim and before the provider applies it.
The guard witness pairs flip one field of `Restore.current` and assert the fields that parameter
decides. The restart and migration witnesses exercise the column and backfill separately. -/

section Restore
open Provisiond.Restore

/-- Row 0 a `queued` create, row 1 a `running` `suspend_tenant` parent, row 2 a `queued` delete,
every other row a settled refresh the engine never touches. The stored date is already past. -/
def liveStore : Restore.Store :=
  { ops := fun j =>
      if j = ⟨0⟩ then { kind := .createMachine, status := .queued, applied := false }
      else if j = ⟨1⟩ then { kind := .suspendTenant, status := .running, applied := false }
      else if j = ⟨2⟩ then { kind := .deleteMachine, status := .queued, applied := false }
      else { kind := .refresh, status := .succeeded, applied := true },
    machine := { runwayUntil := 0, recordedGone := false },
    credentialGen := 0,
    record := none }

/-- The lost interval: nine committed steps, all after the backup. -/
def lostInterval : History :=
  { initial := liveStore,
    steps := [.claim ⟨0⟩, .apply ⟨0⟩, .settle ⟨0⟩ .succeeded, .claim ⟨2⟩, .apply ⟨2⟩,
              .settle ⟨2⟩ .succeeded, .extend 100, .revoke, .settle ⟨1⟩ .succeeded] }

/-- The restore: `Δ = 9`, landed at 50, after the stored date. -/
def restoreTrace : RestoreTrace := { history := lostInterval, delta := 9, now := 50, interval := 60 }

/-- The same store crashed before any step: `STO-5`'s restart. -/
def restartTrace : RestartTrace := { history := { initial := liveStore, steps := [] } }

/-- Step (3)'s instant on `restoreTrace`: thirty seconds after the restore landed at `50`, so
the grace `STO-56` writes, "step (3)'s instant plus one re-derivation interval", is `140` and not
the withdrawn `110`. -/
def stepThreeAt : Nat := 80

/-- `STO-54`'s three steps. -/
def procedure : List Restore.Event := [.lock, .startupPass, .completeProcedure stepThreeAt]

/-- `STO-5`'s clause, "A restore from backup is not a restart and is not covered by this
sentence": the live store is sound, so `restart_never_reorders` covers every restart on it; the
restored store is not — row 0 is `queued` and the provider applied it — so no restart theorem can
be cited for it. -/
@[req "STO-5"]
theorem restore_breaks_soundness :
    liveStore.sound ∧
    restoreTrace.store.ops ⟨0⟩ = { kind := .createMachine, status := .queued, applied := true } ∧
    ¬ restoreTrace.store.sound := by
  refine ⟨fun j hj => ?_, by decide, fun h => ?_⟩
  · simp only [liveStore] at hj ⊢
    by_cases h0 : j = ⟨0⟩ <;> by_cases h1 : j = ⟨1⟩ <;> by_cases h2 : j = ⟨2⟩ <;> simp_all
  · exact absurd (h ⟨0⟩ (by decide)) (by decide)

/-- `OPS-15`'s 2026-09-12 quarantine: the executed create is `needs_reconciliation` after the
pass, the claim finds nothing to order, and the record's `grace_ends_at` is still null — `STO-56`:
"It is null until step (3) of `STO-54`'s procedure is marked". -/
@[req "OPS-15"]
theorem executed_create_quarantined :
    let w := Restore.run Restore.current (bootRestore restoreTrace)
      [.lock, .startupPass, .claim ⟨0⟩]
    (w.store.ops ⟨0⟩).status = .needsReconciliation ∧ w.secondOrder = false ∧
    w.store.record = some { graceEndsAt := none, restoreInstant := 50 } := by decide

/-- Without it — `OPS-15` inspecting `running` rows only — the pass leaves the executed create
`queued`, the claim takes it, and the provider is ordered twice: `ADR-0023`'s "an executed
operation runs twice". -/
@[req "OPS-15"]
theorem executed_create_reordered_without_quarantine :
    (Restore.run { Restore.current with quarantineOnRestore := false } (bootRestore restoreTrace)
      [.lock, .startupPass, .claim ⟨0⟩]).secondOrder = true := by decide

/-- `STO-54`'s record, added 2026-09-20: the process dies after the restore lands and before step
(2)'s mark. Its successor comes up while the record is open, so it is continuing the incident — the
mode is the restore's, `api` serves nothing because step (3) is unmarked, and the record's
`grace_ends_at` is still null for the same reason. What that mode then does to the executed
create is the quarantine's, and `executed_create_quarantined` is where it is asserted. -/
@[req "STO-54"]
theorem crash_inside_procedure_continues_it :
    let w := Restore.run Restore.current (bootRestore restoreTrace)
      [.lock, .crash, .lock, .startupPass]
    w.fault = .restore ∧ (permits Restore.current w).serve = false ∧
    w.store.record = some { graceEndsAt := none, restoreInstant := 50 } := by decide

/-- Without it the successor is an ordinary restart on a restored store, which is the reading the
set permitted by saying nothing: it serves at once, its pass inspects `running` rows only, the
executed create is still `queued`, and the claim orders it again — `ADR-0023`'s "an executed
operation runs twice", reached through the crash window the procedure itself opens. -/
@[req "STO-54"]
theorem crash_inside_procedure_is_the_naive_boot :
    (Restore.run { Restore.current with recordDecidesBoot := false } (bootRestore restoreTrace)
      [.lock, .crash, .lock, .startupPass, .claim ⟨0⟩]).secondOrder = true := by decide

/-- The backup is after claim and before step 8, while the provider later holds the order.
`Live` omits step 8; the null column is the backup's, not a claim about the final live store. -/
def aboutToOrderRestore : RestoreTrace :=
  { history := { initial := liveStore, steps := [.claim ⟨0⟩, .apply ⟨0⟩] },
    delta := 1, now := 50, interval := 60 }

/-- Refused with the restart-only guard: `OPS-15`, "It does not fire while a restore record is
open". No crash here: the `recordDecidesBoot` control has its own witness. -/
@[req "OPS-15"]
theorem create_reconciled_on_restore :
    let w := Restore.run Restore.current (bootRestore aboutToOrderRestore) [.lock, .startupPass]
    (w.store.ops ⟨0⟩).status = .needsReconciliation ∧ (w.store.ops ⟨0⟩).applied = true := by decide

/-- Admitted without the restart-only guard; refutes the restore-trace theorem without `hx`. -/
@[req "OPS-15"]
theorem create_failed_without_restart_guard :
    let w := Restore.run { Restore.current with createExceptionOnRestart := false }
      (bootRestore aboutToOrderRestore) [.lock, .startupPass]
    (w.store.ops ⟨0⟩).status = .failed ∧ (w.store.ops ⟨0⟩).applied = true := by decide

/-- Pin the naive boot and the retained guards for the create, request and absence refutations, so
no `current` witness shares the boot control. -/
def naiveBootRefutationParams : Restore.Params :=
  { recordDecidesBoot := false, quarantineOnRestore := true, exceptionFrozen := true,
    bumpOnRestore := true, twoPassAbsence := true, createExceptionOnRestart := true,
    passEveryStartup := true }

/-- Refutes the restore-trace theorem without `hb`: crash before the pass changes the mode. -/
@[req "OPS-15"]
theorem create_failed_on_naive_successor :
    let w := Restore.run naiveBootRefutationParams (bootRestore aboutToOrderRestore)
      [.lock, .crash, .lock, .startupPass]
    (w.store.ops ⟨0⟩).status = .failed ∧ (w.store.ops ⟨0⟩).applied = true := by decide

/-- The restart pair: `OPS-15`, "A create found `running` at startup with `about_to_order_at`
null MUST be settled `failed`, on a restart only." -/
@[req "OPS-15"]
theorem create_restart_pair :
    (Restore.passOp Restore.current (bootRestart restartTrace)
      { kind := .createMachine, status := .running, applied := false }).status = .failed ∧
    (Restore.passOp Restore.current (bootRestart restartTrace)
      { kind := .createMachine, status := .running, applied := false,
        aboutToOrder := true }).status = .needsReconciliation := by decide

/-- Without the migration a claimed legacy create can be failed despite an applied order. -/
@[req "STO-13"]
theorem legacy_create_failed_without_backfill :
    (Restore.passOp Restore.current (bootRestart restartTrace)
      { kind := .createMachine, status := .running, applied := true }).status = .failed ∧
    (Restore.passOp Restore.current (bootRestart restartTrace) (Restore.migrateCreate
      { kind := .createMachine, status := .running, applied := true })).status =
      .needsReconciliation := by decide

/-- Refutes `Provisiond.Restore.bumped_before_first_request` without
`hr : p.recordDecidesBoot = true`, retaining `hb : p.bumpOnRestore = true`.
The successor serves the restored generation before any bump. -/
@[req "STO-54"]
theorem request_before_bump_on_naive_boot :
    let p := naiveBootRefutationParams
    p.bumpOnRestore = true ∧ restoreTrace.store.credentialGen = 0 ∧
    (Restore.run p (bootRestore restoreTrace) [.lock, .crash, .request 0]).servedGens = [0] := by
  decide

/-- Refutes `Provisiond.Restore.no_absence_on_first_pass` without
`hr : p.recordDecidesBoot = true`, retaining `ht : p.twoPassAbsence = true` and the initially
clear recorded-gone flag. One complete pass after the crash records absence. -/
@[req "STO-54"]
theorem first_pass_absence_on_naive_boot :
    let p := naiveBootRefutationParams
    let w := Restore.run p (bootRestore restoreTrace) [.lock, .crash, .lock, .sweep true false]
    p.twoPassAbsence = true ∧ restoreTrace.store.machine.recordedGone = false ∧
    w.store.machine.recordedGone = true ∧ w.completePasses = 1 := by decide

/-- The marks, `STO-54` 2026-09-20: the record carries which steps have completed, so a crash after
step (3) does not run step (3) again. The mark stands, `api` keeps serving — the listener is not
closed a second time on a customer already served — and a repeated step (3), at a later instant,
leaves the generation where the first one put it, and the grace where the first one wrote it:
`STO-54`'s "the grace is written once per incident — `STO-56`'s `grace_ends_at`, in step (3)'s
mark transaction". -/
@[req "STO-54"]
theorem marked_step_does_not_repeat :
    let w := Restore.run Restore.current (bootRestore restoreTrace) (procedure ++ [.crash, .lock])
    let w' := Restore.step Restore.current w (.completeProcedure 200)
    w.procedureComplete = true ∧ (permits Restore.current w).serve = true ∧
    w.store.record = some { graceEndsAt := some 140, restoreInstant := 50 } ∧
    w'.store.credentialGen = w.store.credentialGen ∧ w'.store.record = w.store.record := by decide

/-- `ADR-0023`'s "a revoked token works again", refused: generation 0 is what the backup holds and
what the revocation inside Δ replaced. Nothing is served before step (3); after it, 0 is refused
and the re-issued 1 is served. -/
@[req "STO-54"]
theorem resurrected_token_refused :
    (Restore.run Restore.current (bootRestore restoreTrace)
      [.lock, .startupPass, .request 0, .completeProcedure stepThreeAt, .request 0,
       .request 1]).servedGens
      = [1] := by decide

/-- Without the bump the restored generation is live again and the revoked token is served. -/
@[req "STO-54"]
theorem resurrected_token_served_without_bump :
    (Restore.run { Restore.current with bumpOnRestore := false } (bootRestore restoreTrace)
      (procedure ++ [.request 0])).servedGens = [0] := by decide

/-- Two complete passes that do not list the machine record nothing — the first because it is
the first, the second because the window has not elapsed since the first — and the pass after
the window records it gone. -/
@[req "STO-54"]
theorem absence_on_second_pass_only :
    let w := Restore.run Restore.current (bootRestore restoreTrace)
      (procedure ++ [.sweep true false, .sweep true false, .windowElapses])
    w.store.machine.recordedGone = false ∧
    (Restore.step Restore.current w (.sweep true false)).store.machine.recordedGone = true := by
  decide

/-- Without the rule the first complete pass records the absence, on a window the restore
narrowed. -/
@[req "STO-54"]
theorem absence_on_first_pass_without_rule :
    (Restore.run { Restore.current with twoPassAbsence := false } (bootRestore restoreTrace)
      (procedure ++ [.sweep true false])).store.machine.recordedGone = true := by decide

/-- The parent waits: `running` after the pass, refused by the claim; `queued` once the operator
confirms, and still refused until step (3) completes; claimed after both. -/
@[req "OPS-15"]
theorem parent_waits_witness :
    let w := Restore.run Restore.current (bootRestore restoreTrace)
      [.lock, .startupPass, .claim ⟨1⟩, .confirmParents, .claim ⟨1⟩]
    let w' := Restore.run Restore.current w [.completeProcedure stepThreeAt, .claim ⟨1⟩]
    (Restore.run Restore.current (bootRestore restoreTrace)
      [.lock, .startupPass, .claim ⟨1⟩]).store.ops ⟨1⟩
      = { kind := .suspendTenant, status := .running, applied := false } ∧
    (w.store.ops ⟨1⟩).status = .queued ∧ w.parentResumedUnconfirmed = false ∧
    (w'.store.ops ⟨1⟩).status = .running ∧ w'.parentResumedUnconfirmed = false := by decide

/-- Without the freeze the pass returns the parent to `queued` under the restart exception and
the claim resumes a fan-out the operator may have reversed inside Δ. -/
@[req "OPS-15"]
theorem parent_resumed_without_freeze :
    (Restore.run { Restore.current with exceptionFrozen := false } (bootRestore restoreTrace)
      [.lock, .startupPass, .claim ⟨1⟩]).parentResumedUnconfirmed = true := by decide

/-- On a restart the exception fires — "on a restart it MUST NOT require an operator": the parent
is `queued` after the pass and claimed at once, and the `queued` create is claimed as the
unexecuted work it is. -/
@[req "OPS-15"]
theorem parent_resumes_on_restart :
    let w := Restore.run Restore.current (bootRestart restartTrace)
      [.lock, .startupPass, .claim ⟨1⟩, .claim ⟨0⟩]
    (w.store.ops ⟨1⟩).status = .running ∧ (w.store.ops ⟨0⟩).status = .running ∧
    w.secondOrder = false ∧ w.parentResumedUnconfirmed = false := by decide

/-- Pin the independent restore guards for fresh-work witnesses. -/
def restoredWorkParams : Restore.Params :=
  { quarantineOnRestore := true, exceptionFrozen := true, bumpOnRestore := true,
    twoPassAbsence := true, recordDecidesBoot := true, createExceptionOnRestart := true,
    passEveryStartup := true }

/-- Keep the startup-pass control isolated from the other `current` fields. -/
def startupPassGuards (p : Restore.Params) : Restore.Params :=
  { restoredWorkParams with passEveryStartup := p.passEveryStartup }

/-- A queued power row and two unused create ids beside the original restore rows. -/
def freshWorkTrace : RestoreTrace :=
  { restoreTrace with
    history := { initial := { liveStore with
      ops := fun j =>
        if j = ⟨3⟩ then { kind := .power, status := .queued, applied := false }
        else if j = ⟨4⟩ ∨ j = ⟨5⟩ then
          { kind := .createMachine, status := .succeeded, applied := false }
        else liveStore.ops j,
      unused := fun j => decide (j = ⟨4⟩ ∨ j = ⟨5⟩) }, steps := [] }, delta := 0 }

/-- Claim the power operation after step (2), then let the successor run its pass. -/
def postStepTwoPower : List Restore.Event :=
  [.lock, .startupPass, .claim ⟨3⟩, .crash, .lock, .startupPass]

/-- `OPS-15`, 2026-10-23: the successor sweeps the power claimed after step (2), while
preserving the procedure's mark. The other guards are pinned to isolate `passEveryStartup`. -/
@[req "OPS-15"]
theorem successor_sweeps_power :
    let w := Restore.run (startupPassGuards Restore.current) (bootRestore freshWorkTrace)
      postStepTwoPower
    (w.store.ops ⟨3⟩).status = .needsReconciliation ∧ w.stepTwoMarked = true ∧
      w.passDone = true := by decide

/-- Refutes `Provisiond.Restore.successor_sweeps_running` without `hp`: the power claimed after
step (2) stays running after the crash, lock and attempted startup pass. -/
@[req "OPS-15"]
theorem successor_strands_power_without_pass :
    let p := { restoredWorkParams with passEveryStartup := false }
    let w := Restore.run p (bootRestore freshWorkTrace) postStepTwoPower
    (w.store.ops ⟨3⟩).kind = .power ∧ (w.store.ops ⟨3⟩).status = .running ∧
      w.stepTwoMarked = true ∧ w.passDone = false := by decide

/-- Fresh creates admitted after step (3) are expressible. One is claimed and applied; one
stays queued. After a crash the pass reconciles the claimed create and power, preserves the
fresh queued create, and permits the queued delete. Step (2)'s mark survives. -/
@[req "OPS-15"]
theorem fresh_work_swept_after_restore :
    let w := Restore.run restoredWorkParams (bootRestore freshWorkTrace)
      (procedure ++ [.admit ⟨4⟩, .claim ⟨4⟩, .apply ⟨4⟩, .admit ⟨5⟩,
        .claim ⟨3⟩, .crash, .lock, .startupPass, .claim ⟨2⟩])
    (w.store.ops ⟨4⟩).status = .needsReconciliation ∧ (w.store.ops ⟨4⟩).applied = true ∧
    (w.store.ops ⟨3⟩).status = .needsReconciliation ∧ (w.store.ops ⟨5⟩).status = .queued ∧
    (w.store.ops ⟨2⟩).status = .running ∧ w.stepTwoMarked = true ∧ w.passDone = true ∧
    w.secondOrder = false := by decide

/-- An unused id is consumed once. A queued create cannot acquire an applied provider fact,
and admitting that same id again cannot return its running row to queued. -/
@[req "OPS-15"]
theorem fresh_admission_is_unused_and_unapplied :
    let w := Restore.run restoredWorkParams (bootRestore freshWorkTrace)
      (procedure ++ [.admit ⟨4⟩, .apply ⟨4⟩])
    let v := Restore.run restoredWorkParams w [.claim ⟨4⟩, .admit ⟨4⟩]
    (w.store.ops ⟨4⟩).status = .queued ∧ (w.store.ops ⟨4⟩).applied = false ∧
    w.store.unused ⟨4⟩ = false ∧ (v.store.ops ⟨4⟩).status = .running := by decide

/-- Once the exception's freeze lifts, a confirmed parent interrupted after step (3) returns
to queued on the successor's pass, and resumes with no second confirmation. Confirmation
after a crash reads the durable step (2) mark even before the successor runs its pass. -/
@[req "OPS-15"]
theorem confirmed_parent_resumes_after_crash :
    let w := Restore.run restoredWorkParams (bootRestore restoreTrace)
      (procedure ++ [.confirmParents, .claim ⟨1⟩, .crash, .lock, .startupPass])
    let v := Restore.run restoredWorkParams (bootRestore restoreTrace)
      [.lock, .startupPass, .crash, .confirmParents]
    (w.store.ops ⟨1⟩).status = .queued ∧ w.parentsConfirmed = true ∧
    ((Restore.step restoredWorkParams w (.claim ⟨1⟩)).store.ops ⟨1⟩).status = .running ∧
    v.stepTwoMarked = true ∧ v.passDone = false ∧ v.parentsConfirmed = true ∧
      (v.store.ops ⟨1⟩).status = .queued := by decide

/-- `F52` #3 (`STO-54`, `ADR-0023`, 2026-09-12): "an extension lost in Δ is not rebuilt". The
tenant extended to 100 inside the interval, the restored date is 0, the procedure writes the
unpaused end as `STO-56`'s `grace_ends_at`, "step (3)'s instant plus one re-derivation interval" — from
step (3)'s instant, not the restore's, which the record keeps beside it. `OPS-41` owns its
paused use after an outage; no run of this procedure writes the date back. -/
@[req "STO-54"]
theorem lost_extension_not_rebuilt :
    ∃ t : RestoreTrace, t.history.final.machine.runwayUntil = 100 ∧
      t.store.machine.runwayUntil = 0 ∧ t.now ≠ stepThreeAt ∧
      (Restore.run Restore.current (bootRestore t) procedure).store.record
        = some { graceEndsAt := some (stepThreeAt + t.interval), restoreInstant := t.now } ∧
      ∀ evs, (Restore.run Restore.current (bootRestore t) evs).store.machine.runwayUntil = 0 :=
  ⟨restoreTrace, by decide, by decide, by decide, by decide,
   fun _ => by rw [run_runwayUntil]; decide⟩

/-- The sentence this requirement and `ADR-0023` carried until 2026-09-12 — the grace as what
"stands between the restore and the destroyed disk" — needs the procedure to give the live date
back. No run of it does, on this trace. -/
@[req "STO-54"]
theorem grace_rebuilds_nothing :
    ¬ ∀ t : RestoreTrace, ∀ evs,
      (Restore.run Restore.current (bootRestore t) evs).store.machine.runwayUntil
        = t.history.final.machine.runwayUntil := by
  intro h
  have := h restoreTrace []
  rw [run_runwayUntil] at this
  exact absurd this (by decide)

/-- The procedure end to end: the goal-state delete re-runs, a complete pass that lists the
machine records nothing, the confirmed parent is claimed, the grace is written on the record,
and every component runs — at step (3)'s mark, which is where this clockless model lifts the
freeze (`Provisiond.Restore`'s docstring). This early lift is a model limitation: `STO-54` says
"the freeze lifts at `grace_ends_at`". The model refuses nothing vacuously. -/
theorem successful_restore_witness :
    let w := Restore.run Restore.current (bootRestore restoreTrace)
      (procedure ++ [.claim ⟨2⟩, .sweep true true, .confirmParents, .claim ⟨1⟩])
    (w.store.ops ⟨2⟩).status = .running ∧ (w.store.ops ⟨1⟩).status = .running ∧
    w.secondOrder = false ∧ w.parentResumedUnconfirmed = false ∧
    w.store.machine = { runwayUntil := 0, recordedGone := false } ∧
    w.store.record = some { graceEndsAt := some 140, restoreInstant := 50 } ∧
    (∀ c, (permits Restore.current w).run c = true) := by decide

end Restore

/-! ## The original claim gate and the paused grace

`ADR-0028`'s placement, composed across the two models: `Provisiond.Restore` writes the instant
at step (3), and `Provisiond.Fence` reads it at the claim. The instant the fence trace carries is
the one the restore run above wrote, so the arithmetic has one home. -/

section Grace
set_option maxRecDepth 4096
open Provisiond.Fence

/-- `STO-56`'s record as `Provisiond.Restore` leaves it after the procedure on `restoreTrace`:
step (3) marked at `stepThreeAt`, `grace_ends_at` one interval after that. -/
def graceRecord : Option RestoreRecord :=
  (Restore.run Restore.current (Restore.bootRestore restoreTrace) procedure).store.record.map
    (·.toRestoreRecord)

/-- The fence model at the restore instant, the record open and its instant null: a delete re-run
by step (2) already enqueued against a machine whose extension was lost in Δ — the stored date
past, the commitment rolled back to nothing — and the tenant's balance restored with it. -/
def restoredWorld : World :=
  enqueue { fenceWorld with now := 50, restore := some { graceEndsAt := none } } .exhausted

/-- The re-run delete claims at the restore instant, `50`, while the record's instant is null;
the clock reaches step (3)'s instant, `80`, and only then is the record it wrote installed; the
tenant extends inside the grace; the clock reaches `grace_ends_at`, `140`; the delete is
re-claimed. Under `current`, the first `fenceTxn`/`fenceWrite` pair is inert after the deferred
claim, and the `providerDelete`/`settle` pair before re-claim is inert without a fence or dispatch.
Those events let the withdrawn placement fence before the extension and destroy at the grace's
end, exhibiting `ADR-0028`'s "A machine already fenced when the grace begins ... refuses
`LDG-62`'s extension for the whole grace". -/
def graceTrace : List Fence.Event :=
  [.claim, .fenceTxn, .fenceWrite, .advance (stepThreeAt - restoredWorld.now),
   .restoreRecord graceRecord, .extend 100,
   .advance 60, .providerDelete true (some true), .settle,
   .claim, .fenceTxn, .fenceWrite, .providerDelete true (some true), .settle]

/-- `OPS-41`: "A claim made while a restore record is open and its `grace_ends_at` is null or in
the future defers, and writes no fence". Under `current` the claim at `50`, before step (3), defers
on the null instant; a claim at `80`, once step (3) has written the instant, defers to it —
`available_at = grace_ends_at = 140`; the extension at `80` lands because `destroy_committed` is
null; and the re-claim at `140`, the grace over, closes the episode `funded` with the machine
alive. Under the withdrawn placement the claim at `50` fences at once, the guard sits on the
provider call — a call at `80` is held inside the grace — the fence refuses the extension at
`80`, and the call at `140` destroys the machine: `ADR-0028`'s "A machine already fenced when
the grace begins ... refuses `LDG-62`'s extension for the whole grace". -/
@[req "OPS-41"]
theorem grace_at_claim_witness :
    let good := run Fence.current restoredWorld graceTrace
    let bad := run { Fence.current with graceAtClaim := false } restoredWorld graceTrace
    graceRecord = some { graceEndsAt := some 140 } ∧
    (run Fence.current restoredWorld (graceTrace.take 4)).now = stepThreeAt ∧
    (run Fence.current restoredWorld (graceTrace.take 6)).now < 140 ∧
    (run Fence.current restoredWorld (graceTrace.take 9)).now = 140 ∧
    (run Fence.current restoredWorld [.claim]).phase = .idle ∧
    (run Fence.current restoredWorld [.claim]).m.fence = none ∧
    (run Fence.current restoredWorld [.claim]).attempt.map (·.row.status) = some .queued ∧
    (run Fence.current restoredWorld [.claim]).attempt.map (·.row.claim.n) = some 1 ∧
    (run Fence.current restoredWorld [.claim]).attempt.map (·.row.availableAt) = some none ∧
    (run Fence.current restoredWorld
      [.claim, .advance (stepThreeAt - restoredWorld.now), .restoreRecord graceRecord,
       .claim]).attempt.map
      (·.row.availableAt) = some (some 140) ∧
    good.m.destroyed = false ∧ good.m.commitment = 100 ∧ good.balance = 900 ∧
    good.m.fence = none ∧
    good.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    (run { Fence.current with graceAtClaim := false } restoredWorld
      [.claim, .fenceTxn, .fenceWrite, .advance (stepThreeAt - restoredWorld.now),
       .restoreRecord graceRecord,
       .providerDelete true (some true)]).m.destroyed = false ∧
    bad.m.destroyed = true ∧ bad.m.commitment = 0 ∧ bad.balance = 1000 := by decide

/-- The original wall-clock protection still precedes the no-rate worker decision.
At the original end, a no-rate claim before the bound short-defers; past the bound it cancels.
The grace guard is fixed with the outage guards so each control has its own witness. -/
@[req "OPS-41"]
theorem wall_grace_precedes_outage_decision_witness :
    let p := { outageGuards Fence.current with graceAtClaim := true }
    let early := { freshOutageWorld with restore := some { graceEndsAt := some 50 } }
    let late := { freshOutageWorld with restore := some { graceEndsAt := some 140 } }
    let inGrace := run p early [.claim]
    let afterGrace := run p early [.claim, .advance 50, .claim, .fenceTxn, .fenceWrite]
    let pastDeadline := run p late [.advance 120, .claim, .fenceTxn, .fenceWrite]
    let atGraceEnd := run p late
      [.advance 120, .claim, .advance 20, .claim, .fenceTxn, .fenceWrite,
       .providerDelete true (some true), .settle]
    inGrace.phase = .idle ∧ inGrace.attempt.map (·.row.availableAt) = some (some 50) ∧
    afterGrace.phase = .idle ∧ afterGrace.m.fence = none ∧
    afterGrace.attempt.map (·.row.status) = some .queued ∧
    afterGrace.attempt.map (·.row.availableAt) = some none ∧
    pastDeadline.phase = .idle ∧ pastDeadline.m.fence = none ∧
    pastDeadline.attempt.map (·.row.availableAt) = some (some 140) ∧
    atGraceEnd.m.destroyed = true := by decide

/-- Pin unrelated guards at their current values: only the paused-measure control decides
this historical witness. The off trace still uses the same claim placement and worker order. -/
def pausedGraceGuards (p : Params) : Params := { p with
    recheckInsideFence   := true,
    fenceHolds           := .episodeId,
    fenceOnOpenEpisode   := true,
    abortPredicate       := .date,
    abortWritesDate      := true,
    extendWritesDate     := true,
    suspensionKey        := .currentState,
    outageWrite          := true,
    ownIdClause          := true,
    rateIsWindowMedian   := true,
    graceAtClaim         := true,
    pausedGraceInFence   := true,
    rederiveFirst        := true,
    retryGuard           := true,
    goneOrClosedFirst    := true,
    noRateWaits          := true,
    absentRecordProceeds := true,
    boundReachesAll      := true,
    sweepNeedsRate       := true,
    extendNeedsRate      := true }

/-- Step (3) at 80, end 140 from `graceRecord`; outage covers it until 200. The bound is later.
The subject has no outage record, so a subject's absorbed instant cannot supply this grace. -/
def pausedGraceWorld : World :=
  { restoredWorld with now := 80, restore := graceRecord, interval := 60, maxOutage := 1000 }

def pausedGraceReturn : List Fence.Event :=
  [.rateLost 80, .advance 120, .pass [] 80, .claim, .fenceTxn,
   .pass [1, 1, 1] 80, .claim, .fenceTxn, .providerDelete true (some true)]

/-- The pass event at 200 is the qualifying acceptance, even if the source was read earlier
(Q13, 2026-10-04). The historical defect: the first claim at that return destroys a machine whose
entire wall-clock grace was dark. Guarded, it short-defers without a fence, admits an extension,
and settles funded before 60 rate-present units accumulate. Removing only the pause reproduces
destruction. -/
@[req "OPS-41"]
theorem paused_funding_grace_witness :
    let p := pausedGraceGuards Fence.current
    let good := run p pausedGraceWorld pausedGraceReturn
    let bad := run { p with pauseFundingGrace := false } pausedGraceWorld pausedGraceReturn
    let saved := run p good [.extend 100, .advance 5, .claim, .fenceTxn, .settle]
    good.phase = .idle ∧ good.attempt.map (·.row.availableAt) = some none ∧
    good.m.fence = none ∧ good.m.destroyed = false ∧
    good.outageOpen = false ∧ good.rateHistory = [(80, 200)] ∧
    saved.m.commitment = 100 ∧ saved.m.destroyed = false ∧ saved.m.fence = none ∧
    saved.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } ∧
    bad.m.destroyed = true := by decide

/-- Independent checks pin the new guard too, so removing it refutes only its historical witness.
Partly spent grace survives two outages, the short delay is used while dark, and a resumed tenant
with historical suspension reasons keeps the funding grace. -/
@[req "OPS-41"]
theorem paused_grace_flapping_witness :
    let p := { pausedGraceGuards Fence.current with pauseFundingGrace := true }
    let first := run p pausedGraceWorld
      [.advance 20, .rateLost 100, .advance 100, .claim, .fenceTxn]
    let returned := run p first [.pass [1, 1, 1] 100, .claim, .fenceTxn]
    let second := run p returned
      [.advance 15, .rateLost 215, .advance 100, .claim, .fenceTxn, .rateRestored 1, .claim, .fenceTxn]
    let ended := run p second
      [.advance 25, .claim, .fenceTxn, .providerDelete true (some true), .settle]
    first.attempt.map (·.row.availableAt) = some none ∧ first.m.fence = none ∧
    returned.attempt.map (·.row.availableAt) = some none ∧
    Claim.rateTime returned.rateHistory 80 120 = 20 ∧
    second.attempt.map (·.row.availableAt) = some none ∧
    Claim.rateTime second.rateHistory 80 235 = 35 ∧ second.m.fence = none ∧
    Claim.rateTime second.rateHistory 80 260 = 60 ∧ ended.m.destroyed = true ∧
    (run p { returned with episode := returned.episode.map fun ep =>
      { ep with reasons := [.tenantSuspended, .exhausted] } } [.claim, .fenceTxn]).phase = .idle := by decide

/-- Neither a current suspension nor the no-rate bound waits for the paused portion. The
original wall end still protects a bound reached earlier; absent/null records keep their cases. -/
@[req "OPS-41"]
theorem paused_grace_exceptions_witness :
    let p := { pausedGraceGuards Fence.current with pauseFundingGrace := true }
    let dark := run p pausedGraceWorld [.rateLost 80, .advance 120]
    let bound := run p { dark with maxOutage := 100 }
      [.claim, .fenceTxn, .providerDelete true (some true)]
    let suspended := run p { dark with suspended := true }
      [.claim, .fenceTxn, .providerDelete true (some true)]
    let suspendedRate := run p { dark with suspended := true }
      [.rateRestored 1, .claim, .fenceTxn, .providerDelete true (some true)]
    let early := run p { pausedGraceWorld with maxOutage := 10 }
      [.rateLost 80, .advance 20, .claim, .fenceTxn]
    let ended := run p early [.advance 40, .claim, .fenceTxn, .providerDelete true (some true)]
    bound.m.destroyed = true ∧ suspended.m.destroyed = true ∧ suspendedRate.m.destroyed = true ∧
    early.m.fence = none ∧ early.attempt.map (·.row.availableAt) = some (some 140) ∧
    ended.m.destroyed = true ∧
    (claimStep p { dark with restore := none }).phase = .holding ⟨1⟩ ∧
    (claimStep p { dark with restore := some ⟨none⟩ }).phase = .idle := by decide

/-- The Manager's `pv-gip.35` probe: no rate at the claim, qualifying return before the fence
transaction, original end passed with zero rate-present time spent. -/
def pausedGraceRace : List Fence.Event :=
  [.rateLost 80, .advance 120, .claim, .pass [1, 1, 1] 80,
   .fenceTxn, .providerDelete true (some true)]

/-- Pin the measure guard while leaving only the placement guard variable. Keeping this helper
named also keeps the trace visible in the workflow's refuted-proposition diagnostic. -/
def pausedPlacementGuards (p : Params) : Params :=
  { pausedGraceGuards p with pauseFundingGrace := true, pausedGraceInFence := p.pausedGraceInFence }

/-- The 2026-10-03 placement guard's historical pair (`ADR-0029`). Reinstating `ad6e2d9`'s
claim-time check destroys the machine at 200 despite zero accumulated time. The transaction
placement short-defers with no fence or provider call and leaves the episode open. All other
guards are fixed, including the accumulated measure's guard. No queue-timing claim is made. -/
@[req "OPS-41"]
theorem paused_grace_placement_witness :
    let p := pausedPlacementGuards Fence.current
    let good := run p pausedGraceWorld pausedGraceRace
    let bad := run { p with pausedGraceInFence := false } pausedGraceWorld pausedGraceRace
    good.now = 200 ∧ good.rateHistory = [(80, 200)] ∧
    Claim.rateTime good.rateHistory 80 120 = 0 ∧
    good.restore = graceRecord ∧ good.m.destroyed = false ∧ good.m.fence = none ∧
    good.phase = .idle ∧ good.attempt.map (·.row.status) = some .queued ∧
    good.attempt.map (·.row.availableAt) = some none ∧
    good.episode = some { id := ⟨1⟩, state := .attempting, reasons := [.exhausted] } ∧
    bad.now = 200 ∧ bad.rateHistory = [(80, 200)] ∧ bad.m.destroyed = true := by decide

/-- The conditional-write branch must see returned history too. At the bound, a restoration
closes the subject record before the conditional write; re-derivation leaves the machine
unfunded but the common step-3 branch still short-defers. An inherited fence is untouched.
This is a transaction interleaving, not a claim about queue eligibility at the bound. -/
@[req "OPS-41"]
theorem paused_grace_conditional_return_witness :
    let p := { pausedGraceGuards Fence.current with pauseFundingGrace := true }
    let dark := run p { pausedGraceWorld with maxOutage := 100 }
      [.rateLost 80, .meterOpens, .advance 120, .claim]
    let returned := run p dark [.fenceTxn (some 1), .providerDelete true (some true)]
    let inherited := run p { dark with m := { dark.m with fence := some (.episode ⟨1⟩) } }
      [.fenceTxn (some 1), .providerDelete true (some true)]
    dark.outageOpen = true ∧ returned.outageOpen = false ∧
    returned.rateHistory = [(80, 200)] ∧ returned.m.destroyed = false ∧
    returned.m.fence = none ∧ returned.phase = .idle ∧
    returned.attempt.map (·.row.status) = some .queued ∧
    returned.attempt.map (·.row.availableAt) = some none ∧ returned.episode = dark.episode ∧
    inherited.m.fence = some (.episode ⟨1⟩) ∧ inherited.m.destroyed = false := by decide

/-- Leave only the funding-order guard variable for its independent control. -/
def fundingOrderGuards (p : Params) : Params :=
  { pausedGraceGuards p with pauseFundingGrace := true, rederiveFirst := p.rederiveFirst }

/-- A price cut rescues a machine before its paused interval is spent without growing the
commitment. Re-derivation precedes the paused check; settlement writes the date, clears even an
inherited fence and closes funded. With the order guard off the same price cut leaves the
attempt queued and the inherited fence set. Extension is exercised by `paused_funding_grace_witness`. -/
@[req "OPS-41"]
theorem funded_during_paused_grace_witness :
    let p := fundingOrderGuards Fence.current
    let initial := { pausedGraceWorld with
      rate := some 2, prot := 10, m := { pausedGraceWorld.m with commitment := 11, fence := some (.episode ⟨1⟩) } }
    let waiting := run p initial
      [.rateLost 80, .advance 120, .rateRestored 2, .claim, .fenceTxn]
    let funded := run p waiting [.advance 5, .pass [1, 1, 1] 80, .claim, .fenceTxn,
      .providerDelete true (some true), .settle]
    let premature := run { p with rederiveFirst := false } waiting
      [.advance 5, .pass [1, 1, 1] 80, .claim, .fenceTxn,
       .providerDelete true (some true), .settle]
    premature.phase = .idle ∧ premature.m.commitment = 11 ∧
    premature.m.fence = some (.episode ⟨1⟩) ∧ premature.m.destroyed = false ∧
    premature.attempt.map (·.row.status) = some .queued ∧
    premature.episode = waiting.episode ∧
    waiting.phase = .idle ∧ waiting.m.commitment = 11 ∧
    funded.m.commitment = 11 ∧ funded.m.runwayUntil = 206 ∧
    funded.m.fence = none ∧ funded.m.destroyed = false ∧
    Claim.rateTime funded.rateHistory 80 125 = 5 ∧
    funded.episode = some { id := ⟨1⟩, state := .closed .funded, reasons := [.exhausted] } := by decide

end Grace

/-! ## Reconciliation knowledge

One create, dispatched at 0 with its reply lost; `PRV-36`'s visibility window is 8 (the live
DigitalOcean measurement), `OPS-33`'s negative window 1000. Every witness pair here flips one
field of `Reconcile.current`, and each asserts the fields its own parameter decides, as the
fence's and the restore's do. The absence witnesses advance past both windows or neither, so that
`absenceWindow` decides one witness alone. The observed-maximum and failed-confirmation
pairs pin the other sweep guards with `sweepEvidenceGuards`. -/

section Reconcile
open Provisiond.Reconcile

def acct : ProviderAccount := ⟨1⟩
def mach : Candidate := { account := acct, externalId := ⟨7⟩ }

/-- The operation with its outcome unknown: nothing known, the commitment open. -/
def unknownWorld (live : Bool) : Reconcile.World :=
  { now := 0, dispatchedAt := 0, callWaitEndedAt := 0,
    windows := { declaredVisibility := 8, negative := 1000 }, live := live,
    knowledge := .unknown, commitment := .open, orderLanded := none, throttled := false,
    retriedIntoThrottle := false, meterStoppedAt := none }

/-- The machine record `OPS-32` sweeps: observed present at attach, its commitment running. -/
def attachedWorld (live : Bool) : Reconcile.World :=
  { unknownWorld live with knowledge := .observedPresent mach }

/-- A create accepted at its deadline, still hidden by the provider's listing lag. -/
def lateAcceptedWorld : Reconcile.World :=
  { attachedWorld true with now := 8, callWaitEndedAt := 7 }

/-- The amended visibility clock refuses absence while the late accepted create may be live. -/
@[req "PRV-36"]
theorem late_acceptance_waits_from_reply :
    let p := { Reconcile.current with pastWindowOnly := true, absenceWindow := .visibility }
    let w := Reconcile.run p lateAcceptedWorld
      [.sweep true false .notFound]
    w.knowledge = .observedPresent mach ∧ w.meterStoppedAt = none := by decide

/-- The former dispatch origin admits the same unsafe absence, while the negative window
remains anchored to dispatch in both traces. -/
@[req "PRV-36"]
theorem late_acceptance_dispatch_origin_unsafe :
    let p := { Reconcile.current with visibilityFromWaitEnd := false, pastWindowOnly := true, absenceWindow := .visibility }
    let w := Reconcile.run p lateAcceptedWorld [.sweep true false .notFound]
    w.knowledge = .authoritativeAbsence ∧ w.meterStoppedAt = some 8 ∧
    lateAcceptedWorld.negativeElapsed = false := by decide

/-- Pin the unrelated sweep guards so each CI row refutes its own witness only. -/
def sweepEvidenceGuards (p : Reconcile.Params) : Reconcile.Params := { p with
    completePassOnly := true, pastWindowOnly := true, rereadBeforeAbsence := true,
    absenceWindow := .visibility, visibilityFromWaitEnd := true }

/-- Declaration 8, supplied observed sample 20; the fixture's wait end is 0. -/
def observedWindowWorld : Reconcile.World :=
  { attachedWorld true with windows :=
      { declaredVisibility := 8, observedVisibility := [20], negative := 1000 } }

/-- `PRV-36`: "the effective window is `max(declared, max(observed))`". The complete unlisted
pass at wait-end + 10 cannot record absence; the live machine keeps its running meter. -/
@[req "OPS-32"]
theorem observed_maximum_refuses_absence :
    let p := { sweepEvidenceGuards Reconcile.current with successfulConfirmationOnly := true }
    let w := Reconcile.run p observedWindowWorld [.advance 10, .sweep true false .notFound]
    w.knowledge = .observedPresent mach ∧ w.commitment = .open ∧
    w.meterStoppedAt = none ∧ w.live = true := by decide

/-- Disabling only the observed maximum records a live machine absent at instant 10. -/
@[req "OPS-32"]
theorem declared_only_stops_live_meter :
    let p := { sweepEvidenceGuards Reconcile.current with
      successfulConfirmationOnly := true, visibilityUsesObserved := false }
    let w := Reconcile.run p observedWindowWorld [.advance 10, .sweep true false .notFound]
    w.knowledge = .authoritativeAbsence ∧ w.meterStoppedAt = some 10 ∧
    w.commitment = .closed ∧ w.live = true := by decide

/-- `OPS-32`: "a failed direct absence confirmation cannot record absence". Every other
guard is enabled; the complete unlisted pass is past the applicable visibility window. -/
@[req "OPS-32"]
theorem failed_confirmation_refuses_absence :
    let p := { sweepEvidenceGuards Reconcile.current with visibilityUsesObserved := true }
    let w := Reconcile.run p (attachedWorld true) [.advance 10, .sweep true false .failed]
    w.knowledge = .observedPresent mach ∧ w.commitment = .open ∧
    w.meterStoppedAt = none ∧ w.live = true := by decide

/-- Disabling only successful confirmation mistakes failure for absence, stopping a live meter. -/
@[req "OPS-32"]
theorem failed_confirmation_stops_live_meter :
    let p := { sweepEvidenceGuards Reconcile.current with
      visibilityUsesObserved := true, successfulConfirmationOnly := false }
    let w := Reconcile.run p (attachedWorld true) [.advance 10, .sweep true false .failed]
    w.knowledge = .authoritativeAbsence ∧ w.meterStoppedAt = some 10 ∧
    w.commitment = .closed ∧ w.live = true := by decide

/-- `OPS-33`'s positive witness: the negative window elapses, the commitment is released, and the
resource is still `unknown` — release is not absence. Then the sweep "MUST continue searching
for the correlator indefinitely afterwards": the match lands, the read finds the machine, and it
is attached with the commitment still closed (`OPS-36`). -/
@[req "OPS-33"]
theorem released_still_unknown :
    let w := Reconcile.run Reconcile.current (unknownWorld true) [.advance 1000, .release]
    let w' := Reconcile.run Reconcile.current w [.search [[mach]], .read .found]
    w.knowledge = .unknown ∧ w.commitment = .closed ∧
    w'.knowledge = .observedPresent mach ∧ w'.commitment = .closed := by decide

/-- Before the negative window the release is refused: a search that finds nothing is not yet a
release either. And past it, an attached machine's running commitment is not "a negative
search" and is not released. -/
@[req "OPS-33"]
theorem release_waits_for_negative_window :
    (Reconcile.run Reconcile.current (unknownWorld true)
      [.advance 999, .search [[]], .release]).commitment = .open ∧
    (Reconcile.run Reconcile.current (attachedWorld true)
      [.advance 2000, .release]).commitment = .open := by decide

/-- `ADR-0035`: an in-progress order remains positively matched after the negative-window
clock would otherwise expire. Removing only the exclusion releases its commitment. -/
@[req "OPS-33"]
theorem in_progress_order_witness :
    let w := { unknownWorld true with matchedOrderInProgress := true }
    let events : List Reconcile.Event := [.advance 2000, .release]
    (Reconcile.run Reconcile.current w events).commitment = .open ∧
    (Reconcile.run { Reconcile.current with negativeOnly := false } w events).commitment =
      .closed := by decide

/-- `OPS-27`'s 2026-09-05 sentence: the match on a gone Robot machine — "the listing outlives the
machine" — records that the order landed and observes nothing; the read is what attaches. -/
@[req "OPS-27"]
theorem match_is_not_observation :
    let w := Reconcile.run Reconcile.current (unknownWorld false) [.search [[mach], [mach]]]
    w.orderLanded = some mach ∧ w.knowledge = .unknown ∧
    (Reconcile.step Reconcile.current w (.read .found)).knowledge = .observedPresent mach := by
  decide

/-- Without it the match attaches: a machine the provider no longer has, "observed present" on
a listing alone. -/
@[req "OPS-27"]
theorem match_attaches_without_read :
    let w := Reconcile.run { Reconcile.current with readConfirmsMatch := false }
      (unknownWorld false) [.search [[mach], [mach]]]
    w.knowledge = .observedPresent mach ∧ w.live = false := by decide

/-- `OPS-27`'s union, keyed as `OPS-32` keys the machine, "by `(provider_account, external_id)`":
the same key on two channels is one candidate and a match, not a duplicate; the same
`external_id` in two accounts is two. -/
@[req "OPS-27"]
theorem duplicates_keyed_by_account_and_id :
    let other : Candidate := { account := ⟨2⟩, externalId := ⟨7⟩ }
    Reconcile.union [[mach], [mach]] = [mach] ∧
    (Reconcile.step Reconcile.current (unknownWorld true)
      (.search [[mach], [mach]])).knowledge.isDuplicate = false ∧
    (Reconcile.step Reconcile.current (unknownWorld true)
      (.search [[mach], [other, mach]])).knowledge = .multipleCandidates [mach, other] := by decide

/-- `OPS-32`'s positive witness, on a machine the provider terminated: a complete pass past both
windows does not list it, the reread answers `not_found`, and the same pass records the absence,
stops the meter at the observation instant and closes the commitment (`LDG-32`). -/
@[req "OPS-32"]
theorem absence_recorded_witness :
    let w := Reconcile.run Reconcile.current (attachedWorld false)
      [.advance 2000, .sweep true false .notFound]
    w.knowledge = .authoritativeAbsence ∧ w.meterStoppedAt = some 2000 ∧
    w.commitment = .closed := by decide

/-- `OPS-32`'s 2026-09-04 defect, refused: a machine created seconds before the sweep, whose
create the listing "had not yet caught up with", is unlisted and its reread inside the window
answers `not_found`. Nothing is recorded; the next pass has evidence. -/
@[req "OPS-32"]
theorem inside_window_records_nothing :
    let w := Reconcile.run Reconcile.current (attachedWorld true)
      [.advance 7, .sweep true false .notFound]
    w.knowledge = .observedPresent mach ∧ w.meterStoppedAt = none := by decide

/-- Without the window rule the same pass "was recorded gone: `LDG-74` stopped its meter". -/
@[req "OPS-32"]
theorem inside_window_stops_live_meter_without_rule :
    let w := Reconcile.run { Reconcile.current with pastWindowOnly := false } (attachedWorld true)
      [.advance 7, .sweep true false .notFound]
    w.knowledge = .authoritativeAbsence ∧ w.meterStoppedAt = some 7 ∧ w.live = true := by decide

/-- "Pagination is not a snapshot": a complete pass past the window that a live machine moved off
— the reread finds it — records nothing. -/
@[req "OPS-32"]
theorem unlisted_live_machine_reread :
    let w := Reconcile.run Reconcile.current (attachedWorld true)
      [.advance 2000, .sweep true false .found]
    w.knowledge = .observedPresent mach ∧ w.meterStoppedAt = none := by decide

/-- Without the reread the listing is the evidence, and "a running machine is recorded gone, its
meter stopped and its commitment released". -/
@[req "OPS-32"]
theorem unlisted_live_machine_stopped_without_reread :
    let w := Reconcile.run { Reconcile.current with rereadBeforeAbsence := false }
      (attachedWorld true) [.advance 2000, .sweep true false .found]
    w.knowledge = .authoritativeAbsence ∧ w.meterStoppedAt = some 2000 ∧ w.live = true := by
  decide

/-- "An interrupted pass MUST record nothing about absence": the pass yields to `rate_limited`
with the machine on an unread page, and the engine issues no reread into the throttle. -/
@[req "OPS-32"]
theorem interrupted_pass_witness :
    let w := Reconcile.run Reconcile.current (attachedWorld true)
      [.advance 2000, .sweep false false .found]
    w.knowledge = .observedPresent mach ∧ w.throttled = true ∧
    w.retriedIntoThrottle = false := by decide

/-- Without the completeness guard the subset is the account: every unlisted machine is a
candidate, and the engine rereads into the throttle that interrupted it — "retrying into it". -/
@[req "OPS-32"]
theorem interrupted_pass_rereads_into_throttle :
    (Reconcile.run { Reconcile.current with completePassOnly := false } (attachedWorld true)
      [.advance 2000, .sweep false false .found]).retriedIntoThrottle = true := by decide

/-- "It is `PRV-36`'s window and NOT `OPS-33`'s negative window": a machine "the provider
terminated in its first hours" is recorded gone on the first complete pass past the listing lag,
at 20. -/
@[req "OPS-32"]
theorem absence_on_visibility_window :
    (Reconcile.run Reconcile.current (attachedWorld false)
      [.advance 20, .sweep true false .notFound]).meterStoppedAt = some 20 := by decide

/-- Bound to the negative window instead, the same machine goes "on billing its customer for
that whole window": nothing at 20, the meter stopped at 1000. `pastWindowOnly` is pinned so that
this witness decides on `absenceWindow` alone. -/
@[req "OPS-32"]
theorem negative_window_bills_the_gone_machine :
    let p := { Reconcile.current with absenceWindow := .negative, pastWindowOnly := true }
    let w := Reconcile.run p (attachedWorld false) [.advance 20, .sweep true false .notFound]
    w.meterStoppedAt = none ∧
    (Reconcile.run p w [.advance 980, .sweep true false .notFound]).meterStoppedAt
      = some 1000 := by decide

end Reconcile

/-! ## Funding and the tenant lifecycle

One tenant's ledger in `Ledger.Balances` and its entries in `Ledger.Book`, then the lifecycle in
`Funding.World`: tenant 1 enrols and mints deposit 1; the activation minimum is 100,000; the
on-chain finality window is 6; machine 1 is the metered subject, billing tenant 1 in period 0
against 30 of commitment, recorded billable at 0, where its mark was seeded. Every witness pair
here flips one field of `Ledger.current` or
`Funding.current` and asserts only what its own parameter decides. The witnesses that are no
pair's half: `earlier_row_authorizes_unfunded_create` and `drift_identity_witness`, which pin
`appendReadsLatest` and exhibit a trace; `replay_credits_once`, where the key and the `payments`
row each refuse the replay; `expiry_ends_watching_not_binding`; `clamp_composed_witness`,
`zero_debit_advances_the_mark` and `clamped_debit_advances_the_mark`, which exhibit the meter under
`Funding.current`; `replay_writing_no_entry_escapes_the_key`, which pins every guard on a replay
off but the stated key; `reentry_seeds_the_mark_and_nothing_else`; `short_life_is_valid`,
`reentered_life_is_valid`, `unmarked_short_life_is_valid`, `unmarked_short_life_closes`,
and `unmarked_short_life_covered_before_release`. The attribution witness
settles one payment, so that `keyFrom := .deposit`
decides the two-rails witness alone. -/

section Funding
open Provisiond.Funding

/-- Balance 100, commitment 30 remaining: the computed debit of 100 exceeds the authority. -/
def seizureBalances : Ledger.Balances := { sum := 100, commitments := [some 30], deficiency := 0, snapshot := 0 }

def zeroBalances : Ledger.Balances := { sum := 0, commitments := [], deficiency := 0, snapshot := 0 }

/-- The released-slot trace, including a debit after its commitment closes. -/
def closedSlotTrace : List Ledger.Event :=
  [.topup 100, .openCommitment 30, .closeCommitment 0, .usageDebit 0 50]

/-- `LDG-31`'s "the commitment decrements to zero": the tenant is debited 30, 70 is the
operator's, and `available` is what it was. Debits naming closed or never-allocated slots
record the whole signed amount as deficiency and leave sum and slots unchanged. -/
@[req "LDG-31"]
theorem clamp_witness :
    Ledger.step Ledger.current seizureBalances (.usageDebit 0 100) =
      { sum := 70, commitments := [some 0], deficiency := 70, snapshot := 0 } ∧
    (Ledger.step Ledger.current seizureBalances (.usageDebit 0 100)).available =
      seizureBalances.available ∧
    (Ledger.run Ledger.current zeroBalances closedSlotTrace).sum = 100 ∧
    (Ledger.run Ledger.current zeroBalances closedSlotTrace).reserved = 0 ∧
    (Ledger.run Ledger.current zeroBalances closedSlotTrace).deficiency = 50 ∧
    (Ledger.run Ledger.current zeroBalances closedSlotTrace).commitments.isOpen 0 = false ∧
    Ledger.step Ledger.current seizureBalances (.usageDebit 9 50) =
      { seizureBalances with deficiency := 50 } ∧
    Ledger.step Ledger.current seizureBalances (.usageDebit 9 (-5)) =
      { seizureBalances with deficiency := -5 } ∧
    Ledger.step Ledger.current { seizureBalances with commitments := [none, some 30] }
      (.usageDebit 0 (-5)) =
      { seizureBalances with commitments := [none, some 30], deficiency := -5 } := by decide

/-- Without it the excess is taken from available balance — `LDG-31`: "It MUST NOT be" — the same
debit takes 100 from the tenant, and `available` falls by the 70 nobody authorized: "the automatic
seizure `ADR-0011` exists to forbid, arriving through the meter". -/
@[req "LDG-31"]
theorem seizure_without_clamp :
    (Ledger.step { Ledger.current with clampAtAuthority := false } seizureBalances
      (.usageDebit 0 100)).available = 0 := by decide

/-- `LDG-35`'s trace: a top-up of 100, an authorization read, and two commitments of 100 each
committing against it. -/
def skewTrace : List Ledger.Event := [.topup 100, .read, .openCommitment 100, .openCommitment 100]

/-- Serialized, the second open reads the balance the first one spent and is refused: one
commitment, `available` at zero. -/
@[req "LDG-35"]
theorem serialized_authorization_witness :
    (Ledger.run Ledger.current zeroBalances skewTrace).reserved = 100 ∧
    (Ledger.run Ledger.current zeroBalances skewTrace).available = 0 := by decide

/-- Without it both commit against the one read — "two transactions can each read the same
balance and each commit, leaving twice the balance reserved and one machine unfunded". -/
@[req "LDG-35"]
theorem write_skew_without_serialization :
    let b := Ledger.run { Ledger.current with serializedAuthorization := false } zeroBalances skewTrace
    b.reserved = 200 ∧ b.available = -100 := by decide

/-- Reach A (slot 0) = 30 and B (slot 1) = 40 through the actual open transition. -/
def twoCommitmentTrace : List Ledger.Event := [.topup 100, .openCommitment 30, .openCommitment 40]

/-- Read only the aggregate authorization guard; pin every unrelated guard. -/
def aggregateGuards (g : Ledger.Guards) : Ledger.Guards :=
  { nativeCostSplit := true, clampAtAuthority := true, serializedAuthorization := true,
    appendReadsLatest := true, allCommitmentsAuthorize := g.allCommitmentsAuthorize,
    closeOwnCommitment := true, clampOwnCommitment := true }

/-- Read only the own-close guard; pin every unrelated guard. -/
def ownCloseGuards (g : Ledger.Guards) : Ledger.Guards :=
  { nativeCostSplit := true, clampAtAuthority := true, serializedAuthorization := true,
    appendReadsLatest := true, allCommitmentsAuthorize := true,
    closeOwnCommitment := g.closeOwnCommitment, clampOwnCommitment := true }

/-- Read only the own-clamp guard, including pinning the authority clamp and serialization. -/
def ownClampGuards (g : Ledger.Guards) : Ledger.Guards :=
  { nativeCostSplit := true, clampAtAuthority := true, serializedAuthorization := true,
    appendReadsLatest := true, allCommitmentsAuthorize := true,
    closeOwnCommitment := true, clampOwnCommitment := g.clampOwnCommitment }

/-- `LDG-9`: "Σ(reserved amount of open commitments)". A third open of 40 is refused after
30 and 40 are already reserved against 100. -/
@[req "LDG-9"]
theorem aggregate_authorization_witness :
    let g := aggregateGuards Ledger.current
    let b := Ledger.run g zeroBalances twoCommitmentTrace
    let next := Ledger.step g b (.openCommitment 40)
    b.commitments.remaining 0 = 30 ∧ b.commitments.remaining 1 = 40 ∧
    next = b ∧ next.reserved = 70 ∧ next.available = 30 := by decide

/-- Without the aggregate guard the open subtracts only the first open slot's 30 and admits
40: total reservation 110, available −10. -/
@[req "LDG-9"]
theorem only_one_commitment_authorizes :
    let g := aggregateGuards { Ledger.current with allCommitmentsAuthorize := false }
    let b := Ledger.run g zeroBalances twoCommitmentTrace
    let next := Ledger.step g b (.openCommitment 40)
    next.commitments.remaining 2 = 40 ∧ next.reserved = 110 ∧ next.available = -10 := by decide

/-- `LDG-32`: "closed, and its remaining amount released in full". Closing A releases its 30
and preserves B's 40. -/
@[req "LDG-32"]
theorem own_close_witness :
    let g := ownCloseGuards Ledger.current
    let b := Ledger.run g zeroBalances twoCommitmentTrace
    let next := Ledger.step g b (.closeCommitment 0)
    b.commitments.remaining 0 = 30 ∧ b.commitments.remaining 1 = 40 ∧
    next.commitments.isOpen 0 = false ∧ next.commitments.isOpen 1 = true ∧
    next.commitments.remaining 1 = 40 ∧ next.reserved = 40 ∧ next.available = 60 := by decide

/-- Without the own-close guard, closing A closes every slot, releasing B's 40 too. -/
@[req "LDG-32"]
theorem close_releases_every_commitment :
    let g := ownCloseGuards { Ledger.current with closeOwnCommitment := false }
    let b := Ledger.run g zeroBalances twoCommitmentTrace
    let next := Ledger.step g b (.closeCommitment 0)
    next.commitments.isOpen 1 = false ∧ next.reserved = 0 ∧ next.available = 100 := by decide

/-- Pin both serialization rules and every ledger guard for the aggregate counterfactual. -/
def aggregateRefutationGuards : Ledger.Guards :=
  { nativeCostSplit := true, clampAtAuthority := true, serializedAuthorization := true,
    appendReadsLatest := true, allCommitmentsAuthorize := false,
    closeOwnCommitment := true, clampOwnCommitment := true }

/-- Refutes `Provisiond.Ledger.run_floors_single` without `ha : g.allCommitmentsAuthorize = true`.
The sole initial slot is nonnegative and funded; the trace opens more slots. -/
@[req "LDG-10"]
theorem aggregate_without_guard_refutes_run_floors_single :
    let g := aggregateRefutationGuards
    let b := Ledger.single 100 30 0 0
    let evs : List Ledger.Event := [.openCommitment 40, .openCommitment 40]
    g.clampAtAuthority = true ∧ g.serializedAuthorization = true ∧
    g.allCommitmentsAuthorize = false ∧ (∀ e ∈ evs, e.nonneg) ∧
    (0 ≤ b.available ∧ 0 ≤ b.reserved) ∧
    ¬ (0 ≤ (Ledger.run g b evs).available ∧ 0 ≤ (Ledger.run g b evs).reserved) := by
  dsimp only
  simp only [List.mem_cons, List.not_mem_nil, or_false, forall_eq_or_imp, forall_eq,
    Ledger.Event.nonneg]
  decide

/-- Refutes `Provisiond.Ledger.open_against_read_is_the_serialized_open` without
`hr : g.allCommitmentsAuthorize = true`, including its posting history and sum equality. -/
@[req "LDG-70"]
theorem aggregate_without_guard_refutes_open_against_read :
    let g := aggregateRefutationGuards
    let ps : List Ledger.Posting := [.append 100]
    let b : Ledger.Balances :=
      { sum := 100, commitments := [some 30, some 40], deficiency := 0, snapshot := 0 }
    g.appendReadsLatest = true ∧ g.serializedAuthorization = true ∧
    g.allCommitmentsAuthorize = false ∧ b.sum = (Ledger.Book.empty.run g ps).sum ∧
    Ledger.openAgainst (Ledger.Book.empty.run g ps).read b 40 ≠
      Ledger.step g b (.openCommitment 40) := by decide

/-- `LDG-31`: "the commitment decrements to zero". A debit of 50 on A posts 30 and records
20 deficiency; B retains its 40. Available cannot distinguish this pair and is not asserted. -/
@[req "LDG-31"]
theorem own_clamp_witness :
    let g := ownClampGuards Ledger.current
    let b := Ledger.run g zeroBalances twoCommitmentTrace
    let next := Ledger.step g b (.usageDebit 0 50)
    b.commitments.remaining 0 = 30 ∧ b.commitments.remaining 1 = 40 ∧
    next.commitments.remaining 0 = 0 ∧ next.commitments.remaining 1 = 40 ∧
    next.sum = 70 ∧ next.deficiency = 20 := by decide

/-- Without the own-clamp guard, the debit clamps against the total 70, posts 50, spends A's
30 then 20 of B, and records no deficiency. B retains 20, less than its own authority. -/
@[req "LDG-31"]
theorem debit_consumes_another_commitment :
    let g := ownClampGuards { Ledger.current with clampOwnCommitment := false }
    let b := Ledger.run g zeroBalances twoCommitmentTrace
    let next := Ledger.step g b (.usageDebit 0 50)
    next.commitments.remaining 0 = 0 ∧ next.commitments.remaining 1 = 20 ∧
    next.sum = 50 ∧ next.deficiency = 0 := by decide

/-- `LDG-70`'s trace: a top-up of 17, a transaction reading the latest row, and two debits of 10
and 7 appended after it. -/
def staleDebitTrace : List Ledger.Posting := [.append 17, .snapshot, .append (-10), .append (-7)]

/-- Under the rule each debit computes from the greatest row: the latest `balance_after` is 0, the
sum is 0, and a create of 10 is refused. After the first debit the read is 7, which the sum funds,
and a create of 7 is authorized: the model refuses nothing vacuously. -/
@[req "LDG-70"]
theorem append_reads_latest_witness :
    let k := Ledger.Book.empty.run Ledger.current staleDebitTrace
    let k' := Ledger.Book.empty.run Ledger.current (staleDebitTrace.take 3)
    k.read = 0 ∧ k.sum = 0 ∧ Ledger.openAgainst k.read zeroBalances 10 = zeroBalances ∧
    k'.read = 7 ∧ k'.sum = 7 ∧
    (Ledger.openAgainst k'.read { zeroBalances with sum := 7 } 7).reserved = 7 := by decide

/-- Without it both debits compute from the row the transaction read, the top-up's 17, and write
`balance_after` 7, then 10: the latest is 10 while the sum is 0, and a create of 10 is authorized
against a balance the sum does not fund — `LDG-9`'s `available`, taken from the sum, is −10, where
`LDG-10` says "`available` MUST NOT go negative". -/
@[req "LDG-70"]
theorem stale_predecessor_authorizes_unfunded_create :
    let k := Ledger.Book.empty.run { Ledger.current with appendReadsLatest := false } staleDebitTrace
    k.entries.map (·.balanceAfter) = [17, 7, 10] ∧ k.read = 10 ∧ k.sum = 0 ∧
    (Ledger.openAgainst k.read zeroBalances 10).available = -10 := by decide

/-- `LDG-70`'s read is "`balance_after` on the greatest `seq` for that tenant", not an earlier row:
after a top-up of 17 and a debit of 10 the greatest row says 7 and so does the sum, while the
earlier row says 17 — and a create of 10 authorized against it is one the sum does not fund,
`LDG-9`'s `available` from the sum at −3. Against the greatest row it is refused.
`appendReadsLatest` is pinned: what this refutes is a read of the wrong row, not a guard that could
be removed, so it is not one of `ci.yml`'s rows. -/
@[req "LDG-70"]
theorem earlier_row_authorizes_unfunded_create :
    let k := Ledger.Book.empty.run { Ledger.current with appendReadsLatest := true }
      [.append 17, .append (-10)]
    let b : Ledger.Balances := { zeroBalances with sum := k.sum }
    k.entries.map (·.balanceAfter) = [17, 7] ∧ k.read = 7 ∧ k.sum = 7 ∧
    (Ledger.openAgainst (Ledger.balanceOf k.entries.head?) b 10).available = -3 ∧
    Ledger.openAgainst k.read b 10 = b := by decide

/-- `Ledger.drift_identity` decided on three credits of 10, 7 and 3, each computed from the empty
history. The first reads no row where there is none; the second reads none where the greatest row
says 10; the third none where the greatest — the second's own — says 7. The read is 3, the sum 20,
and `read − sum` is the drifts' total, −17. -/
@[req "LDG-70"]
theorem drift_identity_witness :
    let p := { Ledger.current with appendReadsLatest := false }
    let ps : List Ledger.Posting := [.append 10, .append 7, .append 3]
    let k := Ledger.Book.empty.run p ps
    Ledger.Book.empty.drifts p ps = [0, -10, -7] ∧ k.read = 3 ∧ k.sum = 20 ∧
    k.read - k.sum =
      Ledger.Book.empty.read - Ledger.Book.empty.sum + (Ledger.Book.empty.drifts p ps).sum := by
  decide

def t1 : TenantId := ⟨1⟩
def t2 : TenantId := ⟨2⟩
def d1 : DepositId := ⟨1⟩

def fundWorld : Funding.World :=
  { now := 0, finality := 6, activationMin := 100000, tenants := [], retired := [], deposits := [],
    payments := [], entries := [], deficiencies := [], subject := .machine ⟨1⟩, period := 0,
    tenant := t1, remaining := 30, roundingCredit := 0, mark := some 0, periodStart := 0,
    charged := [] }

/-- The rail re-announcing one settlement: "a node replays invoice settlements on reconnect". -/
def replayTrace : List Funding.Event :=
  [.enrol t1, .mint d1 t1 100, .settle d1 ⟨11⟩ .lightning 60000, .settle d1 ⟨11⟩ .lightning 60000]

/-- `STO-31`: the replay is a no-op — one entry, one `payments` row, 60,000 credited. -/
@[req "STO-31"]
theorem replay_credits_once :
    let w := Funding.run Funding.current fundWorld replayTrace
    w.entries.length = 1 ∧ w.payments.length = 1 ∧ sumFor t1 w.entries = 60000 := by decide

/-- `Funding.current` with the `payments` row pinned off, named so that a refuted witness prints
its trace inside `ci.yml`'s window. -/
def recordOff : Funding.Params := { Funding.current with paymentRecordUnique := false }

/-- `LDG-8`'s key alone, the `payments` row pinned off: the replay is still a no-op. -/
@[req "LDG-8"]
theorem replay_credits_once_by_key :
    let w := Funding.run recordOff fundWorld replayTrace
    w.entries.length = 1 ∧ sumFor t1 w.entries = 60000 := by decide

/-- Keyed on the observation event instead — `LDG-8`'s "generated by the receiving code" — and with
no `payments` row to refuse the reference, "a redelivered payment notification credits twice
under two different keys": the replay mints 60,000. -/
@[req "LDG-8"]
theorem replay_credits_twice_from_observation :
    let w := Funding.run { Funding.current with keyFrom := .observation, paymentRecordUnique := false }
      fundWorld replayTrace
    w.entries.length = 2 ∧ sumFor t1 w.entries = 120000 := by decide

/-- `LDG-55`'s customer, "paying on-chain, waiting, losing patience, and paying over Lightning":
two payments, two references, one deposit. -/
def bothRailsTrace : List Funding.Event :=
  [.enrol t1, .mint d1 t1 100, .settle d1 ⟨21⟩ .lightning 60000, .settle d1 ⟨22⟩ .onchain 60000]

/-- `LDG-56`: "Paying a deposit twice credits twice" — and `LDG-52`: the two 60,000 payments
against the 100,000 minimum activate the tenant, where "the withdrawn per-payment reading left it
pending forever holding 120,000 non-refundable satoshis". -/
@[req "LDG-55"]
theorem second_rail_credited :
    let w := Funding.run Funding.current fundWorld bothRailsTrace
    w.entries.length = 2 ∧ sumFor t1 w.entries = 120000 ∧
    w.tenants = [{ id := t1, status := .active }] := by decide

/-- Keyed on the deposit instead — `STO-31`'s "never from the deposit, which may legitimately
produce two credits" — the second rail's payment is suppressed as a replay, and the customer's
second 60,000 is stranded — `LDG-55`: "which is `LDG-43`'s forbidden outcome reached through an
optimisation". -/
@[req "STO-31"]
theorem second_rail_suppressed_by_deposit_key :
    let w := Funding.run { Funding.current with keyFrom := .deposit } fundWorld bothRailsTrace
    w.entries.length = 1 ∧ sumFor t1 w.entries = 60000 ∧
    w.tenants = [{ id := t1, status := .pending }] := by decide

/-- The deposit expires at 100; at 100 the deposit's own watch would see a settlement, and then the
same payment is found late, by a read of the whole wallet or by the operator. -/
def expiryTrace : List Funding.Event :=
  [.enrol t1, .mint d1 t1 100, .advance 100, .settle d1 ⟨31⟩ .onchain 5000,
   .lateOnchain d1 ⟨31⟩ 5000]

/-- Expiry in its two senses: no work for the expired deposit credits it (`LDG-57`), and
the same payment noticed without that work is credited to the tenant the binding names (`LDG-51`). -/
@[req "LDG-51"]
theorem expiry_ends_watching_not_binding :
    (Funding.run Funding.current fundWorld (expiryTrace.take 4)).entries.length = 0 ∧
    (Funding.run Funding.current fundWorld expiryTrace).entries.map
        (fun e => (e.tenant, e.kind, e.sats, e.deposit)) =
      [(t1, .topup, 5000, some d1)] := by decide

/-- The deposit expires at 200 and its window runs to 206; at 150 the time-to-live reaps the
tenant and a payment settles. -/
def reapTrace : List Funding.Event :=
  [.enrol t1, .mint d1 t1 200, .advance 150, .reap t1, .settle d1 ⟨41⟩ .onchain 60000]

/-- `API-34`: the reap waits for the window, the tenant is live when the payment settles, and the
credit is attributed. -/
@[req "API-34"]
theorem reap_waits_for_window_witness :
    let w := Funding.run Funding.current fundWorld reapTrace
    w.live t1 = true ∧ w.entries.length = 1 ∧ (w.entries.all fun e => !w.unattributed e) = true := by
  decide

/-- Without the floor "a live, correctly-paid, still-watched deposit outlives the tenant it
belongs to — manufacturing `LDG-43`'s stranded payment out of configuration alone": the tenant
is gone, and the payment is recorded — never dropped — unattributed. -/
@[req "API-34"]
theorem stranded_payment_without_window :
    let w := Funding.run { Funding.current with reapWaitsForWindow := false } fundWorld reapTrace
    w.live t1 = false ∧ w.entries.length = 1 ∧ (w.entries.all fun e => w.unattributed e) = true := by
  decide

/-- One payment of 90,000 settles below the minimum; at 300, past the window, the tenant is
reaped; the customer enrols afresh as tenant 2 and the operator attributes the deposit. -/
def attributionTrace : List Funding.Event :=
  [.enrol t1, .mint d1 t1 200, .settle d1 ⟨51⟩ .lightning 90000, .advance 300, .reap t1,
   .enrol t2, .attribution d1 t2]

/-- `WIR-42`: one `correction` pair naming the credit moves 90,000 from the reaped tenant to the
named one and the float is unchanged; the target is persisted; a second call naming another live
tenant appends nothing ("a second call naming a different tenant is `409`, never a re-credit");
and a payment settling afterwards "is credited to that tenant directly as an ordinary `topup`"
(`LDG-43`), which — `WIR-42` — "counts toward `API-35`'s activation minimum like any other". -/
@[req "WIR-42"]
theorem attribution_witness :
    let w := Funding.run Funding.current fundWorld attributionTrace
    let w' := Funding.run Funding.current w
      [.enrol ⟨3⟩, .attribution d1 ⟨3⟩, .lateOnchain d1 ⟨53⟩ 20000]
    w.live t1 = false ∧ sumFor t1 w.entries = 0 ∧ sumFor t2 w.entries = 90000 ∧
    float w.entries = 90000 ∧ w.entries.length = 3 ∧
    (w.entries.drop 1).map (fun e => (e.kind, e.corrects)) =
      [(.correction, some ⟨0⟩), (.correction, some ⟨0⟩)] ∧
    w.deposits = [{ id := d1, tenant := t1, expiresAt := 200, attributedTo := some t2 }] ∧
    w'.entries.length = 4 ∧ (w'.entries.getLast?.map (·.kind)) = some .topup ∧
    sumFor t2 w'.entries = 110000 ∧
    w'.tenants = [{ id := t2, status := .active }, { id := ⟨3⟩, status := .pending }] := by decide

/-- `STO-46`'s row alone, the key pinned to the observation so it refuses nothing: the replay is
a no-op — and so is "a chain re-scan" that "re-reports confirmed outputs" after `WIR-42` moved the
first credit to another tenant, whose ledger holds no key for it: three entries, nothing
minted. -/
@[req "STO-46"]
theorem replay_refused_by_record :
    let p := { Funding.current with keyFrom := .observation }
    let w := Funding.run p fundWorld replayTrace
    let w' := Funding.run p fundWorld (attributionTrace ++ [.lateOnchain d1 ⟨51⟩ 90000])
    w.entries.length = 1 ∧ sumFor t1 w.entries = 60000 ∧
    w'.entries.length = 3 ∧ sumFor t2 w'.entries = 90000 ∧ float w'.entries = 90000 := by decide

/-- `WIR-42`'s 2026-09-05 defect: "Keyed on the bare payment identity, the negative entry collided
with the source tenant's own `topup`, which already holds that identity under the unique
`(tenant_id, idempotency_key)` — so the correction could not insert, on the only route an
orphaned balance has back". `keyFrom` is pinned so that this witness decides on the prefix
alone. -/
@[req "WIR-42"]
theorem attribution_collides_without_prefix :
    let w := Funding.run { Funding.current with correctionPrefix := false, keyFrom := .payment }
      fundWorld attributionTrace
    sumFor t1 w.entries = 90000 ∧ sumFor t2 w.entries = 0 ∧ w.entries.length = 1 ∧
    w.deposits = [{ id := d1, tenant := t1, expiresAt := 200, attributedTo := none }] := by decide

/-- `LDG-31` and `LDG-38` composed, on the 2026-09-02 input: a computed 100 against 30 remaining
posts an entry of 30, a `clamp_overflow` of 70 that absorbed no time, and leaves `r` at what the
recurrence says; the next computed 50 finds nothing left, posts no entry, and books 50 more —
never 120 — with `available` unchanged throughout. -/
@[req "LDG-31"]
theorem clamp_composed_witness :
    let w := Funding.post Funding.current fundWorld 0 10 10
    let w' := Funding.post Funding.current w 10 20 5
    w.entries.map (·.sats) = [-30] ∧ w.remaining = 0 ∧
    w.deficiencies = [{ clampedSats := 70, absorbedSeconds := 0 }] ∧ w.roundingCredit = 0 ∧
    w'.entries.map (·.sats) = [-30] ∧
    w'.deficiencies = [{ clampedSats := 70, absorbedSeconds := 0 },
                       { clampedSats := 50, absorbedSeconds := 0 }] ∧
    w'.available = fundWorld.available := by decide +kernel

/-- At 1/5 sat a second, the increment observed from 0 and closing at 7, an exact 7/5, and its
crash-replay: the same observation, the same end. -/
def incrementReplayTrace : List Funding.Event := [.post 0 7 (1/5), .post 0 7 (1/5)]

/-- `Funding.current` with the discard and the start rule pinned off, named as `recordOff` is:
what is left to refuse a replay is the key. -/
def keyAlone : Funding.Params :=
  { Funding.current with markDiscards := false, startsAtMark := false }

/-- `LDG-8`'s key alone, the discard and the start rule pinned off: the replay "derives the *same*
key", it inserts an entry and the first posting left one, so "the insert conflicts" and the replay
is refused whole — one entry of −2, 28 of the commitment left, `r` at 3/5. -/
@[req "LDG-8"]
theorem increment_replay_refused_by_key :
    let w := Funding.run keyAlone fundWorld incrementReplayTrace
    w.entries.map (·.sats) = [-2] ∧ w.remaining = 28 ∧ w.roundingCredit = 3/5 := by
  with_unfolding_all decide

/-- Keyed on the posting index instead, the discard and the start rule pinned off, the replay is
`LDG-8`'s second run
that "reads one more prior debit, derives the next index, and its insert succeeds": −2 and −1,
the commitment at 27 where one posting leaves 28, `r` at 1/5 where one posting leaves 3/5 —
"double-charging the tenant and double-decrementing the commitment". -/
@[req "LDG-8"]
theorem increment_replay_posts_twice_by_index :
    let w := Funding.run
      { Funding.current with usageKeyFrom := .postingIndex, markDiscards := false,
                             startsAtMark := false } fundWorld incrementReplayTrace
    w.entries.map (·.sats) = [-2, -1] ∧ w.remaining = 27 ∧ w.roundingCredit = 1/5 := by
  decide +kernel

/-- At 1/5 sat a second: an increment observed from 0 closes at 7 (7/5), one from 7 closes at 9
(2/5) and rounds to nothing, that one is replayed, and a re-meter after a restart re-observes 0 to
8 (8/5), time already charged, closing below the mark. -/
def remeterTrace : List Funding.Event :=
  [.post 0 7 (1/5), .post 7 9 (1/5), .post 7 9 (1/5), .post 0 8 (1/5)]

/-- `Funding.current` with the start rule pinned off: each increment starts where its observation
takes itself to have begun. Named as `recordOff` is. -/
def startOff : Funding.Params := { Funding.current with startsAtMark := false }

/-- `LDG-38`'s discard, under the stated key and with the start rule pinned off, since under it
neither increment has a second left to charge (`Funding.nothing_left_at_or_before_the_mark`): the
replay of the increment that rounded to nothing and the re-meter ending below the mark are both
discarded, and the world is the one the first two increments left — one entry of −2, 28 left, `r`
at 1/5. The first wrote no entry, so no key exists for its replay to conflict with; the second ends
at an instant no key names. -/
@[req "LDG-38"]
theorem mark_discards_what_the_key_admits :
    let w := Funding.run startOff fundWorld remeterTrace
    w = Funding.run startOff fundWorld (remeterTrace.take 2) ∧
    w.entries.map (·.sats) = [-2] ∧ w.remaining = 28 ∧ w.roundingCredit = 1/5 := by
  with_unfolding_all decide

/-- Without the discard and without the start rule, the same trace charges what the key cannot
see: the replay posts −1 and takes `r` to 4/5 — `LDG-38`: "a replay of an increment whose first
posting wrote no entry finds no key to conflict with" — the re-meter posts −1 more under a key
nothing held, and the commitment stands at 26 where the mark leaves 28. -/
@[req "LDG-38"]
theorem remeter_charged_without_the_mark :
    let p := { Funding.current with usageKeyFrom := .incrementEnd, markDiscards := false,
                                    startsAtMark := false }
    let w := Funding.run p fundWorld remeterTrace
    let k := Key.usage (.machine ⟨1⟩) 0 .usageDebit
    (Funding.run p fundWorld (remeterTrace.take 3)).roundingCredit = 4/5 ∧
    w.entries.map (fun e => (e.sats, e.key)) = [(-2, k 7), (-1, k 9), (-1, k 8)] ∧
    w.remaining = 26 := by decide +kernel

/-- `STO-45`'s zero-debit increment, the second of `remeterTrace`: 2/5 against `r` at 3/5 rounds
to nothing, writes no entry and no deficiency, and still advances `r` to 1/5 and the mark from 7
to 9 — "the rounding credit and the high-water mark advance either way". Its one entry carries the
key `usageKey` derives for the increment closing at 7, and the mark at 9 stands ahead of it:
`LDG-72`'s "a mark ahead of every entry is ordinary". -/
@[req "STO-45"]
theorem zero_debit_advances_the_mark :
    let w := Funding.run Funding.current fundWorld (remeterTrace.take 1)
    let w' := Funding.run Funding.current fundWorld (remeterTrace.take 2)
    w.roundingCredit = 3/5 ∧ w.mark = some 7 ∧
    w'.entries = w.entries ∧ w'.deficiencies = [] ∧ w'.roundingCredit = 1/5 ∧ w'.mark = some 9 ∧
    w'.entries.map (·.key) = [usageKey Funding.current fundWorld 7] := by decide +kernel

/-- `STO-45`'s clamped-to-nothing increment, the second of `clamp_composed_witness`: a computed 50
against nothing left writes no entry and still advances the mark from 10 to 20 — `LDG-72`'s record,
written "without a ledger entry but with any deficiency `STO-45` requires where the increment rounds
or clamps to nothing"; `clamp_composed_witness` asserts the deficiency it books. -/
@[req "STO-45"]
theorem clamped_debit_advances_the_mark :
    let w := Funding.post Funding.current fundWorld 0 10 10
    let w' := Funding.post Funding.current w 10 20 5
    w.mark = some 10 ∧ w'.entries = w.entries ∧ w'.mark = some 20 := by decide +kernel

/-- `LDG-8`: "where it inserts an entry and the first posting left one the insert conflicts".
The stated key alone, the discard and the start rule pinned off, on two exact replays of an
increment whose first posting wrote an entry. One second at 1/5 posts 1 and leaves `r` at 4/5, and
its replay, in `LDG-38`'s words, "rounds or clamps to nothing", "inserts no row and meets no
conflict": one entry, and `r` moved to 3/5. With one satoshi
of commitment left, `incrementReplayTrace`'s first posting is clamped to 1 and books 1, and its
replay clamps to nothing and books 1 more, `r` moved from 3/5 to 1/5. -/
@[req "LDG-38"]
theorem replay_writing_no_entry_escapes_the_key :
    let p := { Funding.current with usageKeyFrom := .incrementEnd, markDiscards := false,
                                    startsAtMark := false }
    let w := Funding.run p fundWorld [.post 0 1 (1/5), .post 0 1 (1/5)]
    let w' := Funding.run p { fundWorld with remaining := 1 } incrementReplayTrace
    (Funding.run p fundWorld [.post 0 1 (1/5)]).roundingCredit = 4/5 ∧
    w.entries.map (·.sats) = [-1] ∧ w.roundingCredit = 3/5 ∧ w.deficiencies = [] ∧
    w'.entries.map (·.sats) = [-1] ∧ w'.roundingCredit = 1/5 ∧
    w'.deficiencies.map (·.clampedSats) = [1, 1] := by decide +kernel

/-- At 1/5 sat a second: an increment closes at 7, and a re-meter after a restart re-observes 0 to
10, ending past the mark. -/
def overlapTrace : List Funding.Event := [.post 0 7 (1/5), .post 0 10 (1/5)]

/-- The subject with its mark at 600: 10:00, in minutes. -/
def markedAtTen : Funding.World := { fundWorld with mark := some 600 }

/-- `LDG-38`'s start rule: "A re-meter that overlaps the mark is therefore **clipped** to it". The
re-meter of `overlapTrace` is priced over 7 to 10 and nothing else — 3/5 against `r` at 3/5 posts no
entry — so the ten seconds cost the 2 they are worth; and with the mark at 10:00 a re-meter
observing 09:00 to 10:30 is priced over 10:00 to 10:30. -/
@[req "LDG-38"]
theorem remeter_clipped_to_the_mark :
    let w := Funding.run Funding.current fundWorld overlapTrace
    w.charged = [(0, 7), (7, 10)] ∧ w.entries.map (·.sats) = [-2] ∧ w.remaining = 28 ∧
    (Funding.post Funding.current markedAtTen 540 630 (1/5)).charged = [(600, 630)] := by
  with_unfolding_all decide

/-- Without the start rule the re-meter ends past the mark, so the discard admits it, and its key
is new: it is priced over 0 to 10 whole, seconds 0 to 7 a second time, −2 and −2 with 26 left; and
the re-meter observing 09:00 to 10:30 is priced over all of it. -/
@[req "LDG-38"]
theorem remeter_charged_twice_without_the_start_rule :
    let p := { Funding.current with usageKeyFrom := .incrementEnd, markDiscards := true,
                                    startsAtMark := false }
    let w := Funding.run p fundWorld overlapTrace
    w.charged = [(0, 7), (0, 10)] ∧ w.entries.map (·.sats) = [-2, -2] ∧ w.remaining = 26 ∧
    w.roundingCredit = 3/5 ∧ w.mark = some 10 ∧
    (Funding.post p markedAtTen 540 630 (1/5)).charged = [(540, 630)] := by decide +kernel

/-- A machine nothing has marked, in a period that opened at 60, on an offer whose
`billing_unit.seconds` is zero — `PRV-44`'s exact-elapsed-time offer, a unit of no length, under
which nothing is prepaid for time and a machine's first seed writes its mark at the seed instant
(`LDG-38`, `ADR-0033`). The witnesses that seed it and assert the mark or the first increment at
the seed instant run under that zero unit; the first seed under a unit of some seconds is
`unitWorld`'s below. -/
def seedWorld : Funding.World := { fundWorld with mark := none, periodStart := 60 }

/-- The subject is recorded billable at 30, before the period opened, and the first tick closes an
increment at 90, at 1/5 sat a second. -/
def seedTrace : List Funding.Event := [.billable 30, .post 60 90 (1/5)]

/-- `Funding.current` with the start rule pinned on, named as `recordOff` is. -/
def startOn : Funding.Params := { Funding.current with startsAtMark := true }

/-- `LDG-38`'s seed, the start rule pinned: "Every transition of a subject into billable MUST write
that subject's high-water mark at its seed instant", so the seed leaves the mark at 30 — a machine's
first seed, under `seedWorld`'s zero unit, which offsets it by nothing — and the first increment is
priced from 30: sixty seconds, the one entry of 12. (The split of those seconds at the period
boundary is `Provisiond.Period`'s.) -/
@[req "LDG-38"]
theorem seed_starts_the_first_increment :
    let w := Funding.run startOn seedWorld seedTrace
    (Funding.run startOn seedWorld (seedTrace.take 1)).mark = some 30 ∧
    w.charged = [(30, 90)] ∧ w.entries.map (·.sats) = [-12] ∧ w.roundingCredit = 0 := by
  with_unfolding_all decide

/-- Without the seed the subject has no mark at its first tick: `LDG-38`'s trap, "A start at the
metering period's first instant, for a subject not yet marked, forfeits every billable second before
that boundary and makes the tick's timing a pricing input". The increment is priced from 60, and
the thirty billable seconds before the boundary are never charged. Under `seedWorld`'s zero unit
the seed, had it been written, would have been at 30 and nothing prepaid. -/
@[req "LDG-38"]
theorem first_increment_from_the_period_start_without_the_seed :
    let p := { Funding.current with startsAtMark := true, seedOnBillable := false }
    let w := Funding.run p seedWorld seedTrace
    (Funding.run p seedWorld (seedTrace.take 1)).mark = none ∧
    w.charged = [(60, 90)] ∧ w.entries.map (·.sats) = [-6] := by decide +kernel

/-- `LDG-38`: the seed is written at "any later re-entry into a billable state", and "an existing
row's `r` is untouched". Exit at 100 closes the ten seconds left after `seedTrace`'s tick;
re-entry at 200 moves only the mark. All guards here are pinned for control isolation. The first
seed is `seedWorld`'s, under its zero unit; the re-entry is never offset whatever the unit. -/
@[req "LDG-38"]
theorem reentry_seeds_the_mark_and_nothing_else :
    let p := { Funding.current with startsAtMark := true, seedOnBillable := true,
                                    exitPosts := true, markDiscards := true, usageKeyFrom := .incrementEnd }
    let w := Funding.exitSubject p (Funding.run p seedWorld seedTrace) 100 (1/5)
    Funding.seed p w 200 = { w with mark := some 200 } ∧ w.mark = some 100 ∧
    w.charged = [(30, 90), (90, 100)] ∧ Funding.seed p w 50 = w := by decide +kernel

/-- Only the exit guard follows the current settings; each older control retains its own witness. -/
def exitGuards (p : Funding.Params) : Funding.Params :=
  { p with startsAtMark := true, seedOnBillable := true, markDiscards := true,
           usageKeyFrom := .incrementEnd }

/-- Four seconds at 1/5 sat per second, no intervening tick. -/
def shortLife (p : Funding.Params) : Funding.World :=
  Funding.exitSubject p (Funding.seed p fundWorld 10) 14 (1/5)

/-- A tick at 7, exit at 9, re-entry at 20, exit at 24. No commitment release at the temporary
exit: both completed billable spans consume the same still-open authority. -/
def reenteredLife (p : Funding.Params) : Funding.World :=
  let w := Funding.post p (Funding.seed p fundWorld 0) 0 7 (1/5)
  let w := Funding.exitSubject p w 9 (1/5)
  Funding.exitSubject p (Funding.seed p w 20) 24 (1/5)

/-- One diagnostic for the exit guard, with both required lifecycles. -/
def exitCases (p : Funding.Params) : Prop :=
  let p := exitGuards p
  let short := shortLife p
  let twice := reenteredLife p
  short.charged = [(10,14)] ∧ short.mark = some 14 ∧ short.entries.map (·.sats) = [-1] ∧
  short.remaining = 29 ∧ short.roundingCredit = 1/5 ∧
  twice.charged = [(0,7), (7,9), (20,24)] ∧ twice.mark = some 24 ∧
  twice.entries.map (·.sats) = [-2,-1] ∧ twice.remaining = 27 ∧ twice.roundingCredit = 2/5

instance (p : Funding.Params) : Decidable (exitCases p) := by
  unfold exitCases
  infer_instance

/-- `LDG-38`'s exit closes both a sub-interval life and each span around a nonbillable gap. -/
@[req "LDG-38"]
theorem exit_closes_each_tail : exitCases Funding.current := by
  with_unfolding_all decide

/-- Without the exit guard, the four-second subject posts nothing; re-entry irretrievably moves
past the first span's 7-to-9 tail, and the second span posts nothing either. -/
@[req "LDG-38"]
theorem exit_without_posting_loses_tails :
    let p := { exitGuards Funding.current with exitPosts := false }
    let short := shortLife p
    let twice := reenteredLife p
    short.charged = [] ∧ short.mark = some 10 ∧ short.entries = [] ∧ short.remaining = 30 ∧
    twice.charged = [(0,7)] ∧ twice.mark = some 20 ∧ twice.entries.map (·.sats) = [-2] ∧
    twice.remaining = 28 ∧ twice.roundingCredit = 3/5 := by decide +kernel

/-- The short life is admitted by the general trace relation, so its coverage is not predicated
on a hand-written interval partition. Validity itself does not assume that the guard is on. -/
@[req "LDG-38"]
theorem short_life_is_valid (p : Funding.Params) :
    Funding.LifecycleTrace p fundWorld 0 (shortLife p) 14 none [(10,14)] (some 14) := by
  exact .exit (.enter (.initial rfl) 10 (by decide)) 14 (1/5) (by decide) (by decide +kernel)

/-- The re-entry witness also inhabits the general trace, without a release between spans. -/
@[req "LDG-38"]
theorem reentered_life_is_valid (p : Funding.Params) :
    Funding.LifecycleTrace p fundWorld 0 (reenteredLife p) 24 none [(0,9),(20,24)] (some 24) := by
  exact .exit (.enter (.exit (.tick (.enter (.initial rfl) 0 (by decide)) 7 (1/5)
    (by decide) (by decide +kernel)) 9 (1/5) (by decide) (by decide +kernel))
    20 (by decide)) 24 (1/5) (by decide) (by decide +kernel)

/-- First entry of the unmarked subject, followed by exit with no intervening tick. -/
def unmarkedShortLife (p : Funding.Params) : Funding.World :=
  Funding.exitSubject p (Funding.seed p seedWorld 30) 34 (1/5)

/-- Validity starts with `mark = none` and uses the existing seed, without assuming coverage — a
machine's first seed under `seedWorld`'s zero unit, so at its instant, 30, and recording no unit. -/
@[req "LDG-38"]
theorem unmarked_short_life_is_valid (p : Funding.Params) :
    Funding.LifecycleTrace p seedWorld 0 (unmarkedShortLife p) 34 none [(30,34)] (some 34) := by
  exact .exit (.enter (.initial rfl) 30 (by decide)) 34 (1/5) (by decide) (by decide +kernel)

/-- Execute the first seed — a machine's, under `seedWorld`'s zero unit, so at its instant — and
close. All relevant guards are pinned: this additional witness is not a second target for any
guard-removal control. -/
@[req "LDG-38", req "LDG-32"]
theorem unmarked_short_life_closes :
    let p := { exitGuards Funding.current with exitPosts := true }
    let w := unmarkedShortLife p
    seedWorld.mark = none ∧ (Funding.seed p seedWorld 30).mark = some 30 ∧
    w.charged = [(30,34)] ∧ w.mark = some 34 ∧ w.entries.map (·.sats) = [-1] ∧
    w.remaining = 29 ∧ w.roundingCredit = 1/5 ∧ (Funding.release w).remaining = 0 := by
  decide +kernel

/-- Apply the general unmarked-world proofs to this executable trace: its first span is covered
without overlap, and the close precedes release. No partition is supplied as a premise.
`seedWorld`'s offer declares a zero unit, so the seed records none and the coverage is the plain
one. -/
@[req "LDG-38", req "LDG-32"]
theorem unmarked_short_life_covered_before_release :
    let p := { exitGuards Funding.current with exitPosts := true }
    let w := unmarkedShortLife p
    w.prepaid = none ∧
    (∀ t, Funding.Covered w.charged t ↔ Funding.Covered [(30,34)] t) ∧
    w.charged.Pairwise (fun a b => ∀ t, ¬ (Funding.Inside t a ∧ Funding.Inside t b)) ∧
    w.mark = some 34 ∧ (Funding.release w).mark = w.mark ∧
      (Funding.release w).charged = w.charged ∧ (Funding.release w).remaining = 0 := by
  let p := { exitGuards Funding.current with exitPosts := true }
  have hc : seedWorld.markCovers := by
    intro e he
    cases he
  have trace := unmarked_short_life_is_valid p
  have coverage := Funding.unmarked_lifecycle_coverage p rfl rfl rfl rfl rfl seedWorld 0
    rfl hc rfl rfl trace
  have release := Funding.unmarked_release_follows_close p rfl rfl rfl rfl rfl
    seedWorld 0 rfl hc rfl rfl trace
  have hp : (unmarkedShortLife p).prepaid = none := by decide +kernel
  have hnp : ∀ t, ¬ Funding.Prepaid (unmarkedShortLife p) t := by
    rintro t ⟨u, hu, -⟩; rw [hp] at hu; cases hu
  refine ⟨hp, fun t => ?_, coverage.2.2.2, ?_, release.2.1, release.2.2.1, release.2.2.2⟩
  · rw [coverage.1 t]; simp [hnp t]
  · rw [release.1, Funding.unitEnd_of_none _ hp]; rfl

/-! ### The prepaid first billing unit (`ADR-0033`, 2026-10-08)

`ADR-0033`: "the machine's first seed places its mark at the seed instant plus one unit", and the
meter starts where the unit ends; `LDG-38` carries eligibility: "A machine's first seed is eligible
for an offset only if its first unit was actually debited to the customer". The copied duration is
`machines.billing_unit_seconds`, `World.unitSeconds` here. The unit
here is sixty seconds. The actual debit is an assumed input to Funding, whose transitions omit
settlement; these witnesses check eligibility and metering, not the establishment of that fact. -/

/-- `seedWorld`'s unmarked machine with a copied 60-second unit and an assumed actual debit of 12. -/
def unitWorld : Funding.World := { seedWorld with unitSeconds := 60, firstUnitDebitSats := 12 }

/-- The machine is recorded billable at 30, so its unit runs to 90, and the meter ticks at 60,
inside it, at 1/5 sat a second. -/
def unitTrace : List Funding.Event := [.billable 30, .post 30 60 (1/5)]

/-- `Funding.current` with every other meter guard pinned, as `exitGuards` pins them, so that
`prepaidFirstUnit` alone decides the pair below. -/
def unitGuards (p : Funding.Params) : Funding.Params :=
  { exitGuards p with exitPosts := true, offsetRequiresDebit := true }

/-- The guard pinned on as well, for the lifecycle witnesses: they are not a second target for the
control that flips it. -/
def unitOn : Funding.Params := { unitGuards Funding.current with prepaidFirstUnit := true }

/-- Refused with the guard: the seed leaves the mark at 90 and records the unit as 30 to 90; the
tick inside the unit charges nothing and leaves the world — `r`, the entries, the deficiencies —
exactly as the seed left it; an exit inside the unit, at 80, moves nothing either, so the prepaid
debit stands; and the first increment past the unit is priced from the unit's end, 90 to 120 at
1/5, the one entry of 6. -/
@[req "LDG-38"]
theorem first_unit_is_prepaid :
    let p := unitGuards Funding.current
    let seeded := Funding.run p unitWorld (unitTrace.take 1)
    let w := Funding.run p unitWorld unitTrace
    seeded.mark = some 90 ∧ seeded.prepaid = some (30, 90) ∧ w = seeded ∧
    Funding.exitSubject p w 80 (1/5) = w ∧ w.roundingCredit = 0 ∧ w.entries = [] ∧
    (Funding.post p w 30 120 (1/5)).charged = [(90, 120)] ∧
    (Funding.post p w 30 120 (1/5)).entries.map (·.sats) = [-6] := by
  with_unfolding_all decide

/-- Admitted without it: the seed leaves the mark at 30 and records no unit, the tick charges 30 to
60 — six satoshis for seconds the prepaid unit already bought — and the exit at 80 charges 60 to 80
as well: the customer pays the unit and the seconds. -/
@[req "LDG-38"]
theorem unit_seconds_charged_without_the_offset :
    let p := { unitGuards Funding.current with prepaidFirstUnit := false }
    let w := Funding.run p unitWorld unitTrace
    let x := Funding.exitSubject p w 80 (1/5)
    (Funding.run p unitWorld (unitTrace.take 1)).mark = some 30 ∧ w.prepaid = none ∧
    w.charged = [(30, 60)] ∧ x.charged = [(30, 60), (60, 80)] ∧
    x.entries.map (·.sats) = [-6, -4] := by
  with_unfolding_all decide

/-- Pin every other guard, including the offset and runway start: only customer-debit eligibility
can change the late-attach witness. Acceptance settlement is outside Funding's transitions. -/
def debitGuards (p : Funding.Params) : Funding.Params :=
  { unitOn with offsetRequiresDebit := p.offsetRequiresDebit }

/-- Released create, then first attachment at 30; copied duration remains 60, actual debit is zero.
Release alone does not erase a paid debit: this trace starts with no such debit. -/
def unpaidLateSeed (p : Funding.Params) : Funding.World :=
  Funding.seed (debitGuards p)
    (Funding.release { unitWorld with firstUnitDebitSats := 0 }) 30

/-- The seed's output mark feeds both derivation and abort. Zero usable sats at a valid rate
cannot buy an unpaid unit; the re-derived date at 60 is now, so no funding abort. -/
@[req "LDG-38", req "LDG-33", req "OPS-41"]
theorem unpaid_late_attach_cannot_abort :
    let seeded := unpaidLateSeed Funding.current
    let rp : Runway.Params := { startAtMark := true }
    seeded.mark = some 30 ∧ seeded.prepaid = none ∧
    Runway.runwayUntil rp 60 seeded.mark seeded.remaining.toNat 0 1 = 60 ∧
    Runway.abortDate rp 60 seeded.mark seeded.remaining.toNat 0 1 = false := by
  with_unfolding_all decide

/-- Remove only eligibility: the identical released, unpaid trace now admits a funding abort. -/
@[req "LDG-38", req "LDG-33", req "OPS-41"]
theorem unpaid_late_attach_aborts_without_debit_guard :
    let seeded := unpaidLateSeed { Funding.current with offsetRequiresDebit := false }
    let rp : Runway.Params := { startAtMark := true }
    seeded.mark = some 90 ∧ seeded.prepaid = some (30, 90) ∧
    Runway.runwayUntil rp 60 seeded.mark seeded.remaining.toNat 0 1 = 90 ∧
    Runway.abortDate rp 60 seeded.mark seeded.remaining.toNat 0 1 = true := by
  with_unfolding_all decide

/-- Successful paid execution of the same seed-to-abort composition: a real debit protects the
unit even with zero remaining authority. Guard pinned on to isolate the negative control above. -/
@[req "LDG-38", req "LDG-33", req "OPS-41"]
theorem paid_late_seed_protects_unit :
    let seeded := Funding.seed unitOn (Funding.release unitWorld) 30
    let rp : Runway.Params := { startAtMark := true }
    seeded.mark = some 90 ∧
    Runway.runwayUntil rp 60 seeded.mark seeded.remaining.toNat 0 1 = 90 ∧
    Runway.abortDate rp 60 seeded.mark seeded.remaining.toNat 0 1 = true := by
  with_unfolding_all decide

/-- A zero first_unit at positive declared seconds supplies no debit; the ordinary seed meters
from 30 if a later rate is positive. A paid money floor with zero duration still adds no time. -/
@[req "LDG-38"]
theorem zero_first_unit_has_no_offset :
    let zeroPrice := { unitWorld with firstUnitDebitSats := 0 }
    let seeded := Funding.seed unitOn zeroPrice 30
    seeded.mark = some 30 ∧ seeded.prepaid = none ∧
    (Funding.post unitOn seeded 30 60 (1/5)).charged = [(30, 60)] ∧
    (Funding.seed unitOn { unitWorld with unitSeconds := 0 } 30).mark = some 30 := by
  with_unfolding_all decide

/-- A whole lifecycle under the rule: the first seed at 30, a tick at 60 inside the unit, a tick at
120 past it, exit at 150. -/
def unitLife (p : Funding.Params) : Funding.World :=
  Funding.exitSubject p (Funding.run p unitWorld [.billable 30, .post 30 60 (1/5),
    .post 60 120 (1/5)]) 150 (1/5)

/-- The lifecycle is admitted by the general trace relation, with its one completed span 30 to 150. -/
@[req "LDG-38"]
theorem unit_life_is_valid (p : Funding.Params) :
    Funding.LifecycleTrace p unitWorld 0 (unitLife p) 150 none [(30, 150)] (some 150) := by
  exact .exit (.tick (.tick (.enter (.initial rfl) 30 (by decide)) 60 (1/5) (by decide)
    (by decide +kernel)) 120 (1/5) (by decide) (by decide +kernel)) 150 (1/5) (by decide)
    (by decide +kernel)

/-- The successful execution, computed: the unit recorded as 30 to 90, two metered increments — 90
to 120 and 120 to 150 — of six satoshis each, `r` at 0, the mark at 150, 18 of the 30 committed
left, and release leaving the meter where the exit put it. -/
@[req "LDG-38", req "LDG-32"]
theorem first_unit_lifecycle_witness :
    let w := unitLife unitOn
    w.prepaid = some (30, 90) ∧ w.charged = [(90, 120), (120, 150)] ∧
    w.entries.map (·.sats) = [-6, -6] ∧ w.roundingCredit = 0 ∧ w.mark = some 150 ∧
    w.remaining = 18 ∧ w.deficiencies = [] ∧ (Funding.release w).remaining = 0 := by
  with_unfolding_all decide

/-- The same lifecycle under the general theorems: every second of the span 30 to 150 is priced
once — inside the unit by the prepaid unit, after it by exactly one charged interval — no second
by both, and the mark at release is the boundary. -/
@[req "LDG-38", req "LDG-32"]
theorem first_unit_lifecycle_covered :
    let p := unitOn
    let w := unitLife p
    (∀ t, Funding.Covered w.charged t ↔ Funding.Covered [(30, 150)] t ∧ ¬ Funding.Prepaid w t) ∧
    (∀ t, Funding.Covered [(30, 150)] t → Funding.Covered w.charged t ∨ Funding.Prepaid w t) ∧
    (∀ t, Funding.Prepaid w t → ¬ Funding.Covered w.charged t) ∧
    w.charged.Pairwise (fun a b => ∀ t, ¬ (Funding.Inside t a ∧ Funding.Inside t b)) ∧
    w.mark = some (max 150 w.unitEnd) := by
  let p := unitOn
  have hc : unitWorld.markCovers := by
    intro e he
    cases he
  have trace := unit_life_is_valid p
  have coverage := Funding.unmarked_lifecycle_coverage p rfl rfl rfl rfl rfl unitWorld 0
    rfl hc rfl rfl trace
  have release := Funding.unmarked_release_follows_close p rfl rfl rfl rfl rfl
    unitWorld 0 rfl hc rfl rfl trace
  exact ⟨coverage.1, coverage.2.1, coverage.2.2.1, coverage.2.2.2, release.1⟩

/-- Pin the posting guards so release order alone determines this witness. -/
def releaseOrderGuards (p : Funding.Params) : Funding.Params :=
  { exitGuards p with exitPosts := true }

/-- Four seconds at 1/5 sat/s against 30 sats of authority, followed by release. -/
def releaseOrderTail (p : Funding.Params) : Funding.World :=
  let p := releaseOrderGuards p
  Funding.exitAndRelease p (Funding.seed p fundWorld 10) 14 (1/5)

/-- The closing post consumes one satoshi before release; it generates no clamp deficiency. -/
@[req "LDG-38", req "LDG-32", req "LDG-31"]
theorem close_before_release_witness :
    let w := releaseOrderTail Funding.current
    w.entries.map (·.sats) = [-1] ∧ w.deficiencies = [] ∧ w.remaining = 0 ∧
    w.mark = some 14 ∧ w.roundingCredit = 1/5 ∧ w.charged = [(10,14)] := by
  with_unfolding_all decide

/-- Flip only release ordering: the same nonzero tail now posts after authority was released,
so the existing clamp emits `clamp_overflow` and no tenant debit, while closing the meter. -/
@[req "LDG-38", req "LDG-32", req "LDG-31", req "STO-37"]
theorem release_before_close_loses_debit :
    let w := releaseOrderTail { Funding.current with closeBeforeRelease := false }
    w.entries = [] ∧ w.deficiencies = [{ clampedSats := 1, absorbedSeconds := 0 }] ∧
    w.remaining = 0 ∧ w.mark = some 14 ∧ w.roundingCredit = 1/5 ∧
    w.charged = [(10,14)] := by decide +kernel

end Funding

/-! ## The runway derivation's start

`LDG-33`: `runway_until = max(now, mark) + floor(usable_sats / current_customer_rate)`, with the
mark the machine subject's latest (`ADR-0033`, 2026-10-08). -/

/-- A machine a hundred seconds into an hour's prepaid unit — seeded at 0 on a 3600-second unit, so
its mark is 3600 — with 20 usable satoshis at 2 a second: ten seconds of runway. -/
def insideTheUnitDate (p : Runway.Params) : Nat := Runway.runwayUntil p 100 (some 3600) 20 0 2

/-- With the start at the mark the date is 3610, the unit's end plus the ten seconds. A machine
past its unit, its mark a closed increment end at 50, counts from now, 110; so does one with no mark
yet. And the same machine with nothing left to spend — the twenty satoshis protected — is still
inside its hour: its date is 3600, and `OPS-41` aborts the cancellation rather than deleting a
machine whose prepaid unit runs. -/
@[req "LDG-33", req "OPS-41"]
theorem runway_counts_from_the_unit_end :
    insideTheUnitDate Runway.current = 3610 ∧
    Runway.runwayUntil Runway.current 100 (some 50) 20 0 2 = 110 ∧
    Runway.runwayUntil Runway.current 100 none 20 0 2 = 110 ∧
    Runway.abortDate Runway.current 100 (some 3600) 20 20 2 = true := by decide

/-- Without it the same machine's date is 110: 3500 seconds early, the whole of the unit that has
not elapsed — `ADR-0033`'s "every machine routes up to one unit early". At 120, past that date,
`LDG-16`'s sweep has the machine routed on the flipped derivation's stored date while the customer's
prepaid hour runs, and not routed on the rule's, whose date is 3610 — the rule pinned on here, so
that the control flipping `Runway.current` refutes `runway_counts_from_the_unit_end` alone. -/
@[req "LDG-33", req "LDG-16"]
theorem runway_early_without_the_start_witness :
    let flipped := { Runway.current with startAtMark := false }
    let withRule := { Runway.current with startAtMark := true }
    insideTheUnitDate flipped = 110 ∧
    Runway.routed flipped 100 120 (some 3600) 20 0 2 ∧
    ¬ Runway.routed withRule 100 120 (some 3600) 20 0 2 := by
  refine ⟨by decide, ?_, ?_⟩ <;> unfold Runway.routed <;> decide

/-! ## The billing period

`Provisiond.Period` on the deployment's boundaries at 10 and 20: period 0 ends at 10, period 1
runs from 10 to 20, and period 2 opens at 20. Every increment is metered at 2/5 sat a second.
`earlySubject` was created at 0, so its anniversary is the deployment's own boundaries, and
`lateSubject` at 15, inside period 1. Each guarded witness takes its own field from
`Period.current` and pins every other field, so that it decides on its own field alone; its twin
pins every field and evaluates the trap. The twins are no `ci.yml` row's witness, since no row's
flip reaches a witness that pins every field: `credit_carried_across_the_boundary`,
`straddle_filed_whole_under_its_closing_month` and `anniversary_moves_the_boundary`. -/

section Period
open Provisiond.Period

def deployment : List Nat := [10, 20]
def earlySubject : Subject := { id := 1, createdAt := 0 }
def lateSubject : Subject := { id := 2, createdAt := 15 }

/-- 2/5 in the second before the boundary at 10, and 2/5 in the second after it. -/
def twoPeriodTrace : List Increment :=
  [{ startsAt := 9, closesAt := 10, rate := 2/5 }, { startsAt := 10, closesAt := 11, rate := 2/5 }]

/-- `LDG-38`'s reset, the split and the deployment's boundaries pinned: the new period's
"`meter_totals` row starts with `r = 0`", so each period posts 1 — in period 0 closing at 10, and
in period 1 closing at 11. -/
@[req "LDG-38"]
theorem boundary_resets_the_credit :
    let p := { Period.current with splitAtBoundary := true, deploymentWide := true }
    let fs := file p deployment earlySubject twoPeriodTrace
    posted p fs 0 = [(10, 1)] ∧ posted p fs 1 = [(11, 1)] := by
  with_unfolding_all decide

/-- Carrying the credit across instead, the 3/5 period 0 left pays for period 1's 2/5, which posts
0: `LDG-38`'s "1 then 0 carrying `r`", on the composed model. -/
@[req "LDG-38"]
theorem credit_carried_across_the_boundary :
    let p : Period.Params :=
      { resetAtBoundary := false, splitAtBoundary := true, deploymentWide := true }
    let fs := file p deployment earlySubject twoPeriodTrace
    posted p fs 0 = [(10, 1)] ∧ posted p fs 1 = [(11, 0)] := by
  decide +kernel

/-- 2/5 at 5, then one increment from 8 to 11 across the boundary at 10. -/
def straddleTrace : List Increment :=
  [{ startsAt := 5, closesAt := 6, rate := 2/5 }, { startsAt := 8, closesAt := 11, rate := 2/5 }]

/-- `LDG-38`'s split, the reset and the deployment's boundaries pinned: "An increment also closes
at every period boundary", so the increment from 8 to 11 posts a piece in each period. Period 0's
closes at 10 and posts `ceil(4/5 − 3/5) = 1` against the credit the increment at 5 left; period 1's
closes at 11 and posts 1 from `r = 0`. The period sums are 2 and 1 satoshis. -/
@[req "LDG-38"]
theorem straddle_split_at_the_boundary :
    let p := { Period.current with resetAtBoundary := true, deploymentWide := true }
    let fs := file p deployment earlySubject straddleTrace
    posted p fs 0 = [(6, 1), (10, 1)] ∧ posted p fs 1 = [(11, 1)] ∧
    (postings p fs 0).sum = 2 ∧ (postings p fs 1).sum = 1 := by
  with_unfolding_all decide

/-- Filed whole under its closing month instead, the increment from 8 to 11 posts `ceil(6/5) = 2`
in period 1 and nothing in period 0. The period sums are 1 and 2 satoshis: the total stays 3, but
one satoshi moves from period 0 to period 1 compared with the split. -/
@[req "LDG-38"]
theorem straddle_filed_whole_under_its_closing_month :
    let p : Period.Params :=
      { resetAtBoundary := true, splitAtBoundary := false, deploymentWide := true }
    let fs := file p deployment earlySubject straddleTrace
    posted p fs 0 = [(6, 1)] ∧ posted p fs 1 = [(11, 2)] ∧
    (postings p fs 0).sum = 1 ∧ (postings p fs 1).sum = 2 := by
  decide +kernel

/-- One increment from 19 to 21, across the deployment's boundary at 20. -/
def lateSubjectTrace : List Increment := [{ startsAt := 19, closesAt := 21, rate := 2/5 }]

/-- `LDG-68`'s one boundary, the reset and the split pinned: "Every tenant, every machine and every
attachment share it", so the subject created at 15 files the increment exactly as the subject
created at 0 does — split at 20, the piece to 20 under period 1 and the piece from 20 under
period 2. -/
@[req "LDG-68"]
theorem late_subject_shares_the_boundary :
    let p := { Period.current with resetAtBoundary := true, splitAtBoundary := true }
    file p deployment lateSubject lateSubjectTrace =
      file p deployment earlySubject lateSubjectTrace ∧
    file p deployment lateSubject lateSubjectTrace =
      [(1, { startsAt := 19, closesAt := 20, rate := 2/5 }),
       (2, { startsAt := 20, closesAt := 21, rate := 2/5 })] := by
  with_unfolding_all decide

/-- Under the anniversary instead, the subject created at 15 has boundaries at 25 and 35, and the
increment is filed whole under its own first period, while the subject created at 0 still splits
it at 20. -/
@[req "LDG-68"]
theorem anniversary_moves_the_boundary :
    let p : Period.Params :=
      { resetAtBoundary := true, splitAtBoundary := true, deploymentWide := false }
    schedule p deployment lateSubject = [25, 35] ∧
    file p deployment lateSubject lateSubjectTrace =
      [(0, { startsAt := 19, closesAt := 21, rate := 2/5 })] ∧
    file p deployment earlySubject lateSubjectTrace =
      [(1, { startsAt := 19, closesAt := 20, rate := 2/5 }),
       (2, { startsAt := 20, closesAt := 21, rate := 2/5 })] := by
  decide +kernel

end Period

/-! ## Recording a stop -/

/-- A create stopped before step 9 (`beforeStep9`; the model does not represent step 8): full
release is abstracted to the transaction's posting of 100. With recording removed, the running
row and ledger are untouched. -/
@[req "OPS-21"]
theorem stop_recorded_witness :
    let s : Store := ⟨⟨.running, ⟨1⟩, 0, 0, none⟩, 0⟩
    let r := StopRecord.record ⟨true, true, true, true, true⟩ .createMachine
      ⟨.conflict, true, .unrecorded, false, false, true, false⟩ ⟨false, true⟩ ⟨1⟩ 7 [100]
    let out := StopRecord.trace { StopRecord.current with shieldRecord := true, boundRecord := true }
      ⟨true, true⟩ s r 1 1 [.store (.committed true) false]
    out.recorded = true ∧ out.store.row.status = .failed ∧ out.store.ledger = 100 ∧
    StopRecord.trace ⟨false, true, true⟩ ⟨true, true⟩ s r 1 1 [.store (.committed true) false] =
      ⟨s, false, 0⟩ := by decide

/-- Redelivery of the originating stop reaches the first try. Shielding lets it commit;
without shielding it exits without touching the running row. -/
@[req "OPS-21"]
theorem stop_shielded_witness :
    let s : Store := ⟨⟨.running, ⟨1⟩, 0, 0, none⟩, 0⟩
    let r := StopRecord.record ⟨true, true, true, true, true⟩ .refresh
      ⟨.conflict, true, .unrecorded, false, false, false, false⟩ ⟨false, true⟩ ⟨1⟩ 7 []
    let out := StopRecord.trace { StopRecord.current with recordOnStop := true, boundRecord := true }
      ⟨true, true⟩ s r 1 1 [.store (.committed true) true]
    out.recorded = true ∧ out.store.row.status = .failed ∧
    StopRecord.trace ⟨true, false, true⟩ ⟨true, true⟩ s r 1 1 [.store (.committed true) true] =
      ⟨s, false, 0⟩ := by decide

/-- Serialization consumes the stop budget even though it does not consume the store budget.
The committing suffix is reached only with the stop bound removed. -/
@[req "OPS-21"]
theorem stop_bounded_witness :
    let s : Store := ⟨⟨.running, ⟨1⟩, 0, 0, none⟩, 0⟩
    let r := StopRecord.record ⟨true, true, true, true, true⟩ .refresh
      ⟨.conflict, true, .unrecorded, false, false, false, false⟩ ⟨false, true⟩ ⟨1⟩ 7 []
    let events := [StopRecord.Event.serialization, .serialization, .store (.committed true) false]
    StopRecord.trace { StopRecord.current with recordOnStop := true, shieldRecord := true }
      ⟨true, true⟩ s r 2 1 events = ⟨s, false, 2⟩ ∧
    (StopRecord.trace ⟨true, true, false⟩ ⟨true, true⟩ s r 2 1 events).recorded = true := by decide

/-! ## The closed tables -/

/-- `OPS-45`'s reason for existing (2026-09-02): `RSC-3`'s host-key abort is an `integrity` failure
before the connection, with nothing written and the rescue exited cleanly. Under the marker rule it
is `failed`; under the install row as it stood — the kind column alone — it was
`needs_reconciliation`, "an operator-resolved loss". -/
@[req "OPS-11"]
theorem host_key_abort_witness :
    let abort : Failure := ⟨.integrity, false, .unrecorded, false, false, false, false⟩
    classify currentRules .install abort ⟨false, true⟩ = some .failed ∧
    classify { currentRules with markerRule := false } .install abort ⟨false, true⟩ =
      some .needsReconciliation := by decide

/-- `pv-9j6`: a delete cut off before its write-started marker records a cut-off `conflict`.
Under the marker rule it settles `failed`; without it the last row read it as ambiguous and sent
it to an operator. With the marker set it stays `needs_reconciliation`. -/
@[req "OPS-11"]
theorem predispatch_cutoff_delete_witness :
    let cut : Failure := ⟨.conflict, true, .unrecorded, false, false, false, false⟩
    classify currentRules .deleteMachine cut ⟨false, true⟩ = some .failed ∧
    classify { currentRules with markerRule := false } .deleteMachine cut ⟨false, true⟩ =
      some .needsReconciliation ∧
    classify currentRules .deleteMachine cut ⟨true, true⟩ = some .needsReconciliation := by decide

/-- `OPS-11`'s 2026-08-31 amendment: `DELETE` against an already-deleted resource answers `422`,
which the driver maps as the goal state holding. With the row it is `succeeded`; without it, a 4xx
was "the provider rejected the request and did not act" and the delete that succeeded was recorded
`failed` — and `LDG-32` then never closed the commitment. -/
@[req "OPS-11"]
theorem already_deleted_witness :
    let rejection : Failure := ⟨.provider, false, .status4xx, true, false, false, false⟩
    classify currentRules .deleteMachine rejection ⟨true, true⟩ = some .succeeded ∧
    classify { currentRules with goalStateRow := false } .deleteMachine rejection ⟨true, true⟩ =
      some .failed := by decide

/-- `ADR-0035`: an accepted mutation followed by a refused read. With acceptance every kind in the
create row and last row remains unresolved; without only that rule each of these reads records a
false deterministic failure. The marker and goal-state rules are retained. -/
@[req "OPS-11"]
theorem accepted_read_failure_witness :
    ∀ (k : Kind), k.lastRow = true →
      ∀ e ∈ [ErrorKind.rateLimited, .notFound, .authentication, .provider],
        let f : Failure := ⟨e, false, .status4xx, false, true, false, false⟩
        classify currentRules k f ⟨true, true⟩ = some .needsReconciliation ∧
        classify { currentRules with acceptanceRule := false } k f ⟨true, true⟩ =
          some .failed := by decide

/-- `PRV-5`: "never a preceding key upload". A key uploaded before the order's rejection
confers no acceptance on the create; from step 9 onward transport ambiguity stands without known
acceptance, and an unknown-acceptance 5xx keeps the mutating request's mapped `provider` kind. -/
@[req "OPS-11"]
theorem rejected_order_witness :
    classify currentRules .createMachine ⟨.provider, false, .status4xx, false, false, false, false⟩
      ⟨true, true⟩ = some .failed ∧
    classify { currentRules with statedUnsent := true } .createMachine
      ⟨.network, false, .unrecorded, false, false, false, false⟩
      ⟨true, true⟩ = some .needsReconciliation ∧
    classify currentRules .createMachine ⟨.provider, false, .status5xx, false, false, false, false⟩
      ⟨false, true⟩ = some .needsReconciliation := by decide

/-- `OPS-11`: a mutating redirect with unknown acceptance keeps the create or delete unresolved. -/
@[req "OPS-11"]
theorem mutating_redirect_witness :
    let redirect : Failure := ⟨.provider, false, .redirectUnknown, false, false, false, false⟩
    classify currentRules .createMachine redirect ⟨false, true⟩ = some .needsReconciliation ∧
    classify currentRules .deleteMachine redirect ⟨true, true⟩ = some .needsReconciliation ∧
    classify currentRules .deleteMachine { redirect with kind := .conflict } ⟨true, true⟩ =
      some .needsReconciliation := by
  decide

/-- `OPS-11`'s create boundary (2026-10-18): "before any step-9 request (before any per-order
key upload or order request) MUST settle `failed`, whatever its kind". A step-4 timeout and a
cancellation of `execute` both fail; without the rule the timeout remains unresolved. -/
@[req "OPS-11"]
theorem before_step9_failure_witness :
    let timeout : Failure := ⟨.timeout, false, .unrecorded, false, false, true, false⟩
    classify currentRules .createMachine timeout ⟨false, true⟩ = some .failed ∧
    classify currentRules .createMachine ⟨.conflict, true, .unrecorded, false, false, true, false⟩
      ⟨false, true⟩ = some .failed ∧
    classify { currentRules with preStep9Rule := false, statedUnsent := true } .createMachine
      timeout ⟨false, true⟩ =
      some .needsReconciliation := by decide

/-- Pins `OPS-11`'s cut-off distinction: "arose from the worker being cut off mid-flight
(`OPS-21`) rather than from a provider-reported state conflict". After step 9 begins, only the
cut-off `conflict` is ambiguous; the new switch is fixed on independently of `currentRules`. -/
@[req "OPS-11"]
theorem cutoff_conflict_witness :
    ∀ (goal marker accept stated : Bool),
      classify ⟨goal, marker, accept, true, stated⟩ .createMachine
        ⟨.conflict, true, .unrecorded, false, false, false, false⟩ ⟨false, true⟩ =
          some .needsReconciliation ∧
      classify ⟨goal, marker, accept, true, stated⟩ .createMachine
        ⟨.conflict, false, .unrecorded, false, false, false, false⟩ ⟨false, true⟩ =
          some .failed := by decide

/-- `ADR-0065`: a deletion whose reply was lost after the request was sent. `PRV-5` has the driver
report unknown acceptance, which `accepted = false` stands for here, and no statement. With the
guard it stays unresolved; inferring "never sent" from missing acceptance settles it `failed` though
the machine may be gone, and settles a create whose order may exist the same way. -/
@[req "OPS-11"]
theorem lost_reply_is_not_unsent_witness :
    let lost : Failure := ⟨.timeout, false, .unrecorded, false, false, false, false⟩
    classify currentRules .deleteMachine lost ⟨true, true⟩ = some .needsReconciliation ∧
    classify { currentRules with statedUnsent := false } .deleteMachine lost ⟨true, true⟩ =
      some .failed ∧
    classify { currentRules with statedUnsent := false } .createMachine lost ⟨false, true⟩ =
      some .failed := by decide

/-- `ADR-0021`'s first hole: a machine recorded gone under `API-63`'s termination, its episode
`stalled` with the fence set. With the gone-write row the episode closes `resource_gone` and the
fence clears; without it the episode stays open, "its fence set, in `OPS-26`'s listing forever". -/
@[req "OPS-48"]
theorem termination_leaves_episode_open_witness :
    episodeStep currentRows .stalled .goneWrite = (.closed .resourceGone, true) ∧
    episodeStep { currentRows with goneWriteRow := false } .stalled .goneWrite = (.stalled, false) := by
  decide

/-- The edge `DOM-31`'s diagram drew and `ADR-0021` deleted, `stalled --> closed : abandoned`: a
`stalled` episode's attempt is `failed`, "a settled state the resolution verbs cannot reach", so
the verb changes nothing. The explicit keep added in 2026-10-04 has a different event and
close reason; restoring the abandoned edge still invents a resolution of a settled attempt. -/
@[req "OPS-48"]
theorem abandon_from_stalled_witness :
    episodeStep currentRows .stalled (.resolved .abandoned false) = (.stalled, false) ∧
    episodeStep { currentRows with abandonFromStalled := true } .stalled (.resolved .abandoned false) =
      (.closed .abandoned, true) := by decide

/-- `OPS-3`'s two non-create rows (2026-09-02): with them `applied` on a non-create settles
`succeeded`; without them "every install that failed after entering rescue could be resolved
exactly one way, as a loss" (`OPS-31`) — `abandoned` is the one verb left. On a create `applied` is
no verb under either. -/
@[req "OPS-3"]
theorem non_create_verbs_witness :
    resolve currentResolution false .applied = some .succeeded ∧
    (Verb.all.filter fun v => (resolve { nonCreateVerbs := false } false v).isSome) =
      [.abandoned] ∧
    resolve currentResolution true .applied = none := by decide

/-! ## The migration plan -/

open Provisiond.Migration in
/-- `F52` #2 (`STO-12`, `STO-13`, 2026-09-12): the `CONCURRENTLY` build on a large table has a
home, and it is the standalone migration — constructible under PostgreSQL's rule, and holding
exactly that statement. -/
@[req "STO-12"]
theorem concurrent_build_has_a_home :
    (Migration.standalone (refuses := postgres) (standaloneRule := true)
      (.createIndex true) rfl rfl).holds (.createIndex true) := rfl

open Provisiond.Migration in
/-- The same build inside a transactional migration is not a value of the type: the proof field
`ok` would have to say PostgreSQL admits it, and `postgres` says it does not. -/
@[req "STO-12"]
theorem concurrent_build_not_transactional :
    ¬ ∃ ok : ∀ s ∈ [Statement.createIndex true], postgres s = false,
      (Migration.transactional (standaloneRule := true) [.createIndex true] ok).holds
        (.createIndex true) := by
  rintro ⟨ok, _⟩
  have h := ok (.createIndex true) (List.mem_singleton.mpr rfl)
  simp [postgres] at h

open Provisiond.Migration in
/-- An ordinary offline index build has a transactional home under the assumed platform rule. -/
@[req "STO-13"]
theorem ordinary_index_is_transactional :
    (Migration.transactional (refuses := postgres) (standaloneRule := true)
      [.createIndex false] (by decide)).holds (.createIndex false) :=
  List.mem_singleton.mpr rfl

/-! ## Wire canonicalization and redaction

Each of `ci.yml`'s controls flips one field of `Wire.current` and expects exactly one theorem here
red; the admitted-without theorem of each pair sets its field explicitly, so it stays green under
the flip. -/

section Wire
open Provisiond.Wire

/-- `WIR-22`'s body, `{"acknowledge_destruction": true}`, sent to two machines' delete endpoints
under one idempotency key. -/
def deleteBody : Json := .obj (.cons "acknowledge_destruction" (.bool true) .nil)

def deleteOn (machine : String) : Request :=
  { method := .post, target := requestTarget ("/v1/machines/" ++ machine ++ "/actions/delete") none,
    body := deleteBody }

def deleteOnA : Request := deleteOn "a"
def deleteOnB : Request := deleteOn "b"

/-- `WIR-3`: "the same idempotency key reused against a different machine or endpoint would replay
the first call's result instead of conflicting — masking or misapplying a destructive action".
With the endpoint in the preimage, the delete on B conflicts. -/
@[req "WIR-3"]
theorem endpoint_in_fingerprint_witness :
    onKeyReuse Wire.current deleteOnA deleteOnB = .conflict := by decide

/-- Without it — a body-only fingerprint — the delete on B replays the delete on A: B stands, and
the caller holds a `202` saying it is going. -/
@[req "WIR-3"]
theorem endpoint_dropped_replays :
    onKeyReuse { Wire.current with endpointInPreimage := false } deleteOnA deleteOnB = .replay := by
  decide

/-- `WIR-5a` on the two shapes it names: "the origin-form path with its query when one is present
(`/v1/operations?terminal=false&limit=100`), the path alone when none is (`/v1/machines`, never a
trailing `?`)". -/
@[req "WIR-5a"]
theorem request_target_witness :
    requestTarget "/v1/operations" (some "terminal=false&limit=100") =
        "/v1/operations?terminal=false&limit=100" ∧
      requestTarget "/v1/machines" none = "/v1/machines" := by decide

/-- `WIR-17`'s create body, with its members in two orders at two depths: the shape `API-12` is
about, "so that key ordering and whitespace do not produce spurious conflicts". -/
def createBody : Json :=
  .obj (.cons "offer_id" (.str "cx22")
       (.cons "acknowledge_purchase" (.bool true)
       (.cons "provider_options"
          (.obj (.cons "location" (.str "fsn1") (.cons "backups" (.bool false) .nil)))
       .nil)))

def createBodyReordered : Json :=
  .obj (.cons "provider_options"
          (.obj (.cons "backups" (.bool false) (.cons "location" (.str "fsn1") .nil)))
       (.cons "acknowledge_purchase" (.bool true)
       (.cons "offer_id" (.str "cx22")
       .nil)))

def createWith (b : Json) : Request :=
  { method := .post, target := requestTarget "/v1/machines" none, body := b }

/-- `API-12`: two values, one canonical form, and the retry replays — reordered at the top level
and one level down, `Json.canonical_eq_of_reorder`'s theorem on a concrete pair. -/
@[req "API-12"]
theorem reordered_at_two_depths_replays :
    createBody ≠ createBodyReordered ∧
      createBody.canonical = createBodyReordered.canonical ∧
      onKeyReuse Wire.current (createWith createBody) (createWith createBodyReordered) = .replay := by
  decide

/-- A live create's row: the payload `STO-9` names beside `STO-50`'s enumerated columns. -/
def secretPayload : Payload :=
  { hostname := "worker-1", sshKeys := ["ssh-ed25519 AAAAC3Nz"], userData := some "#cloud-config",
    postInstall := some "#!/bin/sh", imageUrl := some "https://images.example/x?sig=s3cr3t",
    diskLayout := some "raw", spendingCap := some 100000 }

def secretRow : Wire.Row :=
  { id := ⟨1⟩, tenant := ⟨7⟩, idempotencyKey := "agent-7:create:1", kind := .createMachine,
    status := .running, machine := none, providerAccount := some "hetzner-cloud-1",
    request := some secretPayload, providerIds := [], correlator := some "op-1",
    offerSnapshot := some "cx22", setupFeeSats := some 0, writeStartedAt := none,
    rescueExitedCleanly := none, result := .null, error := .null, revision := 1,
    retryable := false, requestedBy := .caller, systemReason := none, episode := none,
    committedSats := some 72000, createdAt := 0, updatedAt := 0, correlationId := "c-1" }

/-- `STO-50` with the enumeration closed: the summary of the live row is the summary of the purged
one, and nothing in it names the hostname, the keys or the script. -/
@[req "STO-50"]
theorem closed_summary_witness :
    summary Wire.current secretRow = summary Wire.current (purge secretRow) := by decide

/-- Without it — "what was attempted" as the open bucket `F38` found — the whole payload sits in
the record that outlives the purge. -/
@[req "STO-50"]
theorem open_summary_leaks :
    (summary { Wire.current with closedSummary := false } secretRow).attempted =
      some secretPayload := by decide

/-- `API-21`: one view for the live row and the purged row; `WIR-10`'s `poll_after_ms` present on
the running one. -/
@[req "API-21"]
theorem view_witness :
    operationView 5000 secretRow = operationView 5000 (purge secretRow) ∧
      (operationView 5000 secretRow).pollAfterMs = some 5000 ∧
      (operationView 5000 { secretRow with status := .succeeded }).pollAfterMs = none := by
  decide

/-- A provider body with `DOM-6`'s cases: a key containing `Password` in mixed case, a key equal to
`token`, an `api_key` inside an array element, and two keys the rule leaves alone. -/
def providerBody : Json :=
  .obj (.cons "db_Password" (.str "hunter2")
       (.cons "token" (.str "t0k")
       (.cons "name" (.str "worker-1")
       (.cons "keys" (.arr (.cons (.obj (.cons "api_key" (.str "k") (.cons "id" (.num 3) .nil))) .nil))
       .nil))))

def providerBodyRedacted : Json :=
  .obj (.cons "db_Password" marker
       (.cons "token" marker
       (.cons "name" (.str "worker-1")
       (.cons "keys" (.arr (.cons (.obj (.cons "api_key" marker (.cons "id" (.num 3) .nil))) .nil))
       .nil))))

/-- `DOM-6`: "replaced with a redaction marker, recursively through objects and arrays". -/
@[req "DOM-6"]
theorem redaction_witness :
    providerBody.redact = providerBodyRedacted ∧ providerBody.clean = false ∧
      providerBodyRedacted.clean = true := by decide

/-- Tenant 2's machine, with the two provider columns `WIR-11` hides. -/
def machineOfTenantTwo : Owned MachineRow :=
  { owner := ⟨2⟩,
    record := { id := ⟨9⟩, name := "worker-1", externalId := "hz-123456",
                metadata := .obj (.cons "token" (.str "x") .nil) } }

/-- `SEC-8` on the concrete lookup: tenant 1 asking for tenant 2's machine gets what it gets for
no machine; tenant 2 gets the view, without the provider columns. -/
@[req "SEC-8"]
theorem foreign_machine_witness :
    machineLookup ⟨1⟩ (some machineOfTenantTwo) = machineLookup ⟨1⟩ none ∧
      machineLookup ⟨1⟩ (some machineOfTenantTwo) = .notFound ∧
      machineLookup ⟨2⟩ (some machineOfTenantTwo) = .ok { id := ⟨9⟩, name := "worker-1", stateObservedAt := none } := by
  decide

end Wire

/-! ## Rescue and install

`RSC-3`'s trust decision, `RSC-26`'s disk identity, `OPS-45`'s two markers on the claim model and
`RSC-19`'s recovery key. One install request runs the markers: the caller chose the disk carrying
stable identifier 2 from an inventory whose fingerprint is 100. `RSC-26`'s duplicate case needs a
second device set, so `Provisiond.Witnesses.duplicateRequest` is a second request, over fingerprint 102.

Every field of `Provisiond.Rescue.current` has a witness pair that flips it and asserts what that field
decides, as `ci.yml`'s other rows do. The
`RSC-5` pair (`Provisiond.Rescue.Trust.run` against `Provisiond.Rescue.Trust.runRedecided`) and the `RSC-26` pair (`Provisiond.Rescue.Disk.resolve`
against `Provisiond.Rescue.Disk.resolveFirst`) flip no field: what they refute is an alternative definition, not a
guard that could be removed, so neither is one of `ci.yml`'s rows. The presented-key witnesses
`Provisiond.Witnesses.single_source_presented_key_witness` and
`Provisiond.Witnesses.overlap_presented_key_witness` also refute alternative definitions;
their controls are standalone steps, not `ROWS` lines. The overlap standalone step restores
non-provider permission without membership in either set in the enabled branch.
The awaiting-pins pair flips `Provisiond.Rescue.Params.awaitingProviderPins` and has its own row.
The pair `Provisiond.Witnesses.overlap_caller_pins_witness` and
`Provisiond.Witnesses.overlap_caller_pins_without_guard` flips
`Provisiond.Rescue.Params.overlapCallerPins` and has its own Rescue row. -/

section Rescue
open Provisiond.Rescue

/-- The ordinary accept-new result cannot authorize Robot while it awaits accepted
provider pins, even with explicit opt-in or caller keys. Matching the presented identity
abstracts a provider fingerprint match; it does not prove SHA256 or SSH authentication. -/
@[req "PRV-20"]
theorem robot_awaiting_pins_witness :
    Trust.decision [] [] true = .acceptNew ∧
    Trust.sessionDecision Rescue.current true [] [] true = .abortIntegrity ∧
    Trust.sessionDecision Rescue.current true [⟨1⟩] [] false = .abortIntegrity ∧
    Trust.permitsPresented Rescue.current true [] [⟨1⟩] true ⟨1⟩ = true ∧
    Trust.permitsPresented Rescue.current true [] [⟨1⟩] true ⟨2⟩ = false ∧
    Trust.permitsPresented Rescue.current true [⟨1⟩] [⟨2⟩] false ⟨2⟩ = false ∧
    Trust.permitsPresented Rescue.current true [] [] true ⟨2⟩ = false := by decide

/-- The same awaiting session with only the guard disabled reaches accept-new and permits the
presented key; caller keys reach the ordinary pin-caller row. -/
def awaitingPinsDisabled : Rescue.Params :=
  { Rescue.current with awaitingProviderPins := false }

@[req "PRV-20"]
theorem robot_awaiting_pins_without_guard :
    Trust.decision [] [] true = .acceptNew ∧
    Trust.sessionDecision awaitingPinsDisabled true [] [] true = .acceptNew ∧
    Trust.sessionDecision awaitingPinsDisabled true [⟨1⟩] [] false = .pinCaller ∧
    Trust.permitsPresented awaitingPinsDisabled true [] [⟨1⟩] true ⟨1⟩ = true ∧
    Trust.permitsPresented awaitingPinsDisabled true [] [⟨1⟩] true ⟨2⟩ = false ∧
    Trust.permitsPresented awaitingPinsDisabled true [⟨1⟩] [⟨2⟩] false ⟨2⟩ = false ∧
    Trust.permitsPresented awaitingPinsDisabled true [] [] true ⟨2⟩ = true := by decide

/-- `RSC-3`'s single-source strict pinning rejects a different presented identity and
admits the matching one. -/
@[req "RSC-3"]
theorem single_source_presented_key_witness :
    Trust.permitsPresented Rescue.current false [⟨1⟩] [] false ⟨2⟩ = false ∧
    Trust.permitsPresented Rescue.current false [⟨1⟩] [] false ⟨1⟩ = true ∧
    Trust.permitsPresented Rescue.current false [] [⟨1⟩] false ⟨2⟩ = false ∧
    Trust.permitsPresented Rescue.current false [] [⟨1⟩] false ⟨1⟩ = true := by decide

/-- `RSC-3`'s "They MUST overlap" row refuses a presented key in neither set and admits
one in the overlap. -/
@[req "RSC-3"]
theorem overlap_presented_key_witness :
    Trust.permitsPresented Rescue.current false [⟨1⟩] [⟨1⟩] false ⟨2⟩ = false ∧
    Trust.permitsPresented Rescue.current false [⟨1⟩] [⟨1⟩] false ⟨1⟩ = true := by decide

/-- The driver pins include a key outside the caller's supplied set. -/
def overlapDriverKeys : List Trust.HostKey := [⟨1⟩, ⟨2⟩]

/-- With the intersection guard, the provider-only key is refused and the overlapping caller
key is admitted. A caller-only key is also refused: `RSC-3` says "The actual Robot connection
MUST match an accepted provider pin, even when a caller key is supplied." -/
@[req "RSC-3"]
theorem overlap_caller_pins_witness :
    Trust.permitsPresented Rescue.current true [⟨1⟩] overlapDriverKeys false ⟨2⟩ = false ∧
    Trust.permitsPresented Rescue.current true [⟨1⟩] overlapDriverKeys false ⟨1⟩ = true ∧
    Trust.permitsPresented Rescue.current true [⟨1⟩, ⟨3⟩] overlapDriverKeys false ⟨3⟩ = false := by decide

/-- The pre-Q33 overlap permission with only the caller-membership guard disabled. -/
def overlapCallerPinsDisabled : Rescue.Params :=
  { Rescue.current with overlapCallerPins := false }

/-- Without the guard, the same provider-only key is admitted. -/
@[req "RSC-3"]
theorem overlap_caller_pins_without_guard :
    Trust.permitsPresented overlapCallerPinsDisabled true [⟨1⟩] overlapDriverKeys false ⟨2⟩ = true := by decide

/-- The caller pinned one key and the driver published two, which overlap: `RSC-3`'s third row. -/
def pinnedConn : Trust.Conn :=
  { trust := .pinned, callerKeys := [⟨1⟩], driverKeys := [⟨1⟩, ⟨2⟩], optIn := false }

/-- `RSC-5`'s three paths: "not on retry, not on timeout, not when the driver returns an empty key
set later". -/
def downgradePaths : List Trust.Event := [.retry, .timeout, .driverPublishes []]

/-- A request that pins and connects, and stays pinned over every path `RSC-5` names. The model
refuses nothing vacuously. -/
@[req "RSC-3"]
theorem pinned_connection_witness :
    Trust.decision [⟨1⟩] [⟨1⟩, ⟨2⟩] false = .pinOverlapping ∧
    Trust.connects (Trust.decision [⟨1⟩] [⟨1⟩, ⟨2⟩] false) = true ∧
    (Trust.run pinnedConn downgradePaths).trust = .pinned := by decide

/-- The connection `RSC-5`'s refuted alternative downgrades: the caller supplied no keys and opted
in — admissible under `RSC-4` — the driver published one, so the trust decision pinned the driver's
key. -/
def optedInConn : Trust.Conn :=
  { trust := .pinned, callerKeys := [], driverKeys := [⟨1⟩], optIn := true }

/-- `RSC-5`'s refuted alternative, as `OPS-49`'s last-statement retry is in the claim model:
re-deciding `RSC-3` on each event from the driver's *current* set. On the trace where the driver
returns an empty key set later, the state machine stays pinned and the alternative reaches
accept-new — the silent downgrade to first-use trust. -/
@[req "RSC-5"]
theorem redecided_trust_downgrades :
    Trust.admissible { callerKeys := [], firstUseOptIn := true } = true ∧
    Trust.decision [] [⟨1⟩] true = .pinDriver ∧
    (Trust.run optedInConn [.driverPublishes []]).trust = .pinned ∧
    (Trust.runRedecided optedInConn [.driverPublishes []]).trust = .firstUse := by decide

/-- The inventory the caller chose from: two disks, the second carrying the identifier it chose. -/
def chosenInventory : Disk.Inventory :=
  { devices := [{ identifier := some ⟨1⟩, path := "/dev/sda" },
                { identifier := some ⟨2⟩, path := "/dev/sdb" }],
    fingerprint := 100 }

/-- The same two disks after a boot re-ordered their names. The fingerprint is "over the whole
device set", which the re-ordering did not change. -/
def reorderedInventory : Disk.Inventory :=
  { devices := [{ identifier := some ⟨2⟩, path := "/dev/sda" },
                { identifier := some ⟨1⟩, path := "/dev/sdb" }],
    fingerprint := 100 }

/-- A second disk carrying the same identifier: "duplicate or empty serials are real on consumer
and virtualised disks". Its own fingerprint, because `RSC-46` hashes "the RFC 8785 canonical JSON of
the device list" and this device list is not `chosenInventory`'s. -/
def duplicateInventory : Disk.Inventory :=
  { devices := [{ identifier := some ⟨2⟩, path := "/dev/sda" },
                { identifier := some ⟨2⟩, path := "/dev/sdb" }],
    fingerprint := 102 }

/-- What a caller who read that set would send: the same identifier, and the fingerprint it was
chosen from — so the resolution reaches the more-than-one case rather than aborting on the
fingerprint first. -/
def duplicateRequest : Disk.Request := { identifier := ⟨2⟩, fingerprint := 102 }

/-- The device set changed since the caller read it, so the fingerprint is another. -/
def staleInventory : Disk.Inventory :=
  { devices := [{ identifier := some ⟨2⟩, path := "/dev/sda" }], fingerprint := 101 }

/-- `RSC-26`'s request: "the chosen device's stable identifier and the `inventory_fingerprint` it
was chosen from". -/
def installRequest : Disk.Request := { identifier := ⟨2⟩, fingerprint := 100 }

/-- An identifier that resolves, and what "The identifier is authoritative; the path is derived"
buys: the caller chose the disk that was `/dev/sdb`, and against the re-ordered inventory the same
identifier resolves to the same disk under the name `/dev/sda`. A request naming the path would
have written to the other disk. A changed fingerprint aborts. -/
@[req "RSC-26"]
theorem identifier_resolves_across_a_reordering :
    Disk.resolve installRequest (some chosenInventory)
      = .resolved { identifier := some ⟨2⟩, path := "/dev/sdb" } ∧
    (Disk.resolve installRequest (some reorderedInventory)).path = some "/dev/sda" ∧
    Disk.resolve installRequest (some staleInventory) = .abortIntegrity ∧
    Disk.resolve installRequest none = .abortIntegrity := by decide

/-- "more than one is the dangerous case", and 'pick the first' there "is the same coin-flip over
which disk gets destroyed that naming `/dev/sda` was": the identifier names two of this set's
devices, the resolution aborts, and the refuted alternative writes to whichever the enumeration put
first — a disk the caller never singled out. -/
@[req "RSC-26"]
theorem duplicate_identifier_refused_not_first_taken :
    Disk.resolve duplicateRequest (some duplicateInventory) = .abortIntegrity ∧
    (Disk.resolveFirst duplicateRequest (some duplicateInventory)).path = some "/dev/sda" := by
  decide

/-- A claimed `raw_disk` install, before any of it has run. -/
def rawInstall : Install.World := Install.begin (.install .rawDisk) installRequest

/-- A claimed `rootfs_via_rescue` install, which enters rescue. -/
def rescueInstall : Install.World := Install.begin (.install .rootfsViaRescue) installRequest

/-- `RSC-26`'s re-read, "immediately before any disk I/O". -/
def reread : Install.Event := .resolveTarget (some chosenInventory)

/-- `OPS-49`'s lost reply on the first marker's write, then the repeat: the second write finds the
column set. -/
def lostReplyThenRepeat : List Install.Event :=
  [reread, .markerWrite (.committed false), .markerWrite (.committed true), .phase true]

/-- `OPS-45`, 2026-09-12 (`ADR-0022`): with `COALESCE(write_started_at, now)` under the worker
guard, "a repeat after a lost reply then affects a row and moves nothing" — the column still holds
the instant the first write set, and the phase runs. -/
@[req "OPS-45"]
theorem coalesced_repeat_moves_nothing :
    let w := Install.run Rescue.current rawInstall lostReplyThenRepeat
    w.writeStartedAt = some 1 ∧ w.exited = false ∧ w.diskWritten = true := by decide

/-- Without it — the null-guarded write — the same repeat "would affect no row and read as
overtaken": the worker exits on its own commit and the phase never runs. -/
@[req "OPS-45"]
theorem null_guarded_repeat_reads_as_overtaken :
    let w := Install.run { Rescue.current with coalesceWrite := false } rawInstall
      lostReplyThenRepeat
    w.exited = true ∧ w.diskWritten = false ∧ w.writeStartedAt = some 1 := by decide

/-- The phase the process dies inside, with no marker written first. -/
def phaseWithoutMarker : List Install.Event := [reread, .phase false]

/-- `OPS-45`: the marker is written "at the moment a phase begins that could have altered the
machine, and before that phase runs", so the phase is admitted only after that write was
acknowledged. Here nothing wrote it, the phase is refused, and the disk is untouched — which is
what the projection says. -/
@[req "OPS-45"]
theorem phase_refused_before_the_marker :
    let w := Install.run Rescue.current rawInstall phaseWithoutMarker
    w.diskWritten = false ∧ w.writeStartedAt = none ∧
    Install.classifiedUntouched (Install.markers w) = true := by decide

/-- Without it — the marker written after the phase — a process that dies inside the phase leaves
the marker unset over a disk that was written, and the projection says untouched while the disk is
not: `installRow`'s deterministic `failed` branch over a destroyed disk. -/
@[req "OPS-45"]
theorem marker_unset_over_a_written_disk_without_the_guard :
    let w := Install.run { Rescue.current with markerBeforePhase := false } rawInstall
      phaseWithoutMarker
    w.diskWritten = true ∧ w.writeStartedAt = none ∧ w.died = true ∧
    Install.classifiedUntouched (Install.markers w) = true ∧
    installRow currentRules (Install.markers w) .internal = .failed := by decide

/-- The cost `OPS-45`'s 2026-09-15 rewording states and accepts: the marker "establishes that
preservation is no longer proven, not that a byte landed", so a process that dies between the write
and the phase "leaves a set marker over an untouched disk, and nothing later can tell the two
apart". The classification is conservative there, not wrong. -/
@[req "OPS-45"]
theorem marker_set_over_an_untouched_disk :
    let w := Install.run Rescue.current rawInstall [reread, .markerWrite (.committed true), .crash]
    w.writeStartedAt = some 1 ∧ w.diskWritten = false ∧ w.died = true ∧
    Install.classifiedUntouched (Install.markers w) = false := by decide

/-- The same conservatism on the second marker, which `OPS-45` states beside the first: "`false` is
the conservative value as much as the open-session one: a process that dies between that write and
the dispatch leaves `false` over a machine that was never rebooted into rescue". No session was
opened and the column is not null, so the projection answers no — conservative there, not wrong.
Either way the row is `OPS-15`'s, which is `OPS-45`'s own sentence: "an operation interrupted
rather than classified is `OPS-15`'s, whatever the markers hold". `secondMarkerBeforeSession` is
pinned because this trace is under the rule as it stands and is not that guard's control: with the
arming write removed the column stays `none` and the witness is refuted too — a second red on a
control `ci.yml` gives one witness each. -/
@[req "OPS-45"]
theorem false_over_a_machine_never_in_rescue :
    let w := Install.run { Rescue.current with secondMarkerBeforeSession := true } rescueInstall
      [.armExit (.committed true), .crash]
    w.rescueExitedCleanly = some false ∧ w.sessionDispatched = false ∧ w.died = true ∧
    (Install.markers w).rescueClean = false := by decide

/-- `PRV-18`'s partial activation: the second marker armed, begin rescue dispatched, and the driver
reports that it cleaned up after itself. -/
def partialActivation : List Install.Event := [.armExit (.committed true), .beginRescue]

/-- `OPS-45`: "**A driver's report that it cleaned up after a partial activation (`PRV-18`) does not
move this marker**" — "the engine did not open the session and did not close it". Whatever the
arming write left in the column, the report leaves it there. -/
@[req "OPS-45"]
theorem partial_cleanup_moves_nothing :
    let w := Install.run Rescue.current rescueInstall partialActivation
    (Install.step Rescue.current w .partialCleanupReported).rescueExitedCleanly
      = w.rescueExitedCleanly := by decide

/-- Without the rule the driver's report closes a session the engine never closed: the column reads
`true`, the projection reads the machine as clean, and an operation whose machine may be sitting in
rescue settles deterministically `failed`. -/
@[req "OPS-45"]
theorem partial_cleanup_closes_a_session_the_engine_did_not :
    let w := Install.run { Rescue.current with partialCleanupMovesNothing := false } rescueInstall
      (partialActivation ++ [.partialCleanupReported])
    w.rescueExitedCleanly = some true ∧
    Install.classifiedUntouched (Install.markers w) = true := by decide

/-- An install that runs end to end: the re-read resolves, the marker is written and acknowledged,
the second marker is armed before the dispatch, the phase runs, and the exit returns success. The
model refuses nothing vacuously. -/
@[req "OPS-45"]
theorem successful_install_witness :
    let w := Install.run Rescue.current rescueInstall
      [reread, .markerWrite (.committed true), .armExit (.committed true), .beginRescue,
       .phase true, .endRescueSuccess (.committed true)]
    w.target = some "/dev/sdb" ∧ w.writeStartedAt = some 1 ∧
    w.rescueExitedCleanly = some true ∧ w.diskWritten = true ∧ w.exited = false ∧
    Install.markers w = { writeStarted := true, rescueClean := true } := by decide

/-- `RSC-38`'s inventory pass, which is `OPS-45`'s `never` row: it arms the second marker, opens
the session and closes it cleanly, and the first marker stays null throughout, so "its whole
classification turns on the second marker below". The `never` row refuses nothing vacuously — a
rescue inventory has no marker-dated phase and does not need one. -/
@[req "OPS-45"]
theorem rescue_inventory_turns_on_the_second_marker :
    let w := Install.run Rescue.current (Install.begin .rescueInventory installRequest)
      [.armExit (.committed true), .beginRescue, .endRescueSuccess (.committed true)]
    w.writeStartedAt = none ∧ w.rescueExitedCleanly = some true ∧ w.sessionDispatched = true ∧
    Install.markers w = { writeStarted := false, rescueClean := true } := by decide

/-- `OPS-45`'s headline case, from both aborts that precede a write: `RSC-3` refuses to connect
where "Neither, and no explicit opt-in", and `RSC-26` aborts on a fingerprint that differs. Neither
sets a marker, so the operation settles `failed` deterministically — `OPS-11`'s install row,
"including `integrity` before the connection, which is `RSC-3`'s host-key abort". -/
@[req "OPS-11"]
theorem aborts_before_any_write_settle_deterministically :
    Trust.connects (Trust.decision [] [] false) = false ∧
    let w := Install.run Rescue.current rawInstall [.resolveTarget (some staleInventory)]
    w.aborted = true ∧ w.diskWritten = false ∧
    Install.classifiedUntouched (Install.markers w) = true ∧
    installRow currentRules (Install.markers w) .integrity = .failed := by decide

/-- `RSC-26`'s abort followed by everything the rest of an install would do: a second re-read that
would resolve, the marker write, and the destructive phase. -/
def abortThenTheRestOfTheInstall : List Install.Event :=
  [.resolveTarget none, reread, .markerWrite (.committed true), .phase true]

/-- The abort is the end of the operation, not a field a later step may ignore. `RSC-26` aborts
"with `integrity` — before writing a single byte" and "before any write", so the unparsed inventory
forecloses the second resolution, the marker write and the phase alike: no target, no byte, and the
projection still reads the disk untouched. -/
@[req "RSC-26"]
theorem abort_is_the_end_of_the_operation :
    let w := Install.run Rescue.current rawInstall abortThenTheRestOfTheInstall
    w.aborted = true ∧ w.target = none ∧ w.diskWritten = false ∧ w.writeStartedAt = none ∧
    Install.classifiedUntouched (Install.markers w) = true := by decide

/-- One operation's session, on a machine at 203.0.113.7:22. -/
def rescueSession : Session.World := Session.begin ⟨9⟩ "203.0.113.7" 22

/-- The session that exits cleanly. -/
def cleanSession : List Session.Event :=
  [.armExit, .beginRescue false, .remoteCommand, .endRescue true]

/-- The session as it stands with a command run over it and the exit not yet attempted. -/
def openSession : List Session.Event := [.armExit, .beginRescue false, .remoteCommand]

/-- The session the engine dies in the middle of. -/
def crashedSession : List Session.Event := openSession ++ [.crash]

/-- The exit that failed — `PRV-22`'s "*always* ambiguous". -/
def failedExitSession : List Session.Event :=
  [.armExit, .beginRescue false, .remoteCommand, .endRescue false]

/-- The tagged eligibility guard preserves the registration after a crash pending reconciliation and
after settlement while its machine is provisioning, even if retention removes the operation row.
Taken as bound with that row absent, a vanished row counts as settled whatever status it last
recorded, `PRV-9`'s settlement condition, and the sweep can remove the key once provisioning clears.
`Provisiond.Cleanup.storedOwner` binds only through a present row, so the store leaves it unbound,
no stored owner remains and the key stays; so does a settled operation's key that its present row
does not record. Disabling the guard admits premature deletion of the crashed key. -/
@[req "PRV-9"]
theorem temporary_key_eligibility_witness :
    let w := Session.run Rescue.current rescueSession crashedSession
    let clean := Session.run Rescue.current rescueSession cleanSession
    let settled := Session.step Rescue.current clean .settle
    (Session.step Rescue.current w .sweepRemovesCredential).credentialRegistered = true ∧
    (Session.step { Rescue.current with temporaryKeyEligibility := false } w
      .sweepRemovesCredential).credentialRegistered = false ∧
    (Session.step Rescue.current { settled with producedProvisioning := true }
      .sweepRemovesCredential).credentialRegistered = true ∧
    (Session.step Rescue.current
      { settled with recordPresent := false, registrationBound := true, producedProvisioning := true }
      .sweepRemovesCredential).credentialRegistered = true ∧
    (Session.step Rescue.current
      { settled with recordPresent := false, registrationBound := true, producedProvisioning := false }
      .sweepRemovesCredential).credentialRegistered = false ∧
    (Session.step Rescue.current settled .sweepRemovesCredential).credentialRegistered = false ∧
    (Session.step Rescue.current { clean with recordPresent := false, registrationBound := true }
      .sweepRemovesCredential).credentialRegistered = false ∧
    (Session.step Rescue.current { clean with recordPresent := false, registrationBound := false }
      .sweepRemovesCredential).credentialRegistered = true ∧
    (Session.step Rescue.current { settled with registrationBound := false }
      .sweepRemovesCredential).credentialRegistered = true := by decide

/-- A session that exits cleanly with no key on disk: `RSC-19` persists the key on the uncertain
branch and on no other, `PRV-9` retains the registered public key while the operation remains running, and the record renders
`clean`. The model refuses nothing vacuously. -/
@[req "RSC-19"]
theorem clean_exit_leaves_no_key :
    let w := Session.run Rescue.current rescueSession cleanSession
    w.keyOnDisk = none ∧ w.credentialRegistered = true ∧
    Session.rescueExit w = .clean := by decide

/-- The design `RSC-19`'s 2026-09-15 paragraph refuses, as what it would cost: persisting the key
from activation leaves "a root credential on disk for the whole of every install", here on a clean
successful one. -/
@[req "RSC-19"]
theorem persisting_at_activation_leaves_a_root_credential :
    let w := Session.run { Rescue.current with persistAtActivation := true } rescueSession
      [.armExit, .beginRescue false]
    w.keyOnDisk = some { key := { operation := ⟨9⟩ } } ∧
    (Session.run { Rescue.current with persistAtActivation := true } rescueSession
      cleanSession).keyOnDisk = some { key := { operation := ⟨9⟩ } } := by decide

/-- `OPS-45`, 2026-09-16: `false` precedes the dispatch, and "A dead process writes nothing, which
is why `false` precedes the session and not the exit: it is what lets `OPS-15`'s pass render
`rescue_exit: "unknown"` (`RSC-19`, `WIR-9a`)". With the address and port, and neither the key nor
its path. "An engine crash persists nothing" (`RSC-19`) is the key equality: what is on disk after
the crash is what the open session already had, and the crash wrote none. That it is `none` under
the rules as they stand is `clean_exit_leaves_no_key`'s to say — asserting it here too would make
this witness a second red on the `persistAtActivation` control, which `ci.yml` gives one each. -/
@[req "RSC-19"]
theorem crash_renders_rescue_exit_unknown :
    let w := Session.run Rescue.current rescueSession crashedSession
    Session.details w = { rescueExit := .unknown, rescueAddress := some "203.0.113.7",
                          rescuePort := some 22 } ∧
    w.keyOnDisk = (Session.run Rescue.current rescueSession openSession).keyOnDisk ∧
    w.credentialRegistered = true ∧ w.status = .needsReconciliation := by decide

/-- Without the pre-dispatch write — the column written `true` on success only — a crash mid-session
leaves `null`, "the only value that means no session was opened", and the pass has nothing to render
the machine's state from. -/
@[req "RSC-19"]
theorem crash_renders_nothing_without_the_arming_write :
    let w := Session.run { Rescue.current with secondMarkerBeforeSession := false } rescueSession
      crashedSession
    w.rescueExitedCleanly = none ∧ Session.rescueExit w = .noSession ∧
    Session.details w = { rescueExit := .noSession, rescueAddress := none,
                          rescuePort := none } := by decide

/-- `RSC-19`'s uncertain branch: the exit failed, so the private key is persisted "in a file named
by the operation id", the provider-side credential may still be registered (`PRV-22`), and no event
the engine runs takes the key away — `OPS-32`'s sweep removes the provider's credential and not
this file, and `RSC-21`'s removal waits for the operator. -/
@[req "RSC-19"]
theorem uncertain_exit_persists_the_key :
    let w := Session.run Rescue.current rescueSession failedExitSession
    w.keyOnDisk = some { key := { operation := ⟨9⟩ } } ∧ w.uncertain = true ∧
    w.credentialRegistered = true ∧
    (Session.run Rescue.current w [.sweepRemovesCredential, .operatorRemovesKey]).keyOnDisk
      = some { key := { operation := ⟨9⟩ } } ∧
    (Session.run Rescue.current w [.recoveryComplete, .operatorRemovesKey]).keyOnDisk = none := by
  decide

end Rescue

/-! ## The catalogue re-host

`RSC-39`'s fetch and what bounds it. One allowlisted name, `⟨1⟩`, and one the attacker controls,
`⟨2⟩`; the deployment has not enabled `http` and adds no ranges of its own. Every field of
`Rehost.current` has a pair that flips it and asserts what that field decides, as `ci.yml`'s other
rows do. `metadata_redirect_refused_under_every_guard` flips all three at once and is not one of
those rows: what it shows is that no configuration reaches an address `RSC-44` lists, which is a
property of the address bullet rather than of a guard. -/

section Rehost
open Provisiond.Rehost

/-- The name a deployment allowlisted. -/
def allowedHost : Host := ⟨1⟩

/-- The name `RSC-44`'s worked example redirects to: "an allowlisted `images.example.com`
answering `302` to `https://images.attacker.example/`". -/
def attackerHost : Host := ⟨2⟩

/-- A deployment that allowlisted one name, left `http` disabled (`SEC-18`) and added no ranges of
its own. -/
def rehostPolicy : Policy :=
  { allowlist := [allowedHost], httpEnabled := false, extraRefused := fun _ => false,
    redirectCap := 3 }

/-- `SEC-19`'s empty allowlist, the case its 2026-09-02 amendment is about. -/
def emptyAllowlist : Policy := { rehostPolicy with allowlist := [] }

/-- The caller's URL: the allowlisted name, `https`, resolving to one ordinary address. -/
def firstHop : Hop := { host := allowedHost, scheme := .https, addrs := [.plain .routable] }

/-- The fetch that should happen, so the model refuses nothing vacuously. -/
@[req "RSC-44"]
theorem a_plain_fetch_succeeds :
    Rehost.fetch Rehost.current rehostPolicy [firstHop] = .fetched := by decide

/-- `RSC-44`'s worked example: the allowlisted name answers `302` to a name nobody allowed, "at an
address that is public, routable and entirely ordinary — so every address class passes, the scheme
is held, and the fetch proceeds". -/
def attackerRedirect : List Hop :=
  [firstHop, { host := attackerHost, scheme := .https, addrs := [.plain .routable] }]

/-- `RSC-44`, 2026-09-04: with the allowlist re-checked "on every hop, against the redirect
target's own name", the redirect is "refused, exactly as the original URL would have been". -/
@[req "RSC-44"]
theorem attacker_redirect_refused :
    Rehost.fetch Rehost.current rehostPolicy attackerRedirect = .refused := by decide

/-- Without it the allowlist "was checked once, at request time, against a URL the attacker was
free to abandon on the first hop", and provisiond fetches the attacker's. -/
@[req "RSC-44"]
theorem attacker_redirect_fetched_without_the_guard :
    Rehost.fetch { Rehost.current with allowlistPerHop := false } rehostPolicy attackerRedirect
      = .fetched := by decide

/-- The same name, redirecting itself from `https` to `http` on a deployment that never enabled
it. -/
def schemeDowngrade : List Hop :=
  [firstHop, { host := allowedHost, scheme := .http, addrs := [.plain .routable] }]

/-- `RSC-44`: the scheme is held "across every hop … refused on redirect as well as on the original
URL". -/
@[req "RSC-44"]
theorem scheme_downgrade_refused :
    Rehost.fetch Rehost.current rehostPolicy schemeDowngrade = .refused := by decide

/-- Without it the rule is the original URL's alone and the downgrade proceeds, which is the state
this path was in while `RSC-17` was miscited for it. -/
@[req "RSC-44"]
theorem scheme_downgrade_fetched_without_the_guard :
    Rehost.fetch { Rehost.current with schemePerHop := false } rehostPolicy schemeDowngrade
      = .fetched := by decide

/-- `SEC-19` as amended: an empty allowlist means "**no catalogue install may be requested**". -/
@[req "SEC-19"]
theorem empty_allowlist_admits_nothing :
    Rehost.fetch Rehost.current emptyAllowlist [firstHop] = .refused := by decide

/-- Without it the empty list is the fail-open default — "an empty allowlist means 'any host'" —
and the same fetch proceeds. -/
@[req "SEC-19"]
theorem empty_allowlist_admits_anything_without_the_guard :
    Rehost.fetch { Rehost.current with allowlistRequired := false } emptyAllowlist [firstHop]
      = .fetched := by decide

/-- `RSC-44`'s own example of what the redirect bullet exists for: "A redirect to a public host
that then answers `302` to `http://169.254.169.254/`". -/
def metadataRedirect : List Hop :=
  [firstHop, { host := allowedHost, scheme := .http, addrs := [.plain .linkLocal] }]

/-- Refused with every guard set and with all three cleared. Under `Rehost.current` the scheme
refuses it too; with the guards gone only the address does, which is the point — the address
bullet is not one of the parameters, so no deployment and no missing guard reaches a link-local
address. -/
@[req "RSC-44"]
theorem metadata_redirect_refused_under_every_guard :
    Rehost.fetch Rehost.current rehostPolicy metadataRedirect = .refused ∧
    Rehost.fetch { allowlistRequired := false, allowlistPerHop := false, schemePerHop := false }
      rehostPolicy metadataRedirect = .refused := by decide

/-- An IPv4-mapped IPv6 address wrapping the same metadata address, which `RSC-44` names
separately. -/
@[req "RSC-44"]
theorem mapping_the_metadata_address_does_not_help :
    Rehost.fetch Rehost.current rehostPolicy
      [firstHop, { host := allowedHost, scheme := .https,
                   addrs := [.mapped (.mapped (.plain .linkLocal))] }] = .refused := by decide

/-- One hop past `redirectCap`, every hop of it otherwise good. -/
@[req "RSC-44"]
theorem over_the_cap_refused_though_every_hop_is_good :
    Rehost.fetch Rehost.current { rehostPolicy with redirectCap := 1 }
      [firstHop, firstHop, firstHop] = .refused := by decide

/-- `RSC-40`: a stream inside the offer's maximum whose digest is the one the caller declared. -/
@[req "RSC-40"]
theorem a_measured_stream_is_accepted :
    Rehost.measure 100 ⟨7⟩ { bytes := 50, digest := ⟨7⟩, content := ⟨1⟩ } = .accepted := by decide

/-- `RSC-40`: "enforced against the stream, aborting the transfer when exceeded" — and the size is
read before the digest, so an oversized stream aborts for its size even when it verifies. -/
@[req "RSC-40"]
theorem an_oversized_stream_aborts_for_its_size :
    Rehost.measure 100 ⟨7⟩ { bytes := 101, digest := ⟨7⟩, content := ⟨1⟩ }
      = .abortedOversize := by decide

/-- `RSC-39`'s verification, failing: a stream within the bound whose bytes hashed to something
else. Kept apart from the size abort because they are two requirements. -/
@[req "RSC-39"]
theorem a_mismatched_digest_fails_verification :
    Rehost.measure 100 ⟨7⟩ { bytes := 50, digest := ⟨8⟩, content := ⟨1⟩ }
      = .abortedIntegrity := by decide

/-- The operation mid-import: yielded, both copies present, the provider's tagged with the
operation's correlator (`RSC-42`). -/
def importingWorld : World :=
  { phase := .importing,
    copies := { operator := true, provider := { present := true, tag := some ⟨9⟩ } },
    waited := 0, reacquired := false, revalidated := false, status := .running }

/-- The import as `RSC-41` has it: yielded while it runs, then the machine re-acquired and
re-validated before the rebuild (`OPS-23`). -/
@[req "RSC-41"]
theorem an_import_yields_then_reacquires_then_rebuilds :
    let w := Rehost.run 5 importingWorld [.wait, .reacquire, .revalidate]
    w.phase = .importing ∧ Rehost.holdsMachine w.phase = false ∧ w.revalidated = true ∧
    (Rehost.beginRebuild w).phase = .rebuilding := by decide

/-- `OPS-23` is about the machine in hand: a re-validation from before the re-acquisition does not
admit the rebuild, because "the machine may be gone by the time the import finishes" and what was
validated was the machine held before it. -/
@[req "RSC-41"]
theorem revalidating_before_reacquiring_does_not_admit_the_rebuild :
    let w := Rehost.run 5 importingWorld [.revalidate, .wait, .reacquire]
    w.revalidated = false ∧ (Rehost.beginRebuild w).phase = .importing := by decide

/-- `RSC-41`: "A maximum import wait MUST be stated, past which the operation aborts and the
imported image is deleted." -/
@[req "RSC-41"]
theorem past_the_max_wait_the_operation_aborts :
    let w := Rehost.run 2 importingWorld [.wait, .wait, .wait]
    w.status = .failed ∧ w.copies.operator = false ∧ w.copies.provider.present = false := by decide

/-- `RSC-42`'s clause for the state `OPS-3` does not call settled. -/
@[req "RSC-42"]
theorem needs_reconciliation_purges_both_copies :
    (Rehost.step 5 importingWorld (.settle .needsReconciliation true)).copies.provider.present
      = false := by decide

/-- `RSC-42`: the provider-side copy "is deleted by a call that may fail or be lost". The lost
call leaves the orphan, and `OPS-32`'s sweep takes it by the tag the import carried. -/
@[req "RSC-42"]
theorem a_lost_delete_leaves_an_orphan_the_sweep_takes :
    let settled := Rehost.step 5 importingWorld (.settle .succeeded false)
    settled.copies.operator = false ∧ settled.copies.provider.present = true ∧
    (Rehost.step 5 settled (.sweep [⟨9⟩])).copies.provider.present = false := by decide

/-- And the design that sentence refuses: an import that carried no tag leaves an orphan the sweep
cannot find, however many passes it makes. -/
@[req "RSC-42"]
theorem an_untagged_orphan_survives_the_sweep :
    let untagged := { importingWorld with
      copies := { operator := true, provider := { present := true, tag := none } } }
    let settled := Rehost.step 5 untagged (.settle .succeeded false)
    (Rehost.run 5 settled [.sweep [⟨9⟩], .sweep [⟨9⟩]]).copies.provider.present = true := by decide

/-- `RSC-43`: `succeeded` is the provider's report under a probe that says the machine is neither
reachable nor booted, because no probe is consulted. -/
@[req "RSC-43"]
theorem succeeded_under_a_failing_probe :
    Rehost.settleOn true { reachable := false, booted := false } = .succeeded := by decide

end Rehost

/-! ## The admission and halt matrices

`API-7`'s pipeline, `SEC-39`'s ceilings, `LDG-20`'s solvency halt and `LDG-40`'s rate matrix. Every
field of `Admission.current` has a pair that flips it and asserts what that field decides, as
`ci.yml`'s other rows do. The requests are named rather than inlined so each refused proposition
carries a token of its own. -/

section Admission
open Provisiond.Admission

/-- An ordinary create: an active tenant, its own token, on the public listener, under its
ceiling. -/
def freshCreate : Request :=
  { principal := .customer, listener := .customer, verb := .create, tenant := .active,
    admin := false, replay := false, atCeiling := false, override := false,
    acknowledged := true }

/-- The same create with `SEC-39`'s counter already at the limit. -/
def createAtCeiling : Request := { freshCreate with atCeiling := true }

/-- `API-7` step 5a's replay — "an equal fingerprint under the same `(principal, key)`" — under
budget. -/
def replayUnderBudget : Request := { freshCreate with replay := true }

/-- The same replay with the principal's budget already spent. -/
def replayAtCeiling : Request := { freshCreate with replay := true, atCeiling := true }

/-- `WIR-42`'s attribution to a tenant that "MAY be `pending`, the ordinary case since a
returning customer enrols afresh", which is `API-7`'s worked case for the operator carve-out. -/
def pendingAttribution : Request :=
  { principal := .operator, listener := .operator, verb := .attributeDeposit, tenant := .pending,
    admin := false, replay := false, atCeiling := false, override := false,
    acknowledged := true }

/-- An ordinary tenant write after `API-58`'s suspension. -/
def suspendedInstall : Request :=
  { freshCreate with verb := .install, tenant := .suspended }

/-- `API-56`'s revocation by the recovery credential, with the tenant suspended: the case step 2's
carve-out exists for. -/
def suspendedRevoke : Request :=
  { principal := .recovery, listener := .customer, verb := .revoke, tenant := .suspended,
    admin := false, replay := false, atCeiling := false, override := false,
    acknowledged := true }

/-- `WIR-43`'s statement, written by a tenant `SEC-45` suspended for not answering. -/
def suspendedStatement : Request :=
  { freshCreate with verb := .abuseStatement, tenant := .suspended }

/-- A customer-authenticated request to an operator route (`WIR-51`'s retry), on the public
listener. -/
def customerHitsAnOperatorRoute : Request := { freshCreate with verb := .retry }

/-- The create the pipeline is supposed to admit, so nothing here is refused vacuously. -/
@[req "API-7"]
theorem a_plain_create_is_admitted :
    (admit Admission.current freshCreate).map Outcome.verdict = some .admitted := by decide

/-- `API-7` step 5c as added 2026-09-02: an ordinary create spends one slot of "machines created
per interval", and the create at its limit is refused `ceiling_exceeded`. Without the step "a
builder following these steps literally shipped no ceilings at all while the requirement and its
test both existed". -/
@[req "API-7"]
theorem the_ceiling_refuses_the_create_at_its_limit :
    (admit Admission.current freshCreate).map Outcome.slotSpent = some true ∧
      admit Admission.current createAtCeiling =
        some { verdict := .refused .ceilingExceeded, slotSpent := false } := by decide

/-- Without step 5c the same request is admitted. -/
@[req "API-7"]
theorem the_ceiling_admits_it_without_the_step :
    (admit { Admission.current with ceilingStep := false } createAtCeiling).map Outcome.verdict =
      some .admitted := by decide

/-- `API-7`: 5c sits after 5a so that "a replay must return its stored result rather than spend a
slot it already spent". Under budget the replay consumes nothing, and at the limit it is still the
stored result rather than a refusal — a replay is never charged against a fresh budget. -/
@[req "API-7"]
theorem a_replay_is_never_charged :
    admit Admission.current replayUnderBudget = some { verdict := .replayed, slotSpent := false } ∧
      admit Admission.current replayAtCeiling = some { verdict := .replayed, slotSpent := false } := by
  decide

/-- With the policy steps ahead of the fingerprint, the replay spends a second slot out of a fresh
budget and, at the limit, is refused instead of returning what it already returned. Step 5c is
pinned on, since without it there is no budget to spend and this pair would say nothing. -/
@[req "API-7"]
theorem a_replay_is_charged_without_the_ordering :
    (admit { Admission.current with replayBeforePolicy := false, ceilingStep := true }
      replayUnderBudget).map Outcome.slotSpent = some true ∧
      (admit { Admission.current with replayBeforePolicy := false, ceilingStep := true }
        replayAtCeiling).map Outcome.verdict = some (.refused .ceilingExceeded) := by decide

/-- `API-7`, 2026-09-04: "**Every operator verb skips 2 and 5b**, whether or not it names a
tenant", so the attribution to a pending tenant is admitted. -/
@[req "API-7"]
theorem the_operator_attributes_to_a_pending_tenant :
    (admit Admission.current pendingAttribution).map Outcome.verdict = some .admitted := by decide

/-- Without the carve-out the step tests a tenant the operator principal does not have, and "the
only route back for an orphaned balance failed `not_activated`". -/
@[req "API-7"]
theorem the_orphaned_balance_has_no_route_back_without_the_carve_out :
    (admit { Admission.current with operatorSkipsTenantSteps := false }
      pendingAttribution).map Outcome.verdict = some (.refused .notActivated) := by decide

/-- `API-7`: step 2 "MUST NOT look at suspension" and "A `suspended` tenant passes it and is
rejected at 5b instead". -/
@[req "API-7"]
theorem the_suspended_tenant_is_refused_at_five_b :
    stepTwo Admission.current suspendedInstall = none ∧
      stepFiveB Admission.current suspendedInstall = some .suspended := by decide

/-- The withdrawn wording, "reject unless the tenant is active", refuses at step 2 — which "made 5b
unreachable and defeated its stated reason for existing: every write retried after its tenant was
suspended lost the stored idempotent result `API-11` promises it". -/
@[req "API-7"]
theorem the_withdrawn_wording_refuses_at_step_two :
    stepTwo { Admission.current with stepTwoReadsSuspension := true } suspendedInstall =
      some .suspended := by decide

/-- Step 2's maintenance actions: revoke is "authorized by principal rather than by tenant state",
so the owner of a suspended tenant can still replace a stolen credential. -/
@[req "API-7"]
theorem the_suspended_tenant_can_still_revoke :
    (admit Admission.current suspendedRevoke).map Outcome.verdict = some .admitted := by decide

/-- Without the carve-out, gating it on tenant state "would leave a suspended or pending tenant
unable to replace a stolen credential — locking the owner out at exactly the moment the mechanism
exists for". -/
@[req "API-7"]
theorem the_owner_is_locked_out_without_the_carve_out :
    (admit { Admission.current with maintenanceCarveOut := false } suspendedRevoke).map Outcome.verdict = some (.refused .suspended) := by decide

/-- `API-7`, added 2026-08-16: "**The abuse-statement write (`WIR-43`) is a maintenance action and
MUST remain reachable while suspended**". 5b is the step that would refuse it, and the assertion is
made there rather than on the whole pipeline because the withdrawn step-2 wording refuses it too —
one flip, one witness. -/
@[req "API-7"]
theorem the_statement_survives_the_suspension :
    stepFiveB Admission.current suspendedStatement = none := by decide

/-- Without it, "`SEC-45` names an unanswered notice as a reason to suspend, so without this the
operator's escalation for silence is what guarantees the silence". -/
@[req "API-7"]
theorem silence_is_guaranteed_without_the_statement_rule :
    stepFiveB { Admission.current with statementWhileSuspended := false } suspendedStatement =
      some .suspended := by decide

/-- `WIR-34`: the operator route answers `404` to a customer-authenticated request, "so their
existence is not customer-observable". -/
@[req "WIR-34"]
theorem the_operator_route_is_not_customer_observable :
    admit Admission.current customerHitsAnOperatorRoute =
      some { verdict := .refused .notFound, slotSpent := false } := by decide

/-- Without the split the same request is answered `authentication`, which is the one answer
`WIR-34` names and refuses: "MUST return `404` — never `authentication`". -/
@[req "WIR-34"]
theorem the_route_announces_itself_without_the_split :
    (admit { Admission.current with listenerSplit := false } customerHitsAnOperatorRoute).map Outcome.verdict = some (.refused .authentication) := by decide

/-- `API-43`'s allowlist, which exists because "`API-35` will not graduate a tenant until a payment
is credited, so an enrolment that cannot pay is a dead end": the pending tenant's deposit is
admitted and its create is not. -/
@[req "API-43"]
theorem the_pending_tenant_may_fund_itself_and_buy_nothing :
    admit Admission.current { freshCreate with verb := .deposit, tenant := .pending } =
        some { verdict := .admitted, slotSpent := false } ∧
      (admit Admission.current { freshCreate with tenant := .pending }).map Outcome.verdict = some (.refused .notActivated) := by decide

/-- `API-56`: "The recovery credential MAY revoke the spending token …; the spending token MUST NOT
be able to do either", and `API-55` confines the recovery credential to that one route. Neither
credential reaches the other's surface. -/
@[req "API-56"]
theorem neither_credential_reaches_the_other :
    (admit Admission.current { freshCreate with verb := .revoke }).map Outcome.verdict = some (.refused .authentication) ∧
      (admit Admission.current { freshCreate with principal := .recovery }).map Outcome.verdict = some (.refused .authentication) := by decide

/-- `SEC-39`'s "stated override path for a genuine incident", which `API-7` 5c makes the only
exemption that reaches this pipeline: the create standing at its limit is admitted while the
override is in force, and refused the moment it is not. Step 5c is pinned on for the second half,
which is `the_ceiling_refuses_the_create_at_its_limit`'s subject and not this one's. -/
@[req "SEC-39"]
theorem the_incident_override_admits_past_the_limit :
    (admit Admission.current { createAtCeiling with override := true }).map Outcome.verdict =
        some .admitted ∧
      (admit { Admission.current with ceilingStep := true } createAtCeiling).map Outcome.verdict =
        some (.refused .ceilingExceeded) := by decide

/-- The cell `API-5` does not decide, written out: an operator token without the admin flag on a
customer route. The header it would need "MUST be ignored rather than honoured for it", so the
request names no tenant and steps 2 and 5b have nothing to test; with the flag the same request is
an ordinary one. `the_one_undecided_cell` is the claim that this is the only such cell. -/
@[req "API-5"]
theorem a_non_admin_operator_on_a_customer_route_is_undecided :
    admit Admission.current { freshCreate with principal := .operator } = none ∧
      (admit Admission.current
        { freshCreate with principal := .operator, admin := true }).map Outcome.verdict =
          some .admitted := by decide

/-! ### `LDG-20`'s halt and `LDG-40`'s rate matrix -/

/-- The deposit under a failing solvency check: `API-7`'s row refuses it `halted` because "that
halt stops top-ups *first*, and minting a destination invites exactly the payment it forbids". -/
def haltedMint : Action := .caller .deposit

/-- Every action that reduces exposure, under the halt. -/
def exposureReducingUnderHalt : List (Option Tables.ErrorKind) :=
  (Action.all.filter Action.reducesExposure).map (underHalt Admission.current)

/-- The same actions under a rate outage, for a tenant in state `t` at the worker's re-check. -/
def exposureReducingWithoutRate (t : TenantState) : List RateAnswer :=
  (Action.all.filter Action.reducesExposure).map (underNoRate Admission.current t)

/-- An unsettled Lightning invoice on an unexpired deposit, once the halt is declared. -/
def unsettledUnexpiredInvoice : Bool :=
  destinationAfterHalt Admission.current .lightning false false

/-- `LDG-20`: "On failure the system MUST halt top-ups first", and the 2026-08-31 amendment reads
"halt top-ups" halts minting, and only minting. The mint is refused; money that arrives anyway is
credited on both rails, because "Refusing or holding an arrived payment is `LDG-43`'s forbidden
outcome" — and an HTLC that settles as the cancel lands is one of those arrivals. -/
@[req "LDG-20"]
theorem the_halt_refuses_the_mint_and_credits_the_arrival :
    underHalt Admission.current haltedMint = some .halted ∧
      creditArrival Admission.current .lightning = none ∧
      creditArrival Admission.current .onchain = none ∧
      arrivalIsCredited Admission.current .lightning true = true := by decide

/-- Without that amendment the halt is the wholesale one it claimed to be, and the stranger's
satoshis are refused with nothing that can return them. -/
@[req "LDG-20"]
theorem the_arrival_is_refused_without_the_amendment :
    creditArrival { Admission.current with haltMintsOnly := false } .lightning = some .halted := by
  decide

/-- `LDG-20`: "**Cancel unsettled Lightning invoices on unexpired deposits.**" The settled one is
not cancelled — "An HTLC that settles concurrently with the cancel **was** received and MUST be
credited" — the expired one needs nothing, and the on-chain address stays payable, since the
deployment MUST "**State that the on-chain rail cannot be halted**". -/
@[req "LDG-20"]
theorem the_halt_closes_the_unsettled_invoice_and_nothing_else :
    unsettledUnexpiredInvoice = false ∧
      destinationAfterHalt Admission.current .lightning true false = true ∧
      destinationAfterHalt Admission.current .lightning false true = true ∧
      destinationAfterHalt Admission.current .onchain false false = true := by decide

/-- Without the cancellation "the float keeps growing during a declared insolvency, from
destinations issued before it, and the requirement claimed a protection it could not deliver". -/
@[req "LDG-20"]
theorem the_float_keeps_growing_without_the_cancellation :
    destinationAfterHalt { Admission.current with cancelUnsettledInvoices := false } .lightning
      false false = true := by decide

/-- `LDG-20`: "The operations that *reduce* exposure MUST never be gated by the check that fires
because exposure is too high" — over every such action, while the purchase beside them is refused.
-/
@[req "LDG-20"]
theorem nothing_that_reduces_exposure_is_halted :
    exposureReducingUnderHalt.all (· == none) = true ∧
      underHalt Admission.current (.caller .create) = some .halted := by decide

/-- Without the exemption the halt reaches the delete, the release, the retry, the operator's
suspension and the sweep's own cancellation — "refusing them because exposure is too high is the
failure `LDG-20` already forbids". -/
@[req "LDG-20"]
theorem the_halt_reaches_the_delete_without_the_exemption :
    underHalt { Admission.current with exposureExemptUnderHalt := false } (.caller .deleteMachine) =
        some .halted ∧
      underHalt { Admission.current with exposureExemptUnderHalt := false } .fundingCancellation =
        some .halted := by decide

/-- `LDG-40`'s matrix with no rate. No action that reduces exposure halts or fails closed,
whatever the tenant's state: the sweep "MUST route no machine priced in that currency"; a system
cancellation waits where its tenant is not suspended at the re-check and continues where it is,
whichever reason it was enqueued under, and past the deadline the wait is over; the caller's
delete continues. The create halts "priced at an unknown rate", the extension halts with it,
re-derivation halts, the solvency check "MUST continue over the terms it can value", and the
meter runs native (`LDG-64`). The solvency conjunct checks the row, not a monetary calculation
or whole-pool solvency. Its separate proof gives the guard's negative control a specific diagnostic.

Until 2026-10-02 the exposure-reducing conjunct was that every exposure-reducing action's answer is
`continues`; it is weakened to "neither `halts` nor `failsClosed`", and no longer says that each
of them continues. The wait forced that — `LDG-40`'s sweep row has "a funding cancellation
already queued waits as `OPS-41` orders" — and the exact answers are pinned by the conjuncts
beside it and by `exposure_reducing_waits_or_continues_without_a_rate`. Then the cancellations'
conjuncts were re-keyed with `underNoRate`: they pinned an answer per reason — a funding
cancellation waits, a suspension's continues — and pin one per tenant state now, each reason
under every state, because `OPS-41`'s exemption is "keyed on the tenant's current state, not on
the reason the operation was enqueued under". And the statement was strengthened to what the
first paragraph says: it pins each cancellation under every tenant state, and the wait's end for
every cell that waits, where it pinned the wait's end for the funding and the bound's
cancellation, with no tenant state. -/
@[req "LDG-40"]
theorem the_rate_matrix_halts_the_purchase_and_nothing_else :
    (∀ t, underNoRate Admission.current t .solvencyCheck = .continues) ∧
    (∀ t, (exposureReducingWithoutRate t).all (fun a => a != .halts && a != .failsClosed)) ∧
      (∀ t, underNoRate Admission.current t .exhaustionSweep = .routesNothing) ∧
      underNoRate Admission.current .pending .fundingCancellation = .waits ∧
      underNoRate Admission.current .pending .suspensionCancellation = .waits ∧
      underNoRate Admission.current .pending .boundCancellation = .waits ∧
      underNoRate Admission.current .active .fundingCancellation = .waits ∧
      underNoRate Admission.current .active .suspensionCancellation = .waits ∧
      underNoRate Admission.current .active .boundCancellation = .waits ∧
      underNoRate Admission.current .suspended .fundingCancellation = .continues ∧
      underNoRate Admission.current .suspended .suspensionCancellation = .continues ∧
      underNoRate Admission.current .suspended .boundCancellation = .continues ∧
      (underNoRate Admission.current .pending .fundingCancellation).atTheBound = .continues ∧
      (underNoRate Admission.current .pending .suspensionCancellation).atTheBound = .continues ∧
      (underNoRate Admission.current .pending .boundCancellation).atTheBound = .continues ∧
      (underNoRate Admission.current .active .fundingCancellation).atTheBound = .continues ∧
      (underNoRate Admission.current .active .suspensionCancellation).atTheBound = .continues ∧
      (underNoRate Admission.current .active .boundCancellation).atTheBound = .continues ∧
      (∀ t, underNoRate Admission.current t (.caller .deleteMachine) = .continues ∧
        underNoRate Admission.current t (.caller .create) = .halts ∧
        underNoRate Admission.current t (.caller .extendRunway) = .halts ∧
        underNoRate Admission.current t .rederivation = .halts ∧
        underNoRate Admission.current t .metering = .metersNative) := by
  constructor <;> decide

/-- `LDG-31`'s partition, including the old full-cost-on-entry trap. -/
def nativeClampTrace (g : Ledger.Guards) := Ledger.nativeSplit g 70 100 30

@[req "LDG-31"]
theorem native_clamp_counts_cost_once :
    nativeClampTrace Ledger.current = (21, 49) := by decide

@[req "LDG-31"]
theorem without_native_split_cost_counts_twice :
    nativeClampTrace { Ledger.current with nativeCostSplit := false } = (70, 49) := by decide

/-- The rich tail retains resource, pool and rate refusals together. -/
def fencedHaltedNoRate (g : Admission.Guards) :=
  purchaseTail g false .healthy true false true true false true true true

/-- A create without its ordering declaration, with an otherwise clean tail except for balance.
These inputs make the tail's answer independent of every unrelated guard. -/
def undeclaredOrderingCreate (g : Admission.Guards) :=
  createPurchaseTail g false .healthy true false false true false false true

/-- Step 5d, added 2026-10-22 (`pv-p3k`), stops this create before any tail collection. -/
@[req "API-7"]
theorem undeclared_ordering_is_unsupported_before_the_tail :
    undeclaredOrderingCreate Admission.current =
      { refusal := some .unsupported, tail := none } := by decide

/-- Without step 5d the same create reaches the purchase tail and its balance refusal. -/
@[req "API-7"]
theorem undeclared_ordering_reaches_the_tail_without_the_step :
    undeclaredOrderingCreate { Admission.current with orderingCapabilityGuard := false } =
      { refusal := none, tail := some { refusals := [.balance], notChecked := [] } } := by decide

/-- An otherwise clean stale create; neutral inputs isolate the age control from every other
Admission guard mutation. The same snapshot is used in both guard positions. -/
def staleListingCreate (g : Admission.Guards) :=
  createAdmission g true .healthy true false false true true false false 11 10

@[req "API-7"]
theorem stale_listing_refused_with_age_guard :
    staleListingCreate Admission.current =
      { refusal := some .provider, tail := some { refusals := [], notChecked := [] } } ∧
    createAdmissionRetryable (staleListingCreate Admission.current) = some true := by decide

@[req "API-7"]
theorem stale_listing_admitted_without_age_guard :
    staleListingCreate { Admission.current with listingAgeGuard := false } =
      { refusal := none, tail := some { refusals := [], notChecked := [] } } := by decide

/-- All relevant guards are fixed here so the preservation fixtures are independent of each
CI mutation of `current`, including the age field. -/
def listingFixtureGuards : Admission.Guards :=
  { Admission.current with listingAgeGuard := true, orderingCapabilityGuard := true, richTailCollection := true, offerSaleGuard := true, channelClosureGuard := true }

def staleUnhealthyCreate (account : AccountStatus.Status) :=
  createAdmission listingFixtureGuards true account true false false true true true true 11 10

@[req "API-7"]
theorem stale_unhealthy_accounts_keep_collection :
    staleUnhealthyCreate .accountUnreachable =
      { refusal := none, tail := some { refusals := [.accountRecoverable], notChecked := [(.commitmentCap, .unhealthy), (.balance, .unhealthy)] } } ∧
    staleUnhealthyCreate .credentialsRejected = staleUnhealthyCreate .accountUnreachable ∧
    staleUnhealthyCreate .terminated =
      { refusal := none, tail := some { refusals := [.accountTerminated], notChecked := [(.commitmentCap, .unhealthy), (.balance, .unhealthy)] } } ∧
    createAdmissionRetryable (staleUnhealthyCreate .accountUnreachable) = some true ∧
    createAdmissionRetryable (staleUnhealthyCreate .credentialsRejected) = some true ∧
    createAdmissionRetryable (staleUnhealthyCreate .terminated) = some false := by decide

@[req "API-7"]
theorem stale_healthy_accounts_keep_refusals :
    createAdmission listingFixtureGuards true .healthy true false true false true true true 11 10 =
      { refusal := none, tail := some { refusals := [.solvency, .rate], notChecked := [(.commitmentCap, .noRate), (.balance, .noRate)] } } ∧
    createAdmission listingFixtureGuards true .healthy true false false true true true true 11 10 =
      { refusal := none, tail := some { refusals := [.cap, .balance], notChecked := [] } } ∧
    createAdmission listingFixtureGuards true .healthy true true false true true false false 11 10 =
      { refusal := none, tail := some { refusals := [.channelClosed], notChecked := [] } } := by decide

/-- Missing listing supplies the existing absent-offer verdict. Zero is an unused age argument,
not a timestamp fact about an absent row. A present stale listing missing the offer is checked too. -/
@[req "API-7"]
theorem missing_listing_keeps_offer_refusal :
    createAdmission listingFixtureGuards true .healthy false false false true true true true 0 10 =
      { refusal := none, tail := some { refusals := [.offerNotSellable], notChecked := [(.commitmentCap, .unsellable), (.balance, .unsellable)] } } ∧
    createAdmission listingFixtureGuards true .healthy false false false true true true true 11 10 =
      { refusal := none, tail := some { refusals := [.offerNotSellable], notChecked := [(.commitmentCap, .unsellable), (.balance, .unsellable)] } } := by decide

@[req "API-7"]
theorem listing_age_equality_keeps_clean_create :
    createAdmission listingFixtureGuards true .healthy true false false true true false false 10 10 =
      { refusal := none, tail := some { refusals := [], notChecked := [] } } := by decide

@[req "API-7"]
theorem rich_tail_retains_every_refusal :
    (fencedHaltedNoRate Admission.current).refusals = [.fence, .solvency, .rate] := by decide

@[req "API-7"]
theorem without_collection_only_the_headline_remains :
    (fencedHaltedNoRate { Admission.current with richTailCollection := false }).refusals =
      [.fence] := by decide

/-- `ADR-0039`'s sale guard rejects a remembered unsellable offer, withholds its price checks,
and still collects the independent solvency and unavailable-rate refusals. -/
def unsellableCreate (g : Admission.Guards) :=
  purchaseTail { g with richTailCollection := true }
    true .accountUnreachable false false false true false true true true

@[req "API-7"]
theorem unsellable_offer_is_refused_with_independent_faults :
    (unsellableCreate Admission.current).refusals =
      [.accountRecoverable, .offerNotSellable, .solvency, .rate] ∧
    (unsellableCreate Admission.current).notChecked =
      [(.commitmentCap, .unhealthy), (.commitmentCap, .unsellable),
       (.commitmentCap, .noRate), (.balance, .unhealthy),
       (.balance, .unsellable), (.balance, .noRate)] ∧
    Admission.envelopeRetryable (unsellableCreate Admission.current) = false := by decide

@[req "API-7"]
theorem without_sale_guard_unsellable_offer_is_admitted :
    (purchaseTail { Admission.current with offerSaleGuard := false }
      true .healthy false false false false true true false false).refusals = [] := by decide

/-- Pin unrelated tail guards so a cancellation guard mutation refutes only its own witness. -/
def cancellationTailGuards (g : Admission.Guards) : Admission.Guards :=
  { g with richTailCollection := true, offerSaleGuard := true, channelClosureGuard := true }

/-- An otherwise clean create, with both priced checks present and the computed sale input. -/
def cancellationCreate (g : Admission.Guards) (descriptor offer : Option Nat) :=
  purchaseTailForOffer g true .healthy true descriptor offer 10
    false false false true true false false

def cancellationCreateAdmitted (g : Admission.Guards) (descriptor offer : Option Nat) :=
  tailAdmittedForOffer g true .healthy true descriptor offer 10
    false false false true true false false

/-- The no-declaration pair holds the future-bound guard enabled in both settings. -/
def declarationSaleGuards (g : Admission.Guards) : Admission.Guards :=
  { cancellationTailGuards g with cancellationFutureGuard := true }

@[req "PRV-31"]
theorem missing_cancellation_bounds_refused :
    (cancellationCreate (declarationSaleGuards Admission.current) none none).refusals =
      [.offerNotSellable] ∧
    (cancellationCreate (declarationSaleGuards Admission.current) none none).notChecked =
      [(.commitmentCap, .unsellable), (.balance, .unsellable)] ∧
    cancellationCreateAdmitted (declarationSaleGuards Admission.current) none none = false := by decide

@[req "PRV-31"]
theorem without_declaration_guard_missing_bounds_admitted :
    (cancellationCreate (declarationSaleGuards
      { Admission.current with cancellationDeclarationGuard := false }) none none).refusals = [] ∧
    cancellationCreateAdmitted (declarationSaleGuards
      { Admission.current with cancellationDeclarationGuard := false }) none none = true := by decide

/-- The future-bound pair holds the declaration guard enabled in both settings. -/
def futureSaleGuards (g : Admission.Guards) : Admission.Guards :=
  { cancellationTailGuards g with cancellationDeclarationGuard := true }

@[req "PRV-31"]
theorem either_future_cancellation_bound_refused :
    (cancellationCreate (futureSaleGuards Admission.current) (some 11) (some 10)).refusals =
      [.offerNotSellable] ∧
    (cancellationCreate (futureSaleGuards Admission.current) (some 10) (some 11)).refusals =
      [.offerNotSellable] ∧
    (cancellationCreate (futureSaleGuards Admission.current) (some 11) (some 10)).notChecked =
      [(.commitmentCap, .unsellable), (.balance, .unsellable)] ∧
    (cancellationCreate (futureSaleGuards Admission.current) (some 10) (some 11)).notChecked =
      [(.commitmentCap, .unsellable), (.balance, .unsellable)] ∧
    cancellationCreateAdmitted (futureSaleGuards Admission.current) (some 11) (some 10) = false ∧
    cancellationCreateAdmitted (futureSaleGuards Admission.current) (some 10) (some 11) = false := by decide

@[req "PRV-31"]
theorem without_future_guard_either_future_bound_admitted :
    (cancellationCreate (futureSaleGuards
      { Admission.current with cancellationFutureGuard := false }) (some 11) (some 10)).refusals = [] ∧
    (cancellationCreate (futureSaleGuards
      { Admission.current with cancellationFutureGuard := false }) (some 10) (some 11)).refusals = [] ∧
    cancellationCreateAdmitted (futureSaleGuards
      { Admission.current with cancellationFutureGuard := false }) (some 11) (some 10) = true ∧
    cancellationCreateAdmitted (futureSaleGuards
      { Admission.current with cancellationFutureGuard := false }) (some 10) (some 11) = true := by decide

/-- `PRV-31` says "The bound is declared in the descriptor's `cancellation_bound` (`PRV-44`),
or reported on the offer." Equality with today is admitted from both sources together, and from
either source alone. -/
@[req "PRV-31"]
theorem today_cancellation_bounds_admitted :
    (cancellationCreate (cancellationTailGuards Admission.current) (some 10) (some 10)).refusals = [] ∧
    cancellationCreateAdmitted (cancellationTailGuards Admission.current) (some 10) (some 10) = true ∧
    (cancellationCreate (cancellationTailGuards Admission.current) (some 10) none).refusals = [] ∧
    cancellationCreateAdmitted (cancellationTailGuards Admission.current) (some 10) none = true ∧
    (cancellationCreate (cancellationTailGuards Admission.current) none (some 10)).refusals = [] ∧
    cancellationCreateAdmitted (cancellationTailGuards Admission.current) none (some 10) = true := by decide

/-- The create-only channel closure takes its own place between the offer and solvency.
Its Boolean is the named account/channel snapshot; isolation and expiry remain conformance. -/
def closedChannelCreate (g : Admission.Guards) :=
  purchaseTail { g with richTailCollection := true, offerSaleGuard := true, channelClosureGuard := true }
    true .accountUnreachable false true false true false true true true

@[req "API-7"]
theorem closed_channel_retains_all_refusals :
    (closedChannelCreate Admission.current).refusals =
      [.accountRecoverable, .offerNotSellable, .channelClosed, .solvency, .rate] ∧
    Admission.envelopeRetryable (closedChannelCreate Admission.current) = false := by decide

def channelOnly (g : Admission.Guards) :=
  purchaseTail g true .healthy true true false false true false false false

@[req "API-7"]
theorem without_channel_guard_closed_create_is_admitted :
    (channelOnly { Admission.current with channelClosureGuard := false }).refusals = [] := by decide

@[req "API-7"]
theorem channel_guard_refuses_closed_create :
    (channelOnly Admission.current).refusals = [.channelClosed] := by decide

/-- Complete short, incomplete pass, complete pass: `LDG-40`'s halt transition. -/
def incompletePassingTrace (g : Admission.Guards) : Bool :=
  nextHalt g (nextHalt g false true true) false false

@[req "LDG-40"]
theorem incomplete_pass_keeps_the_halt :
    incompletePassingTrace Admission.current = true := by decide

@[req "LDG-40"]
theorem without_the_guard_omission_lifts_the_halt :
    incompletePassingTrace { Admission.current with completeCheckToLift := false } = false := by
  decide

@[req "LDG-40"]
theorem complete_pass_ends_the_trace :
    nextHalt Admission.current (incompletePassingTrace Admission.current) true false = false := by
  decide

/-- A create, an extension and a mint at 1601, under a maximum age of 600. -/
def checkAgeAnswers (g : Admission.Guards) (checkedAt : Option Nat) : List (Option ErrorKind) :=
  [.caller .create, .caller .extendRunway, haltedMint].map (underCheckAge g checkedAt 600 1601)

/-- `LDG-40`: "Where that time is older than the maximum age of the solvency check (`OVR-19`), or
there is none", all three are refused. A check that started at 1000 and counted only now is too old
as well, and one that started at 1001 ends the refusal. -/
@[req "LDG-40"]
theorem old_check_refuses_sales :
    checkAgeAnswers Admission.current none = [some .halted, some .halted, some .halted] ∧
    checkAgeAnswers Admission.current (checkedAtAfter (some 900) true 1000) =
      [some .halted, some .halted, some .halted] ∧
    checkAgeAnswers Admission.current (checkedAtAfter (some 900) true 1001) = [none, none, none] := by
  decide

/-- Without the guard a check that stopped long ago, or never ran, keeps every sale open. -/
@[req "LDG-40"]
theorem old_check_sells_without_the_age_guard :
    let old := { Admission.current with checkAgeGuard := false }
    checkAgeAnswers old none = [none, none, none] ∧
    checkAgeAnswers old (some 0) = [none, none, none] := by decide

/-- Under the row `LDG-40`'s 2026-10-02 note withdrew, "**the exhaustion sweep** (MUST continue:
it reduces exposure)", the sweep goes on routing with no rate — the note: "Continuing cancelled
machines whose stored date passed during the outage". Stated over every tenant state, which
the matrix gained with its tenant-state argument (`underNoRate`): the withdrawn row keys the sweep
on no tenant, and `only_a_system_cancellation_reads_the_tenant_state` proves the sweep's row reads
none. -/
@[req "LDG-40"]
theorem the_sweep_continues_without_its_row :
    ∀ t, underNoRate { Admission.current with sweepRoutesNothingWithoutRate := false } t
      .exhaustionSweep = .continues := by decide

/-- `LDG-40`'s withdrawn 2026-10-03 row, "**the solvency check** (MUST fail closed)",
returns when its guard is disabled. This is the historical policy, not a computed shortfall. -/
@[req "LDG-40"]
theorem the_solvency_check_fails_closed_without_its_row :
    ∀ t, underNoRate { Admission.current with solvencyUsesValuedTerms := false } t
      .solvencyCheck = .failsClosed := by decide

/-- `LDG-59`: "a USD quorum loss halts nothing priced in EUR". -/
@[req "LDG-59"]
theorem a_usd_outage_halts_nothing_priced_in_eur :
    rateAvailableFor (· == .usd) .eur = true ∧ rateAvailableFor (· == .usd) .usd = false := by
  decide

end Admission

/-! ## The provider account status

`SEC-46`'s table over `STO-47`'s states. `ci.yml`'s control flips `AccountStatus.current`'s
field and expects the witness below red. -/

section AccountStatus
open Provisiond.AccountStatus

/-- `SEC-46`'s amendment of 2026-08-13. With it, no retained row releases: the
`credentials_rejected` row is "**Retained** — losing the key is not losing the servers", and the
`account_unreachable` row "**Retained** — the machines are almost certainly still running and still
billing". Without it both release, which is the rule `SEC-46` read until 2026-08-13: "When a
provider account is lost, the affected tenants' **commitments MUST be closed and their reserved
satoshis returned to available balance** (`LDG-32`)". -/
@[req "SEC-46"]
theorem retained_until_terminated_witness :
    let before := { AccountStatus.current with retainUnlessTerminated := false }
    release AccountStatus.current .credentialsRejected = false ∧
    release AccountStatus.current .accountUnreachable = false ∧
    release before .credentialsRejected = true ∧ release before .accountUnreachable = true := by
  decide

end AccountStatus

/-- Minutes: observed at 14:00, accepted at 14:10 during an ongoing outage.
The selector is queried at 14:05, after observation and before acceptance. -/
def delayedAcceptanceTrace (g : Rate.Guards) : Option Nat :=
  Rate.rateAt g [⟨some 100, some ⟨100, 840, 60⟩, 850⟩] 845

@[req "LDG-58"]
theorem delayed_acceptance_preserves_outage :
    delayedAcceptanceTrace Rate.current = none := by decide

@[req "LDG-58"]
theorem observation_boundary_rewrites_outage :
    delayedAcceptanceTrace { Rate.current with acceptanceBoundary := false } = some 100 := by decide

/-- A live row accepted at 20 from an observation at 0, and a thin one accepted at 100 from one at
10. Dated by the observations, the thin row hides the live one from 10 on, so there is no rate from
15 to 30, and yet the replayed start differs between the two instants. -/
@[req "STO-37"]
theorem observation_boundary_moves_the_start :
    let history : List Rate.AcceptedPass := [⟨none, some ⟨100, 10, 60⟩, 100⟩, ⟨some 100, some ⟨100, 0, 60⟩, 20⟩]
    (List.range 15).all (fun i =>
      Rate.rateAt { Rate.current with acceptanceBoundary := false } history (15 + i) == none) = true ∧
    Rate.outageStart history 15 = none ∧ Rate.outageStart history 30 = some 30 := by decide

/-- A pass at 1000 under a bound of 120, with quotes dated 910, 990 and 1000, one with no time and
one as old as the bound: its row, stamped as the guards say, and accepted at once. -/
def agedQuoteRow (g : Rate.Guards) : Rate.AcceptedPass :=
  ⟨some 100, some ⟨100, 1000, Rate.stampedBound g 120 1000
    (Rate.countedQuotes 120 1000 [some 910, some 990, some 1000, none, some 880])⟩, 1000⟩

/-- `LDG-59`: "no rate is used once a quote that its newest observation counted has reached the
bound". The quote of 910 reaches it at 1030, which is then the outage's start. -/
@[req "LDG-59"]
theorem oldest_quote_ends_the_rate :
    Rate.rate (agedQuoteRow Rate.current) 1029 = some 100 ∧
    Rate.rate (agedQuoteRow Rate.current) 1030 = none ∧
    Rate.outageStart [agedQuoteRow Rate.current] 1200 = some 1030 := by decide

/-- The stamp until 2026-12-27, "the whole bound in force": the quote of 910 is still in use at
1119, 209 old under a bound of 120. -/
@[req "LDG-59"]
theorem whole_bound_outlives_its_quotes :
    let old := { Rate.current with stampFromOldestQuote := false }
    Rate.rate (agedQuoteRow old) 1030 = some 100 ∧ Rate.rate (agedQuoteRow old) 1119 = some 100 := by
  decide

/-- An outage with no stored row and a maximum of 360, for a machine last charged through 600: its
deadline read at `now`, after what the meter wrote in between. -/
def lostHistoryDeadline (g : Rate.Guards) (writes : List Rate.DarkWrite) (now : Nat) : Option Nat :=
  Rate.deadline g [] (some (writes.foldl (Rate.Meter.write g) ⟨600, none, none⟩)) 360 now

/-- `LDG-64` counts "from the machine's last charged instant where that history gives no start".
Two postings, an exit and a re-entry move the mark to 840 and the deadline not at all. -/
@[req "LDG-64"]
theorem lost_history_counts_from_the_last_charge :
    lostHistoryDeadline Rate.current [] 700 = some 960 ∧
    lostHistoryDeadline Rate.current [.posting 720, .posting 780, .exit 810, .seed 840] 900 =
      some 960 := by decide

/-- Without that rule the outage has no start and no deadline, and the bound cancels nobody. -/
@[req "LDG-64"]
theorem lost_history_cancels_nobody_without_the_last_charge :
    lostHistoryDeadline { Rate.current with startFromLastCharge := false } [] 700 = none := by decide

/-- The same machine through an outage that a return ended at 690, before any later charge. Then the
history was lost and the rate with it. `during` is what the meter wrote in the outage that ended,
`after` what it wrote since. Its deadline read at `now`. `startFromLastCharge` is pinned, because the
deadline needs it too. -/
def endedOutageDeadline (g : Rate.Guards) (during after : List Rate.DarkWrite) (now : Nat) :
    Option Nat :=
  let g := { g with startFromLastCharge := true }
  let before := (during.foldl (Rate.Meter.write g) ⟨600, none, none⟩).returned 690
  Rate.deadline g [] (some (after.foldl (Rate.Meter.write g) before)) 360 now

/-- `LDG-64`: "A row of an outage that has ended never gives the start". For a machine that ran through
the return the start is 690, the end of the window the return closed, before the next posting and
after it. A machine that stopped at 670 keeps that as its window's end, so the start is 670 until it
runs again at 700, and 700 from then on. -/
@[req "LDG-64"]
theorem ended_row_gives_no_start :
    endedOutageDeadline Rate.current [.posting 660] [] 695 = some 1050 ∧
    endedOutageDeadline Rate.current [.posting 660] [.posting 720, .posting 780] 800 = some 1050 ∧
    endedOutageDeadline Rate.current [.posting 660, .exit 670] [] 695 = some 1030 ∧
    endedOutageDeadline Rate.current [.posting 660, .exit 670] [.seed 700] 710 = some 1060 ∧
    endedOutageDeadline Rate.current [.posting 660, .exit 670] [.seed 700, .posting 720] 800 =
      some 1060 := by decide

/-- Without the rule the ended outage's row, from 600, gives the start of the next one, and both
machines are cancelled early, at 960. -/
@[req "LDG-64"]
theorem ended_row_cancels_early_without_the_rule :
    let old := { Rate.current with endedRowGivesNoStart := false }
    endedOutageDeadline old [.posting 660] [] 695 = some 960 ∧
    endedOutageDeadline old [.posting 660] [.posting 720] 800 = some 960 ∧
    endedOutageDeadline old [.posting 660, .exit 670] [.seed 700, .posting 720] 800 = some 960 := by
  decide

/-- Expired evidence never yields a fictional returned interval; equal timestamps retain
acceptance order, and a transaction clock rollback is clamped. These snapshots do not prove
construction of a database history, its retention, or replay of subject meter rows. -/
@[req "LDG-58"]
theorem accepted_boundary_cases :
    Rate.rateAt Rate.current [⟨some 100, some ⟨100, 840, 60⟩, 905⟩] 905 = none ∧
    Rate.rateAt Rate.current [⟨none, some ⟨100, 840, 60⟩, 850⟩,
      ⟨some 100, some ⟨100, 839, 60⟩, 850⟩] 850 = none ∧
    Rate.acceptanceTime 845 850 = 850 := by decide

section ProviderTraffic
open Provisiond.ProviderTraffic

def freshObservation : Cache := ⟨some 100, 1, true⟩
def freshClaim (g : ProviderTraffic.Guards) : Cache :=
  claimRefresh { g with checkAtClaim := true, preserveAge := true } 60 110 none true freshObservation

def ageClaim (g : ProviderTraffic.Guards) : Cache :=
  claimRefresh { g with reuseFresh := true, checkAtClaim := true } 60 110 none true freshObservation

@[req "DOM-8"]
theorem fresh_refresh_has_no_call : (freshClaim ProviderTraffic.current).reads = 1 := by decide
@[req "DOM-8"]
theorem without_reuse_fresh_refresh_calls :
    (freshClaim { ProviderTraffic.current with reuseFresh := false }).reads = 2 := by decide

@[req "DOM-8"]
theorem cache_answer_does_not_rejuvenate :
    (ageClaim ProviderTraffic.current).observed = some 100 := by decide
@[req "DOM-8"]
theorem without_age_guard_cache_rejuvenates :
    (ageClaim { ProviderTraffic.current with preserveAge := false }).observed = some 110 := by decide

/-- Every request queued with no observation; only the row at each claim learns the last read. -/
def queuedRefreshes (g : ProviderTraffic.Guards) : Cache :=
  [100, 110, 120].foldl (fun s now => claimRefresh { g with reuseFresh := true, preserveAge := true } 60 now none true s) {}

@[req "DOM-8"]
theorem queued_refreshes_share_one_read :
    (queuedRefreshes ProviderTraffic.current).reads = 1 ∧
    (queuedRefreshes ProviderTraffic.current).observed = some 100 := by decide
@[req "DOM-8"]
theorem enqueue_check_spends_three_reads :
    (queuedRefreshes { ProviderTraffic.current with checkAtClaim := false }).reads = 3 := by decide

/-- A stale observed row, a failed read, then a fresh operation while tenant capacity permits.
The caller gets failure on each failed read, never success from an invented observation. -/
def failedRefreshes (g : ProviderTraffic.Guards) : Cache × Cache :=
  let g := { g with reuseFresh := true, checkAtClaim := true, preserveAge := true }
  let first := claimRefresh g 60 100 (some 0) false ⟨some 0, 0, false⟩
  (first, claimRefresh g 60 101 (some 0) false first)

@[req "DOM-8"]
theorem failed_refresh_can_read_again :
    failedRefreshes ProviderTraffic.current =
      (⟨some 0, 1, false⟩, ⟨some 0, 2, false⟩) := by decide
@[req "DOM-8"]
theorem counting_failures_hides_the_next_failure :
    (failedRefreshes { ProviderTraffic.current with successfulOnly := false }).2 =
      ⟨some 100, 1, true⟩ := by decide

@[req "DOM-8"]
theorem stale_and_unobserved_read :
    (claimRefresh ProviderTraffic.current 60 160 none true freshObservation).reads = 2 ∧
    (claimRefresh ProviderTraffic.current 60 0 none true {}).reads = 1 := by decide

/-- A complete pass observes a present machine at 100. The next sweep is due at 120;
the claim at 110 is inside the validated window. Listing success, pass completion and
claim timing are inputs; the witness proves local reuse, not scheduler reliability. -/
def sweepRefresh (g : ProviderTraffic.Guards) : Option Cache :=
  let g := { g with reuseFresh := true, checkAtClaim := true, preserveAge := true, successfulOnly := true }
  if validFreshness g 40 20 then
    some (claimRefresh g 40 110 none true (sweepPresent g 100 {}))
  else none

@[req "OPS-32"]
theorem sweep_observation_answers_refresh :
    (sweepRefresh ProviderTraffic.current).map Cache.reads = some 0 ∧
    (sweepRefresh ProviderTraffic.current).map Cache.observed = some (some 100) := by decide
@[req "OPS-32"]
theorem without_present_write_refresh_reads :
    (sweepRefresh { ProviderTraffic.current with sweepWritesPresent := false }).map Cache.reads =
      some 1 := by decide

/-- A five-unit window expires before the next twenty-unit sweep. Startup rejects that
configuration; if the validation guard is removed, it is admitted and a claim at 110 reads. -/
def shortWindowValidation (g : ProviderTraffic.Guards) : Bool := validFreshness g 5 20

/-- The old one-sweep minimum admits a claim exactly at the next sweep boundary,
before that sweep has written its observation. The strict freshness age test then reads.
Twice the interval keeps that prior observation fresh at this ordering boundary. -/
def freshnessBoundGuards : ProviderTraffic.Guards :=
  { ProviderTraffic.current with reuseFresh := true, checkAtClaim := true, preserveAge := true, successfulOnly := true, sweepWritesPresent := true, windowAtLeastTwoSweeps := true }

@[req "DOM-8"]
theorem two_sweep_minimum_boundary :
    validFreshness freshnessBoundGuards 20 20 = false ∧
    validFreshness freshnessBoundGuards 39 20 = false ∧
    validFreshness freshnessBoundGuards 40 20 = true ∧
    validFreshness freshnessBoundGuards 41 20 = true ∧
    validFreshness freshnessBoundGuards 0 20 = false ∧
    validFreshness freshnessBoundGuards 40 0 = false ∧
    (claimRefresh freshnessBoundGuards 20 120 none true
      (sweepPresent freshnessBoundGuards 100 {})).reads = 1 ∧
    (claimRefresh freshnessBoundGuards 40 120 none true
      (sweepPresent freshnessBoundGuards 100 {})).reads = 0 := by decide
def shortWindowRefresh : Cache :=
  claimRefresh ProviderTraffic.current 5 110 none true
    (sweepPresent ProviderTraffic.current 100 {})

@[req "DOM-8"]
theorem short_window_is_rejected_and_loses_reuse :
    shortWindowValidation ProviderTraffic.current = false ∧
    shortWindowRefresh.reads = 1 := by decide
@[req "DOM-8"]
theorem without_window_guard_accepts_bad_window :
    shortWindowValidation { ProviderTraffic.current with windowAtLeastTwoSweeps := false } = true := by decide

def establishedPtr : Option Ptr := some ⟨"host.example", true⟩
def establishedPtrNoop (g : ProviderTraffic.Guards) : Bool :=
  ptrNoop { g with establishedOnly := true } establishedPtr "host.example"
@[req "PRV-25"]
theorem identical_ptr_is_local :
    establishedPtrNoop ProviderTraffic.current = true := by decide
@[req "PRV-25"]
theorem without_ptr_noop_identical_ptr_calls :
    establishedPtrNoop { ProviderTraffic.current with reverseDnsNoop := false } = false := by decide

/-- A differing dispatched write made the old value uncertain. Asking for the old value
must reach the provider, even though its text remains in the invalidated entry. -/
def invalidatedPtr : Option Ptr :=
  beforePtrDispatch { ProviderTraffic.current with invalidatePtr := true } establishedPtr

def uncertainPtrNoop (g : ProviderTraffic.Guards) : Bool :=
  ptrNoop { g with reverseDnsNoop := true } invalidatedPtr "host.example"
@[req "PRV-25"]
theorem uncertain_ptr_is_not_equality :
    uncertainPtrNoop ProviderTraffic.current = false ∧
    ptrNoop ProviderTraffic.current none "host.example" = false := by decide
@[req "PRV-25"]
theorem without_evidence_guard_old_ptr_falsely_succeeds :
    uncertainPtrNoop { ProviderTraffic.current with establishedOnly := false } = true := by decide

def ptrAfterDifferingDispatch (g : ProviderTraffic.Guards) : Bool :=
  ptrNoop { g with reverseDnsNoop := true, establishedOnly := true }
    (beforePtrDispatch g establishedPtr) "host.example"
@[req "PRV-25"]
theorem differing_dispatch_invalidates_ptr :
    ptrAfterDifferingDispatch ProviderTraffic.current = false := by decide
@[req "PRV-25"]
theorem missing_invalidation_falsely_succeeds :
    ptrAfterDifferingDispatch { ProviderTraffic.current with invalidatePtr := false } = true := by decide

def reverseDnsAdmission (g : Admission.Guards) : Option Admission.Outcome :=
  Admission.admit { g with ceilingStep := true }
    { freshCreate with verb := .reverseDns, atCeiling := true }

@[req "SEC-39"]
theorem reverse_dns_ceiling_reaches_pipeline :
    reverseDnsAdmission Admission.current =
      some { verdict := .refused .ceilingExceeded, slotSpent := false } ∧
    (Admission.admit Admission.current { freshCreate with verb := .refresh, atCeiling := true }).map
      Admission.Outcome.verdict = some .admitted := by decide
@[req "SEC-39"]
theorem without_reverse_dns_ceiling_pipeline_admits :
    (reverseDnsAdmission { Admission.current with reverseDnsCeiling := false }).map
      Admission.Outcome.verdict = some .admitted := by decide

end ProviderTraffic

/-- The same queued row and generation mismatch, evaluated with the shipped check. -/
@[req "OPS-50"]
theorem superseded_claim_refused :
    Claim.engineStep Claim.currentGenerationCheck 7 8 .idle
      ⟨.queued, ⟨0⟩, 0, 0, none⟩ (.committed true) =
      (⟨.queued, ⟨0⟩, 0, 0, none⟩, .exited) := by decide +kernel

/-- With the generation check removed, that same engine claims a queued operation after the
advance; its row changes and it holds the new claim number. -/
@[req "OPS-50"]
theorem superseded_commits_without_check :
    Claim.engineStep false 7 8 .idle
      ⟨.queued, ⟨0⟩, 0, 0, none⟩ (.committed true) =
      (⟨.running, ⟨1⟩, 0, 1, none⟩, .holding ⟨1⟩) := by decide +kernel

section PayFirstPilot

/-! ## The pay-first pilot's money bounds -/

/-- The rehearsal's basis: 1,000,000 satoshis per 42,283 cents. -/
def pilotBasis : PayFirstPilot.Basis := ⟨1000000, 42283⟩

/-- A 450-cent paid period with no setup fee, under a 12,000-satoshi cap at admission and at
dispatch. Its ceiling is 10,643 satoshis. -/
def pilotTerms : PayFirstPilot.Terms := ⟨.fiat pilotBasis, ⟨450, 0⟩, 12000, 12000⟩

/-- A 400-cent period with a 50-cent setup fee, and an invoice of 10,644 satoshis: one above the
ceiling of the 450-cent total. -/
def splitRoundedInvoice (g : PayFirstPilot.Guards) : Bool :=
  PayFirstPilot.payable { g with claimRecheckedPrice := true, leastCap := true } ⟨400, 50⟩
    ⟨.fiat pilotBasis, ⟨400, 50⟩, 12000, 12000⟩ (some 10644000)

/-- `PRV-51`: "round up once to a whole satoshi". The period and the fee are added before the one
rounding, and the invoice a satoshi above that is refused. -/
@[req "PRV-51"]
theorem total_is_rounded_once : splitRoundedInvoice PayFirstPilot.current = false := by decide
/-- Rounding each part first: 9,461 and 1,183 satoshis, and the same invoice is payable. -/
@[req "PRV-51"]
theorem split_rounding_pays_a_satoshi_more :
    splitRoundedInvoice { PayFirstPilot.current with roundOnce := false } = true := by decide

/-- A create admitted at 500 cents and re-checked at 450 at claim. -/
def admissionPricedInvoice (g : PayFirstPilot.Guards) (msat : Nat) : Bool :=
  PayFirstPilot.payable { g with roundOnce := true, leastCap := true } ⟨500, 0⟩ pilotTerms
    (some msat)

/-- `PRV-51`: "Use the values accepted at claim". 10,643,000 millisatoshis is payable and one more
is refused. -/
@[req "PRV-51"]
theorem ceiling_uses_the_claim_price :
    admissionPricedInvoice PayFirstPilot.current 10643000 = true ∧
    admissionPricedInvoice PayFirstPilot.current 10643001 = false := by decide
/-- Priced at admission, the ceiling is the 500-cent one and the larger invoice is payable. -/
@[req "PRV-51"]
theorem admission_price_pays_above_the_claim_ceiling :
    admissionPricedInvoice { PayFirstPilot.current with claimRecheckedPrice := false } 10643001 =
      true := by decide

/-- The 450-cent invoice at its full ceiling, under the two caps given. -/
def cappedInvoice (g : PayFirstPilot.Guards) (capAtAdmission capAtDispatch : Nat) : Bool :=
  PayFirstPilot.payable { g with roundOnce := true, claimRecheckedPrice := true } ⟨450, 0⟩
    ⟨.fiat pilotBasis, ⟨450, 0⟩, capAtAdmission, capAtDispatch⟩ (some 10643000)

/-- `PRV-51`: "the payable limit is the least of the price ceiling and the applicable caps at
admission and dispatch". A 10,000-satoshi cap refuses the invoice whether it was the cap at
admission or the cap at dispatch. -/
@[req "PRV-51"]
theorem lower_cap_refuses_either_way :
    cappedInvoice PayFirstPilot.current 10000 12000 = false ∧
    cappedInvoice PayFirstPilot.current 12000 10000 = false ∧
    cappedInvoice PayFirstPilot.current 12000 12000 = true := by decide
/-- With the price ceiling alone, the invoice above the cap is payable. -/
@[req "PRV-51"]
theorem price_ceiling_alone_pays_above_the_cap :
    cappedInvoice { PayFirstPilot.current with leastCap := false } 10000 12000 = true := by decide

/-- Two approvals, one submitted; then the opt-in is disabled and enabled again. What the payer
may still submit under. -/
def disabledPilot (g : PayFirstPilot.Guards) : List PayFirstPilot.Authorization :=
  (PayFirstPilot.run g ⟨true, true, []⟩
    [.approve 1 7, .approve 2 8, .submit 2 8, .disable, .enable]).dispatchable

/-- `OVR-20`: "A payment not yet submitted MUST NOT be submitted while `internal_pilot` is off."
Nothing is left to submit, and enabling again restores nothing. -/
@[req "OVR-20"]
theorem disabling_leaves_nothing_to_submit : disabledPilot PayFirstPilot.current = [] := by decide
/-- Without the suspension the approved, unsubmitted authorization outlives the switch. -/
@[req "OVR-20"]
theorem approved_payment_outlives_the_switch :
    disabledPilot { PayFirstPilot.current with disableSuspends := false } =
      [⟨1, 7, .approved⟩] := by decide

/-- A BTC-priced create on a deployment with no exchange feeds. -/
def btcCreateWithoutFeeds (g : PayFirstPilot.Guards) : Bool :=
  PayFirstPilot.createHalts g .btc none

/-- `LDG-4`: "A BTC leg MUST NOT use or write an exchange-rate observation or start a rate outage
from the absence of one." The create proceeds. -/
@[req "LDG-4"]
theorem btc_create_proceeds_without_feeds :
    btcCreateWithoutFeeds PayFirstPilot.current = false := by decide
/-- Treated as a currency that needs a rate, every BTC create halts on the missing feeds. -/
@[req "LDG-4"]
theorem btc_create_halts_as_an_exchange_currency :
    btcCreateWithoutFeeds { PayFirstPilot.current with btcUnitIdentity := false } = true := by
  decide

/-- Three customer passes at 100, 100 and 104, and three pilot observations at 50. -/
def pilotRowsInWindow (g : PayFirstPilot.Guards) : Option Nat :=
  PayFirstPilot.customerRate g
    [.pass 3 100, .pass 3 100, .pass 3 104, .pilot 50, .pilot 50, .pilot 50]

/-- `OVR-20`: "A pilot observation never enters the customer rate window." The customer rate is
the three passes' median. -/
@[req "OVR-20"]
theorem pilot_rows_leave_the_customer_rate :
    pilotRowsInWindow PayFirstPilot.current = some 100 := by decide
/-- Admitted to the window, the provider's own figure becomes the customer rate. -/
@[req "OVR-20"]
theorem admitted_pilot_rows_move_the_rate :
    pilotRowsInWindow { PayFirstPilot.current with pilotRateOutsideWindow := false } =
      some 50 := by decide

/-- A payment of the full 10,643 satoshis, evidenced only in BTC, with no native charge. -/
def lateBtcOnlyPayment (g : PayFirstPilot.Guards) : Option Nat :=
  PayFirstPilot.valuePayment { g with roundOnce := true, leastCap := true }
    ⟨1, 7, some pilotTerms⟩ none 10643000

/-- The same payment against a 400-cent period with a documented 50-cent setup portion, recorded
as its two components. -/
def lateSplitDeficiency (g : PayFirstPilot.Guards) : List PayFirstPilot.Deficiency :=
  PayFirstPilot.recordDeficiency { g with roundOnce := true, leastCap := true } []
    ⟨1, 7, some ⟨.fiat pilotBasis, ⟨400, 50⟩, 12000, 12000⟩⟩ none 50 10643000

/-- `LDG-39`: "For a payment within the invoice ceiling, cap this fallback at the claim-rechecked
paid period plus setup fee." The deficiency is 450 cents, and 50 and 400 across the two
components. -/
@[req "LDG-39"]
theorem late_payment_is_valued_at_the_price :
    lateBtcOnlyPayment PayFirstPilot.current = some 450 ∧
    lateSplitDeficiency PayFirstPilot.current =
      [⟨.unrecoverableSetupFee, 1, 7, 50⟩, ⟨.unrecoverableFirstUnit, 1, 7, 400⟩] := by decide
/-- Uncapped, the one rounding up values the payment a cent above what was owed. -/
@[req "LDG-39"]
theorem uncapped_fallback_overvalues_by_a_cent :
    lateBtcOnlyPayment { PayFirstPilot.current with capFallback := false } = some 451 := by decide

/-- The same payment arriving after the operation has been retired. -/
def paymentAfterRetention (g : PayFirstPilot.Guards) : Option Nat :=
  PayFirstPilot.valuePayment { g with roundOnce := true, leastCap := true, capFallback := true }
    (PayFirstPilot.afterRetention g ⟨1, 7, some pilotTerms⟩) none 10643000

/-- `STO-61`: the conversion and cap inputs "MUST survive operation retention with it", and the
late payment is valued as before. -/
@[req "STO-61"]
theorem retained_inputs_value_the_late_payment :
    paymentAfterRetention PayFirstPilot.current = some 450 := by decide
/-- With only the attribution left there is nothing to value it with. -/
@[req "STO-61"]
theorem pruned_inputs_leave_the_payment_unvalued :
    paymentAfterRetention { PayFirstPilot.current with inputsSurviveRetention := false } =
      none := by decide

/-- A 500 GB throttle on offer 1, on day 20: a clean record from day 10 and a record from day 15
showing billed overage. -/
def supersededThrottleEvidence (g : PayFirstPilot.Guards) : Bool :=
  PayFirstPilot.trafficSellable g 1 20 [⟨1, 10, 500, false⟩, ⟨1, 15, 500, true⟩] false
    (.throttledNoOverageGb 500)

/-- `PRV-13b` asks for evidence of "the terms in force for that offer". The newer record is in
force and the offer is withheld; with the clean record alone it is sold. -/
@[req "PRV-13b"]
theorem newer_overage_terms_withhold_the_offer :
    supersededThrottleEvidence PayFirstPilot.current = false ∧
    PayFirstPilot.trafficSellable PayFirstPilot.current 1 20 [⟨1, 10, 500, false⟩] false
      (.throttledNoOverageGb 500) = true := by decide
/-- Any clean record, however old, sells the offer under terms that now bill overage. -/
@[req "PRV-13b"]
theorem any_clean_record_sells_the_offer :
    supersededThrottleEvidence { PayFirstPilot.current with termsInForce := false } = true := by
  decide

/-- A create admitted on the 500 GB throttle whose offer declares 300 GB at claim: the List
offers read is the only request. -/
@[req "OPS-43"]
theorem changed_threshold_is_refused_at_claim :
    PayFirstPilot.claim PayFirstPilot.current 1 20 [⟨1, 10, 500, false⟩] false
      (.throttledNoOverageGb 300) = [.listOffers] := by decide

end PayFirstPilot

section PilotStop

/-! ## The pilot's stop lever and the loss of its opt-in -/

/-- Every `Provisiond.PayFirstPilot` guard on, written out: no `ci.yml` row for that module
reaches a witness of this section. -/
def pilotGuardsOn : PayFirstPilot.Guards := ⟨true, true, true, true, true, true, true, true, true⟩

/-- One provider account with ordering allowed, the opt-in on and a 12,000-satoshi
`max_invoice_sats`, after the given events. What its payable invoices come to. -/
def pilotStopPayable (g : PilotStop.Guards) (events : List PilotStop.Event) : Nat :=
  PilotStop.payableMsat (PilotStop.run g pilotGuardsOn ⟨true, true, 12000, []⟩ events).creates

/-- A create admitted at the rehearsal's price, the restart with `allow_orders` false, then its
claim and its 10,643-satoshi invoice. -/
def queuedCreateAfterStop (g : PilotStop.Guards) : List PilotStop.Phase :=
  (PilotStop.run { g with refuseWhileOptInOff := true } pilotGuardsOn
    ⟨true, true, 12000, []⟩
    [.admit ⟨450, 0⟩ pilotTerms, .stop, .claim 0, .decide 0 10643000]).creates.map (·.phase)

/-- `OVR-20`: "a create still queued and unclaimed is refused at its claim". Nothing becomes
payable for it. -/
@[req "OPS-43"]
theorem queued_create_buys_nothing_after_stop :
    queuedCreateAfterStop PilotStop.current = [.refusedAtClaim] := by decide
/-- Gated at admission alone, the create queued before the stop is claimed and its invoice is
payable. -/
@[req "OPS-43"]
theorem ungated_claim_orders_after_stop :
    queuedCreateAfterStop { PilotStop.current with claimGatesOnDescriptor := false } =
      [.payable 10643000] := by decide

/-- `OVR-20`: "A create already claimed is not stopped by either step and can still send its
order, before or after the restart". Claimed before the stop, the same create's invoice is
payable after it: the residue the stop leaves, and one admission cap bounds it. -/
@[req "OVR-20"]
theorem claimed_create_orders_after_stop :
    pilotStopPayable ⟨true, true⟩
      [.admit ⟨450, 0⟩ pilotTerms, .claim 0, .stop, .decide 0 10643000] = 10643000 ∧
    pilotStopPayable ⟨true, true⟩
      [.admit ⟨450, 0⟩ pilotTerms, .claim 0, .stop, .decide 0 10643000,
       .admit ⟨450, 0⟩ pilotTerms, .claim 1, .decide 1 10643000] = 10643000 := by decide

/-- A create claimed while the opt-in was on, whose invoice is decided after `internal_pilot` is
turned off. -/
def claimedCreateAfterOptOut (g : PilotStop.Guards) : List PilotStop.Phase :=
  (PilotStop.run { g with claimGatesOnDescriptor := true } pilotGuardsOn
    ⟨true, true, 12000, []⟩
    [.admit ⟨450, 0⟩ pilotTerms, .claim 0, .disable, .decide 0 10643000]).creates.map (·.phase)

/-- `OVR-20`: "An invoice decided while `internal_pilot` is off MUST be recorded as refused". -/
@[req "OVR-20"]
theorem invoice_refused_after_opt_out :
    claimedCreateAfterOptOut PilotStop.current = [.refused] := by decide
/-- Under the cap the create was admitted with, the invoice is payable after the opt-in is gone. -/
@[req "OVR-20"]
theorem admission_cap_pays_after_opt_out :
    claimedCreateAfterOptOut { PilotStop.current with refuseWhileOptInOff := false } =
      [.payable 10643000] := by decide

end PilotStop

section SpendCap

/-! ## The opt-in's UTC day and month ceilings -/

/-- Every `Provisiond.SpendCap` guard on, written out. -/
def spendGuardsOn : SpendCap.Guards := ⟨true, true, true⟩

/-- Day boundaries at 86,400-second steps and one month boundary thirty days in. -/
def utcDays : List Nat := [86400, 172800, 259200]
def utcMonths : List Nat := [2592000]

/-- A day ceiling of 21,285 satoshis, one below two 10,643-satoshi invoices, under a month
ceiling that does not bind. -/
def dayCeiling : SpendCap.PilotCeilings := SpendCap.pilotCeilings utcDays utcMonths 21285 1000000

/-- What provider account 1 was handed in the first UTC day, after the given events. -/
def handedInFirstDay (g : SpendCap.Guards) (cs : SpendCap.PilotCeilings)
    (events : List SpendCap.Event) : Nat :=
  SpendCap.gross (SpendCap.runPilot g cs .empty events).handed 1 utcDays 0

/-- Two 10,643-satoshi invoices decided in one UTC day, the first one's payment refunded in
between. -/
def refundedBetweenDecisions (g : SpendCap.Guards) : Nat :=
  handedInFirstDay { g with countFromRecord := true, incidentRefuses := true } dayCeiling
    [.decide 1 100 10643000, .giveBack .refund 1 200 10643000, .decide 1 300 10643000]

/-- `OVR-20`: "No projected refund, credit return or customer debit reduces gross spend." The
second invoice is refused. -/
@[req "OVR-21"]
theorem refund_leaves_the_day_counted :
    refundedBetweenDecisions SpendCap.current = 10643000 := by decide
/-- Netted against the count, the refund reopens the day and both invoices are payable. -/
@[req "OVR-21"]
theorem netted_refund_reopens_the_day :
    refundedBetweenDecisions { SpendCap.current with countGross := false } = 21286000 := by decide

/-- The same two invoices with a process restart between their decisions. -/
def restartBetweenDecisions (g : SpendCap.Guards) : Nat :=
  handedInFirstDay { g with countGross := true, incidentRefuses := true } dayCeiling
    [.decide 1 100 10643000, .comeUp .processRestart 0, .decide 1 300 10643000]

/-- `OVR-21`: "A restarted process counts what its predecessor counted, because the count is the
record's." The second invoice is refused. -/
@[req "OVR-21"]
theorem restart_keeps_the_day_counted :
    restartBetweenDecisions SpendCap.current = 10643000 := by decide
/-- A count held in process memory starts again at zero and both invoices are payable. -/
@[req "OVR-21"]
theorem memory_count_forgets_the_day :
    restartBetweenDecisions { SpendCap.current with countFromRecord := false } = 21286000 := by
  decide

/-- A promotion between two decisions, first with lost history, then lossless and with room
under both ceilings. The restart in the lossless trace must continue the open incident. -/
def promotionLosingADecision (g : SpendCap.Guards) : Nat × Nat :=
  let rules := { g with countGross := true, countFromRecord := true }
  (handedInFirstDay rules dayCeiling
    [.decide 1 100 10643000, .comeUp .promotion 1, .decide 1 300 10643000],
   handedInFirstDay rules (SpendCap.pilotCeilings utcDays utcMonths 21286 31929)
    [.decide 1 100 10643000, .comeUp .promotion 0, .comeUp .processRestart 0,
     .decide 1 300 10643000])

/-- `OVR-21`: "While any recovery incident record is open (`STO-56`), the deployment MUST record
every invoice for the provider account refused." The second invoice is refused in both traces. -/
@[req "OVR-21"]
theorem open_incident_refuses_the_invoice :
    promotionLosingADecision SpendCap.current = (10643000, 10643000) := by decide
/-- Decided against the promoted record, which no longer holds the first decision, the second
invoice is payable and the day holds both. -/
@[req "OVR-21"]
theorem lost_decision_is_undercounted :
    promotionLosingADecision { SpendCap.current with incidentRefuses := false } =
      (21286000, 21286000) := by decide

/-- `OVR-21`: "An instant on a boundary belongs to the window it opens." A ceiling one satoshi
higher admits both invoices in one day. Under the lower one, a second invoice decided at the
first instant of the next day is payable and counted there, and a second provider account keeps
its own count. -/
@[req "OVR-21"]
theorem day_window_is_half_open_and_per_account :
    handedInFirstDay spendGuardsOn (SpendCap.pilotCeilings utcDays utcMonths 21286 1000000)
      [.decide 1 100 10643000, .decide 1 300 10643000] = 21286000 ∧
    (SpendCap.runPilot spendGuardsOn dayCeiling .empty
      [.decide 1 100 10643000, .decide 1 86400 10643000, .decide 2 300 10643000]).handed =
      [⟨.payable, 1, 100, 10643000⟩, ⟨.payable, 1, 86400, 10643000⟩,
       ⟨.payable, 2, 300, 10643000⟩] := by decide

/-- A 12,000-satoshi day ceiling under a month ceiling of 31,928 satoshis, one below three
10,643-satoshi invoices. One invoice on each of three days: the third is refused although its
day has room, and one decided at the first instant of the next month is payable. -/
@[req "OVR-21"]
theorem month_ceiling_holds_across_days :
    (SpendCap.runPilot spendGuardsOn (SpendCap.pilotCeilings utcDays utcMonths 12000 31928) .empty
      [.decide 1 100 10643000, .decide 1 86500 10643000, .decide 1 172900 10643000,
       .decide 1 2592000 10643000]).handed =
      [⟨.payable, 1, 100, 10643000⟩, ⟨.payable, 1, 86500, 10643000⟩,
       ⟨.payable, 1, 2592000, 10643000⟩] := by decide

/-- Both pilot ceilings are required even when the present ceiling has room. Equality at
both ceilings permits the decision when both are configured. -/
@[req "OVR-21"]
theorem pilot_needs_both_window_ceilings :
    let day : SpendCap.Ceiling := ⟨utcDays, 10643000⟩
    let month : SpendCap.Ceiling := ⟨utcMonths, 10643000⟩
    let events := [SpendCap.Event.decide 1 100 10643000]
    (SpendCap.runPilot spendGuardsOn ⟨some day, none⟩ .empty events).handed = [] ∧
    (SpendCap.runPilot spendGuardsOn ⟨none, some month⟩ .empty events).handed = [] ∧
    (SpendCap.runPilot spendGuardsOn ⟨some day, some month⟩ .empty events).handed =
      [⟨.payable, 1, 100, 10643000⟩] := by decide

end SpendCap

section PayFirst

/-! ## One pay-first create, from its claim to its resolution -/

/-- Every `Provisiond.PayFirst` guard on, written out. Each witness below takes one field from
the guards it is given and the rest from here. -/
def payFirstGuardsOn : PayFirst.Guards :=
  ⟨true, true, true, true, true, true, true, true, true, true, true⟩

/-- Every `Provisiond.Restore` rule on, written out: no `ci.yml` row for that module reaches a
witness of this section. -/
def restoreRulesOn : Restore.Params := ⟨true, true, true, true, true, true, true⟩

/-- A create with a 12,000-satoshi customer debit authorized, after the given events. -/
def payFirstRun (g : PayFirst.Guards) (events : List PayFirst.Event) : PayFirst.State :=
  PayFirst.run g ⟨true, true⟩ restoreRulesOn (PayFirst.State.fresh 12000) events

/-- The steps to the one request: claimed, accepted, both settings read off, the marker. -/
def toInvoiceRequest : List PayFirst.Event :=
  [.claim, .orderAccepted, .renewalRead true, .creditRead true, .requestMarker, .invoiceRequest]

/-- The same with the reply recorded: a 10,643-satoshi invoice under hash 7, expiring at 400. -/
def toRecordedInvoice : List PayFirst.Event :=
  toInvoiceRequest ++ [.recordedInvoice ⟨7, 10643000, 400⟩]

/-- The renewal read-back still shows renewal on. The requests the provider is sent. -/
def renewalStillOn (g : PayFirst.Guards) : Nat :=
  (payFirstRun { payFirstGuardsOn with renewalReadGates := g.renewalReadGates }
    [.claim, .orderAccepted, .renewalRead false, .creditRead true, .requestMarker,
     .invoiceRequest]).requests

/-- `PRV-51`: "Where the reading does not show it off, no invoice is requested." -/
@[req "PRV-51"]
theorem renewal_on_requests_no_invoice : renewalStillOn PayFirst.current = 0 := by decide
/-- Without the gate the request leaves for an order that can still renew itself. -/
@[req "PRV-51"]
theorem unread_renewal_requests_an_invoice :
    renewalStillOn { PayFirst.current with renewalReadGates := false } = 1 := by decide

/-- The credit auto-apply setting reads enabled or cannot be read. -/
def creditAutoApplyNotOff (g : PayFirst.Guards) : Nat :=
  (payFirstRun { payFirstGuardsOn with creditReadGates := g.creditReadGates }
    [.claim, .orderAccepted, .renewalRead true, .creditRead false, .requestMarker,
     .invoiceRequest]).requests

/-- `PRV-51`: "An enabled or unreadable setting refuses the invoice." -/
@[req "PRV-51"]
theorem credit_setting_on_requests_no_invoice : creditAutoApplyNotOff PayFirst.current = 0 := by
  decide
/-- Without the gate the request leaves while provider credit could settle the invoice. -/
@[req "PRV-51"]
theorem unread_credit_setting_requests_an_invoice :
    creditAutoApplyNotOff { PayFirst.current with creditReadGates := false } = 1 := by decide

/-- The request's reply is lost, and the worker comes round to the step again. -/
def lostInvoiceReply (g : PayFirst.Guards) : Nat :=
  (payFirstRun { payFirstGuardsOn with markerBeforeRequest := g.markerBeforeRequest }
    (toInvoiceRequest ++ [.requestMarker, .invoiceRequest])).requests

/-- `PRV-51`: "The driver requests one invoice and MUST NOT repeat a request whose reply was
lost." The marker is already there and nothing more is sent. -/
@[req "PRV-51"]
theorem lost_reply_is_not_repeated : lostInvoiceReply PayFirst.current = 1 := by decide
/-- Sent wherever no invoice is recorded, the request goes out a second time. -/
@[req "PRV-51"]
theorem lost_reply_requests_again :
    lostInvoiceReply { PayFirst.current with markerBeforeRequest := false } = 2 := by decide

/-- A recorded, payable invoice, then a process restart. What the payer's read returns at 100. -/
def handoffAfterRestart (g : PayFirst.Guards) : Option PayFirst.Handoff × Option Nat :=
  let s := payFirstRun { payFirstGuardsOn with restartRecovers := g.restartRecovers }
    (toRecordedInvoice ++ [.decideInvoice true 90, .renewalRead true, .restart])
  (PayFirst.payerHandoff s 100, s.decisionAt)

/-- `STO-61`: "An ordinary restart MUST recover the same request marker and recorded invoice." The
payer still reads the invoice and its original settings after a fresh renewal read. -/
@[req "STO-61"]
theorem restart_keeps_the_payable_invoice :
    handoffAfterRestart PayFirst.current = (some ⟨⟨7, 10643000, 400⟩, ⟨true, true⟩⟩, some 90) := by decide
/-- Held by the process alone, the invoice is gone with it and the payer reads nothing. -/
@[req "STO-61"]
theorem restart_loses_the_unrecorded_invoice :
    handoffAfterRestart { PayFirst.current with restartRecovers := false } =
      (none, some 90) := by decide

/-- An invoice decided refused, then decided again in its favour. -/
def refusedThenDecidedAgain (g : PayFirst.Guards) : Option PayFirst.Decision :=
  (payFirstRun { payFirstGuardsOn with refusedIsFinal := g.refusedIsFinal }
    (toRecordedInvoice ++ [.decideInvoice false 90, .decideInvoice true 90])).decision

/-- `PRV-51`: "A refused invoice is recorded as refused, and step 4 never pays it." -/
@[req "PRV-51"]
theorem refusal_is_not_decided_again :
    refusedThenDecidedAgain PayFirst.current = some .refused := by decide
/-- Decided again, the refused invoice becomes payable. -/
@[req "PRV-51"]
theorem refusal_overturned_by_a_second_decision :
    refusedThenDecidedAgain { PayFirst.current with refusedIsFinal := false } =
      some .payable := by decide

/-- A payable invoice and the payer's report that it paid, with nothing from the provider. -/
def payerReportAlone (g : PayFirst.Guards) : Option Nat :=
  (payFirstRun { payFirstGuardsOn with paidOnProviderRecord := g.paidOnProviderRecord }
    (toRecordedInvoice ++ [.decideInvoice true 90, .payerReports 500])).paidExpiry

/-- `PRV-51`: "The create treats the invoice as paid only on the provider's record showing it
paid; the payer's report alone does not." -/
@[req "PRV-51"]
theorem payer_report_alone_is_not_paid : payerReportAlone PayFirst.current = none := by decide
/-- Taken at its word, the payer's report marks the invoice paid. -/
@[req "PRV-51"]
theorem payer_report_marks_the_invoice_paid :
    payerReportAlone { PayFirst.current with paidOnProviderRecord := false } = some 500 := by
  decide

/-- A payable invoice nobody paid, a machine observed all the same, and a settlement that
commits. The tenant's ledger. -/
def unpaidDeliveredCreate (g : PayFirst.Guards) : Int :=
  (payFirstRun { payFirstGuardsOn with debitNeedsPaid := g.debitNeedsPaid }
    (toRecordedInvoice ++ [.decideInvoice true 90, .delivery 100, .settle [.committed true]])).ledger

/-- `PRV-51`: "An accepted unpaid order has bought nothing: it licenses no customer debit." -/
@[req "PRV-51"]
theorem unpaid_order_debits_nothing : unpaidDeliveredCreate PayFirst.current = 0 := by decide
/-- On delivery alone the customer is debited for an invoice the provider's record never showed
paid. -/
@[req "PRV-51"]
theorem unpaid_order_is_debited_on_delivery :
    unpaidDeliveredCreate { PayFirst.current with debitNeedsPaid := false } = -12000 := by decide

/-- Evidence arrives after the payable decision. Check the recorded evidence, row, handoff
and debit after the provider confirms payment and delivery qualifies. -/
def unapprovedPaymentPath (g : PayFirst.Guards) (event : PayFirst.Event) :
    Bool × Claim.Status × Option PayFirst.Handoff × Int :=
  let rules := { payFirstGuardsOn with unapprovedPathBlocks := g.unapprovedPathBlocks }
  let s := payFirstRun rules (toRecordedInvoice ++ [.decideInvoice true 90, event])
  let settled := PayFirst.run rules ⟨true, true⟩ restoreRulesOn s
    [.providerPaid 7 500, .delivery 100, .settle [.committed true]]
  (s.unapprovedPath, s.row.status, PayFirst.payerHandoff s 100, settled.ledger)

/-- Pending worker progress stops when evidence is recorded after the marker. -/
def requestAfterUnapprovedPath (g : PayFirst.Guards) : Nat :=
  let rules := { payFirstGuardsOn with unapprovedPathBlocks := g.unapprovedPathBlocks }
  (payFirstRun rules (toInvoiceRequest.take 5 ++ [.unapprovedPaymentPath, .invoiceRequest])).requests

@[req "PRV-51"]
theorem unapproved_path_withholds_handoff_and_debit :
    unapprovedPaymentPath PayFirst.current .unapprovedPaymentPath =
      (true, .needsReconciliation, none, 0) ∧
    unapprovedPaymentPath PayFirst.current (.renewalRead false) =
      (true, .needsReconciliation, none, 0) ∧
    unapprovedPaymentPath PayFirst.current (.creditRead false) =
      (true, .needsReconciliation, none, 0) ∧
    requestAfterUnapprovedPath PayFirst.current = 0 := by decide

@[req "PRV-51"]
theorem unapproved_path_hands_off_and_debits :
    unapprovedPaymentPath { PayFirst.current with unapprovedPathBlocks := false }
        .unapprovedPaymentPath = (false, .running, some ⟨⟨7, 10643000, 400⟩, ⟨true, true⟩⟩, -12000) ∧
    requestAfterUnapprovedPath { PayFirst.current with unapprovedPathBlocks := false } = 1 := by
  decide

/-- The invoice paid through 500, and the machine first observed delivered at 500. -/
def deliveredAtExpiry (g : PayFirst.Guards) : Int :=
  (payFirstRun { payFirstGuardsOn with deliveryBeforeExpiry := g.deliveryBeforeExpiry }
    (toRecordedInvoice ++
      [.decideInvoice true 90, .providerPaid 7 500, .delivery 500, .settle [.committed true]])).ledger

/-- `PRV-51`: "A machine first observed delivered at or after expiry MUST NOT authorize the
customer debit." -/
@[req "PRV-51"]
theorem delivery_at_expiry_debits_nothing : deliveredAtExpiry PayFirst.current = 0 := by decide
/-- Without the comparison a machine seen only after its paid period ended is debited. -/
@[req "PRV-51"]
theorem delivery_at_expiry_is_debited :
    deliveredAtExpiry { PayFirst.current with deliveryBeforeExpiry := false } = -12000 := by
  decide

/-- Paid through 500 and delivered at 499: the settlement posts the one 12,000-satoshi debit and
the create is `succeeded`. A settlement whose commit reply is lost, repeated, posts it once. -/
@[req "LDG-39"]
theorem paid_delivered_create_is_debited_once :
    (payFirstRun payFirstGuardsOn (toRecordedInvoice ++
      [.decideInvoice true 90, .providerPaid 7 500, .delivery 499, .settle [.committed true]])).ledger =
      -12000 ∧
    (payFirstRun payFirstGuardsOn (toRecordedInvoice ++
      [.decideInvoice true 90, .providerPaid 7 500, .delivery 499, .settle [.committed true]])).row.status =
      .succeeded ∧
    (payFirstRun payFirstGuardsOn (toRecordedInvoice ++
      [.decideInvoice true 90, .providerPaid 7 500, .delivery 499, .settle [.refused, .committed false],
       .settle [.committed true]])).ledger = -12000 := by decide

/-- With every try refused, the worker exits and the startup pass parks the interrupted row.
When the last try commits and its reply is lost, the same exit preserves the posted debit. -/
@[req "OPS-49"]
theorem exhausted_settlement_stops_worker :
    let paid := toRecordedInvoice ++ [.decideInvoice true 90, .providerPaid 7 500, .delivery 499]
    let refused := paid ++ [.settle [.refused]]
    let lostReply := paid ++ [.settle [.committed false]]
    let blocked := payFirstRun payFirstGuardsOn (refused ++ [.settle [.committed true]])
    let restarted := payFirstRun payFirstGuardsOn (refused ++ [.restart])
    let committed := payFirstRun payFirstGuardsOn lostReply
    let recovered := payFirstRun payFirstGuardsOn (lostReply ++ [.restart, .settle [.committed true]])
    (blocked.workerExited, blocked.row.status, blocked.ledger) = (true, .running, 0) ∧
    (restarted.workerExited, restarted.row.status, restarted.ledger) =
      (false, .needsReconciliation, 0) ∧
    (committed.workerExited, committed.row.status, committed.ledger) = (true, .succeeded, -12000) ∧
    (recovered.workerExited, recovered.row.status, recovered.ledger) =
      (false, .succeeded, -12000) := by decide

/-- An unpaid create in `needs_reconciliation` after a restart, resolved `absent` on a read at 401
that lists its one invoice expired at 400 and unpaid, while the payer's record still shows a
payment to hash 7 pending. -/
def absentWithPaymentPending (g : PayFirst.Guards) : Option PayFirstPilot.Resolution :=
  (payFirstRun { payFirstGuardsOn with absentNeedsUnsettleable := g.absentNeedsUnsettleable }
    (toRecordedInvoice ++
      [.decideInvoice true 90, .restart, .resolve .absent [⟨7, 400, false⟩] 401 [7]])).resolution

/-- `PRV-51`: "the payer's record shows no payment to any of their hashes pending or succeeded".
The resolution is not recorded. -/
@[req "PRV-51"]
theorem pending_payment_blocks_absent : absentWithPaymentPending PayFirst.current = none := by
  decide
/-- Without the test the create resolves `absent` under a payment that can still settle. -/
@[req "PRV-51"]
theorem pending_payment_resolved_absent :
    absentWithPaymentPending { PayFirst.current with absentNeedsUnsettleable := false } =
      some .absent := by decide

/-- The same read with nothing pending at the payer: the create resolves `absent`, its commitment
is released and the customer is not debited. A read at the expiry itself resolves nothing. -/
@[req "PRV-51"]
theorem unsettleable_invoice_resolves_absent :
    ((payFirstRun payFirstGuardsOn (toRecordedInvoice ++
        [.decideInvoice true 90, .restart, .resolve .absent [⟨7, 400, false⟩] 401 []])).resolution,
      (payFirstRun payFirstGuardsOn (toRecordedInvoice ++
        [.decideInvoice true 90, .restart, .resolve .absent [⟨7, 400, false⟩] 401 []])).commitmentOpen,
      (payFirstRun payFirstGuardsOn (toRecordedInvoice ++
        [.decideInvoice true 90, .restart, .resolve .absent [⟨7, 400, false⟩] 401 []])).ledger) =
      (some .absent, false, 0) ∧
    (payFirstRun payFirstGuardsOn (toRecordedInvoice ++
      [.decideInvoice true 90, .restart, .resolve .absent [⟨7, 400, false⟩] 400 []])).resolution =
      none := by decide

/-- An unpaid order the provider removed: the invoice for hash 7 expired at 400, the provider lists
nothing, and the operator resolves `absent` with this evidence. The resolution, whether the
commitment is still open, the ledger and the deficiency. -/
def removedOrder (node : Option PayFirst.NodeEvidence) :
    Option PayFirstPilot.Resolution × Bool × Int × Nat :=
  let s := payFirstRun payFirstGuardsOn (toRecordedInvoice ++
    [.decideInvoice true 90, .restart, .resolve .absent [] 700 [] none node])
  (s.resolution, s.commitmentOpen, s.ledger, s.deficiencyMsat)

/-- `PRV-51`: "The resolution releases the reserve in full and charges nothing." No payment and a
finally failed one both resolve. No evidence, a payment that succeeded, is in flight or is unknown,
another hash, a read inside the clock margin, a read before the authorization was withdrawn and a
provider read that shows a machine each change nothing. -/
@[req "PRV-51"]
theorem removed_order_resolves_only_on_node_evidence :
    let ok : PayFirst.NodeEvidence := ⟨7, .none, 500, 600, 100, true⟩
    removedOrder (some ok) = (some .absent, false, 0, 0) ∧
    removedOrder (some { ok with payment := .failed }) = (some .absent, false, 0, 0) ∧
    ([none, some { ok with payment := .succeeded }, some { ok with payment := .inFlight },
      some { ok with payment := .unknown }, some { ok with hash := 8 },
      some { ok with readAt := 500 }, some { ok with noAuthorizationSince := 601 },
      some { ok with machineAbsent := false }].all
        fun e => removedOrder e == (none, true, 0, 0)) = true := by decide

/-- A paid, delivered and settled create whose machine is deleted, with 5,000 satoshis of unused
paid time returned as provider credit. The tenant's ledger. -/
def creditReturnedOnDelete (g : PayFirst.Guards) : Int :=
  (payFirstRun { payFirstGuardsOn with creditIsNotRefund := g.creditIsNotRefund }
    (toRecordedInvoice ++
      [.decideInvoice true 90, .providerPaid 7 500, .delivery 100, .settle [.committed true],
       .deleteCredit 5000000])).ledger

/-- `PRV-51`: "Unused paid time a provider returns as account credit is not a refund." The
tenant's ledger keeps the whole debit. -/
@[req "PRV-51"]
theorem delete_credit_reaches_no_tenant : creditReturnedOnDelete PayFirst.current = -12000 := by
  decide
/-- Treated as a refund, the provider's credit becomes 5,000 satoshis of tenant balance. -/
@[req "PRV-51"]
theorem delete_credit_refunded_to_the_tenant :
    creditReturnedOnDelete { PayFirst.current with creditIsNotRefund := false } = -7000 := by
  decide

/-- A paid create requires qualified resource absence, even with the unpaid guard disabled. -/
@[req "PRV-51"]
theorem paid_create_needs_resource_absence :
    let events := toRecordedInvoice ++ [.decideInvoice true 90, .providerPaid 7 500, .restart]
    let missing := payFirstRun { payFirstGuardsOn with absentNeedsUnsettleable := false }
      (events ++ [.resolve .absent [] 700 []])
    let qualified := payFirstRun payFirstGuardsOn
      (events ++ [.resolve .absent [] 700 [] (some .matchedResourceGone)])
    (missing.resolution, missing.commitmentOpen) = (none, true) ∧
    (qualified.resolution, qualified.commitmentOpen, qualified.ledger, qualified.deficiencyMsat) =
      (some .absent, false, 0, 10643000) := by decide

/-- Matching confirmed payment first arrives after abandonment. Repeated and nonmatching
evidence leave the recorded resolution and customer ledger where they were. -/
@[req "LDG-39"]
theorem payment_after_resolution_records_deficiency :
    let resolved := toRecordedInvoice ++ [.decideInvoice true 90, .restart,
      .resolve .abandoned [] 0 []]
    let wrongHash := payFirstRun payFirstGuardsOn (resolved ++ [.providerPaid 8 500])
    let paid := payFirstRun payFirstGuardsOn
      (resolved ++ [.providerPaid 7 500, .providerPaid 7 600])
    (wrongHash.costMsat, wrongHash.deficiencyMsat) = (0, 0) ∧
    (paid.resolution, paid.ledger, paid.paidExpiry, paid.costMsat, paid.deficiencyMsat) =
      (some .abandoned, 0, some 500, 10643000, 10643000) := by decide

/-- A paid create whose machine never arrives, abandoned after a restart: the tenant's ledger is
untouched and the 10,643 satoshis paid are the operator's deficiency. -/
@[req "LDG-39"]
theorem paid_undelivered_create_costs_the_operator :
    ((payFirstRun payFirstGuardsOn (toRecordedInvoice ++
        [.decideInvoice true 90, .providerPaid 7 500, .restart, .resolve .abandoned [] 0 []])).ledger,
      (payFirstRun payFirstGuardsOn (toRecordedInvoice ++
        [.decideInvoice true 90, .providerPaid 7 500, .restart,
         .resolve .abandoned [] 0 []])).deficiencyMsat) = (0, 10643000) := by decide

/-- A create that sent its request, then a restore from a backup taken while it was still
queued, then the worker's steps again. The requests the provider is sent. -/
def restoredQueuedCreate (p : Restore.Params) : Nat :=
  (PayFirst.run payFirstGuardsOn ⟨true, true⟩ p (PayFirst.State.fresh 12000)
    (toInvoiceRequest ++ [.restore (PayFirst.State.fresh 12000)] ++ toInvoiceRequest)).requests

/-- `OPS-15`'s quarantine takes the restored create out of the queue, and no second request is
sent for an order the provider already holds. -/
@[req "PRV-51"]
theorem quarantined_restore_requests_nothing : restoredQueuedCreate restoreRulesOn = 1 := by
  decide
/-- Left queued, the restored create is claimed again and requests a second invoice. -/
@[req "PRV-51"]
theorem unquarantined_restore_requests_again :
    restoredQueuedCreate { restoreRulesOn with quarantineOnRestore := false } = 2 := by decide

end PayFirst

section Selection

/-! ## A create that names no provider account -/

/-- Every `Provisiond.Selection` guard on, written out. Each witness below takes one field from
the guards it is given and the rest from here. -/
def selectionGuardsOn : Selection.Guards := {
  requireAssigned := true
  requireHealthy := true
  requireAllowOrders := true
  requireListOffers := true
  requireFreshSellable := true
  rejectCrossDriverCollision := true
  blockAmbiguousReselect := true
  oneCommitmentPerRequest := true }

/-- Every `Provisiond.Ledger` rule on, written out: no `ci.yml` row for that module reaches a
witness of this section. -/
def selectionLedgerRules : Ledger.Guards := ⟨true, true, true, true, true, true, true⟩

/-- A tenant holding 20,000 satoshis and no commitment. -/
def selectionLedger : Ledger.Balances := ⟨20000, [], 0, 0⟩

/-- An offer-listing age of 3,600 seconds. -/
def listingAgeLimit : Nat := 3600

/-- Account 1, assigned, `healthy`, able to order and list offers, with a 60-second-old
listing pricing the offer at a 5,000-satoshi commitment. -/
def cheapAccount : Selection.Account := {
  id := 1
  driverKind := 0
  assigned := true
  status := .healthy
  allowOrders := true
  listOffers := true
  listingAge := 60
  offer := some 5000 }

/-- Account 2, the same at 9,000 satoshis. -/
def dearAccount : Selection.Account := { cheapAccount with id := 2, offer := some 9000 }

/-- One request, under one key, from the 20,000-satoshi ledger. -/
def selectionRun (g : Selection.Guards) (events : List Selection.Event) : Selection.State :=
  Selection.run g selectionLedgerRules (Selection.State.fresh selectionLedger) events

/-- The account an unnamed create is admitted on, over account 1 as given and account 2. -/
def admittedOn (g : Selection.Guards) (first : Selection.Account) : Option Nat :=
  (selectionRun g [.admit none [first, dearAccount] listingAgeLimit]).placement.map (·.account)

/-- The cheaper account is one the caller's tenant is not assigned to. -/
def unassignedCheapest (g : Selection.Guards) : Option Nat :=
  admittedOn { selectionGuardsOn with requireAssigned := g.requireAssigned }
    { cheapAccount with assigned := false }

/-- `API-69`: "the caller's tenant holds an assignment to it". The create
lands on the assigned account. -/
@[req "API-17b"]
theorem unassigned_account_is_passed_over : unassignedCheapest Selection.current = some 2 := by
  decide
/-- Without the assignment test the tenant orders in an account it was never given. -/
@[req "API-17b"]
theorem unassigned_account_is_chosen :
    unassignedCheapest { Selection.current with requireAssigned := false } = some 1 := by decide

/-- The cheaper account is recorded `account_unreachable`, `credentials_rejected` or
`terminated`, in turn. -/
def unhealthyCheapest (g : Selection.Guards) : List (Option Nat) :=
  [AccountStatus.Status.accountUnreachable, .credentialsRejected, .terminated].map fun status =>
    admittedOn { selectionGuardsOn with requireHealthy := g.requireHealthy }
      { cheapAccount with status := status }

/-- `API-69`'s second condition: the status is `healthy`. Each create lands on the healthy
account. -/
@[req "API-69"]
theorem unhealthy_account_is_passed_over :
    unhealthyCheapest Selection.current = [some 2, some 2, some 2] := by decide
/-- Without the status test each create is committed to an account that cannot take the order. -/
@[req "API-69"]
theorem unhealthy_account_is_chosen :
    unhealthyCheapest { Selection.current with requireHealthy := false } =
      [some 1, some 1, some 1] := by decide

/-- The cheaper account has `allow_orders` false, so its descriptor declares no ordering
capability. -/
def ordersDisabledCheapest (g : Selection.Guards) : Option Nat :=
  admittedOn { selectionGuardsOn with requireAllowOrders := g.requireAllowOrders }
    { cheapAccount with allowOrders := false }

/-- The create lands on the account that declares the matching ordering capability.
See `API-69` and `DOM-16`. -/
@[req "API-69"]
theorem order_disabled_account_is_passed_over :
    ordersDisabledCheapest Selection.current = some 2 := by decide
/-- Without the capability test the create is committed to an account that may not order. -/
@[req "API-69"]
theorem order_disabled_account_is_chosen :
    ordersDisabledCheapest { Selection.current with requireAllowOrders := false } = some 1 := by
  decide

/-- The cheaper account can order and has a fresh listing but lacks `list_offers`. -/
def noListOffersCheapest (g : Selection.Guards) : Option Nat :=
  admittedOn { selectionGuardsOn with requireListOffers := g.requireListOffers }
    { cheapAccount with listOffers := false }

@[req "API-69"]
theorem account_without_list_offers_is_passed_over :
    noListOffersCheapest Selection.current = some 2 := by decide

@[req "API-69"]
theorem account_without_list_offers_is_chosen :
    noListOffersCheapest { Selection.current with requireListOffers := false } = some 1 := by decide

/-- The cheaper account's listing is 3,601 seconds old; then, read afresh, it no longer holds the
offer at all. The account each create is admitted on. -/
def staleListingOfferGone (g : Selection.Guards) : Option Nat × Option Nat :=
  let rules := { selectionGuardsOn with requireFreshSellable := g.requireFreshSellable }
  (admittedOn rules { cheapAccount with listingAge := 3601 },
   admittedOn rules { cheapAccount with offer := none })

/-- `API-69`'s third condition: a listing no older than the offer-listing age that holds the
offer. Both creates land on the account whose listing is current. -/
@[req "API-69"]
theorem stale_or_gone_offer_is_passed_over :
    staleListingOfferGone Selection.current = (some 2, some 2) := by decide
/-- Without the listing test a create is committed on a price read too long ago, and another to
an account whose offer has gone. -/
@[req "API-69"]
theorem stale_or_gone_offer_is_chosen :
    staleListingOfferGone { Selection.current with requireFreshSellable := false } =
      (some 1, some 1) := by decide

/-- The same offer identifier appears on two otherwise eligible accounts of different driver
kinds. -/
def crossDriverCollision (g : Selection.Guards) : Selection.State :=
  selectionRun { selectionGuardsOn with rejectCrossDriverCollision := g.rejectCrossDriverCollision }
    [.admit none [cheapAccount, { dearAccount with driverKind := 1 }] listingAgeLimit]

@[req "API-69"]
theorem cross_driver_collision_leaves_state_unchanged :
    crossDriverCollision Selection.current = Selection.State.fresh selectionLedger := by decide

@[req "API-69"]
theorem cross_driver_collision_opens_commitment_without_guard :
    let s := crossDriverCollision { Selection.current with rejectCrossDriverCollision := false }
    s.placement.map (·.account) = some 1 ∧ s.balances.reserved = 5000 := by decide

/-- Only eligible accounts contribute a driver kind to the comparison. -/
@[req "API-69"]
theorem ineligible_driver_kind_does_not_block_selection :
    let other := { dearAccount with id := 3, driverKind := 1, assigned := false }
    let accounts := [cheapAccount, dearAccount, other]
    (selectionRun selectionGuardsOn [.admit none accounts listingAgeLimit]).placement.map
      (·.account) = some 1 := by decide

/-- A listing exactly as old as the offer-listing age is current (`API-7`), and with no account
eligible the request is refused with the ledger untouched. -/
@[req "API-69"]
theorem listing_at_the_age_is_current_and_none_eligible_refuses :
    admittedOn selectionGuardsOn { cheapAccount with listingAge := 3600 } = some 1 ∧
    selectionRun selectionGuardsOn
      [.admit none [{ cheapAccount with status := .terminated },
        { dearAccount with offer := none }] listingAgeLimit] =
      Selection.State.fresh selectionLedger := by decide

/-- A create on the cheaper account whose order lands while its reply is lost, then a step that
would place it again. The provider's record of orders and the account the create is bound to. -/
def lostReplyThenFailover (g : Selection.Guards) : List Nat × Option Nat :=
  let s := selectionRun
    { selectionGuardsOn with blockAmbiguousReselect := g.blockAmbiguousReselect }
    [.admit none [cheapAccount, dearAccount] listingAgeLimit, .order (.replyLost true),
     .failover [cheapAccount, dearAccount] listingAgeLimit]
  (s.orders, s.placement.map (·.account))

/-- `API-69`: "Once admitted, the create is bound to its chosen account for the operation's
life." The one order stays where it landed. -/
@[req "API-69"]
theorem lost_reply_stays_on_its_account :
    lostReplyThenFailover Selection.current = ([1], some 1) := by decide
/-- Selected again, the create is ordered on the second account while the first order stands:
two machines for one request. -/
@[req "API-69"]
theorem lost_reply_is_ordered_again_elsewhere :
    lostReplyThenFailover { Selection.current with blockAmbiguousReselect := false } =
      ([1, 2], some 2) := by decide

/-- The same create sent twice under one key. The commitments open and the satoshis reserved. -/
def replayedCreate (g : Selection.Guards) : Nat × Int :=
  let s := selectionRun
    { selectionGuardsOn with oneCommitmentPerRequest := g.oneCommitmentPerRequest }
    [.admit none [cheapAccount, dearAccount] listingAgeLimit,
     .admit none [cheapAccount, dearAccount] listingAgeLimit]
  (s.balances.commitments.length, s.balances.reserved)

/-- `API-69`: "Replay is resolved at step 5a, before selection or a second commitment". One commitment of
5,000 satoshis. -/
@[req "API-69"]
theorem replay_opens_no_second_commitment : replayedCreate Selection.current = (1, 5000) := by
  decide
/-- Selected again, the replay opens a second commitment for the one request. -/
@[req "API-69"]
theorem replay_opens_a_second_commitment :
    replayedCreate { Selection.current with oneCommitmentPerRequest := false } = (2, 10000) := by
  decide

/-- `API-69`: "A create that names its provider account never reaches the selector." Naming the
dearer account places the create there; naming one that is not `healthy` is refused though
another is eligible; and with every rule of the selector off the named create is treated the
same. -/
@[req "API-69"]
theorem named_create_reads_its_own_account :
    let off := { selectionGuardsOn with
      requireAssigned := false
      requireHealthy := false
      requireAllowOrders := false
      requireListOffers := false
      requireFreshSellable := false
      rejectCrossDriverCollision := false }
    let unhealthy := [{ cheapAccount with status := .accountUnreachable }, dearAccount]
    (selectionRun selectionGuardsOn
      [.admit (some 2) [cheapAccount, dearAccount] listingAgeLimit]).placement.map (·.account) =
      some 2 ∧
    selectionRun selectionGuardsOn [.admit (some 1) unhealthy listingAgeLimit] =
      Selection.State.fresh selectionLedger ∧
    selectionRun off [.admit (some 1) unhealthy listingAgeLimit] =
      Selection.State.fresh selectionLedger := by decide

/-- The provider rejects the order before accepting it: the create is `failed`, nothing was
ordered, its commitment is closed and the whole balance is available again (`OPS-11`,
`LDG-32`). A fresh create, sent once the first account is recorded `credentials_rejected`, lands
on the second with one commitment. -/
@[req "API-69"]
theorem rejected_create_releases_and_the_next_lands_elsewhere :
    let rejected := selectionRun selectionGuardsOn
      [.admit none [cheapAccount, dearAccount] listingAgeLimit,
       .order .rejected,
       .failover [cheapAccount, dearAccount] listingAgeLimit]
    let next := Selection.run selectionGuardsOn selectionLedgerRules
      (Selection.State.fresh rejected.balances)
      [.admit none [{ cheapAccount with status := .credentialsRejected }, dearAccount]
        listingAgeLimit]
    (rejected.placement.map (·.status), rejected.orders, rejected.balances.available) =
      (some .failed, [], 20000) ∧
    (next.placement.map (·.account), next.balances.reserved) = (some 2, 9000) := by decide

end Selection

section Payables

/-! ## Pay-first order coverage -/

/-- Accrual in one uncovered UTC month of one account/currency after payment of order 1.
The supplied costs are 400 for its first unit and 100 for setup, 300 for the unpaid sibling
order's first unit, and 120 for an unrelated non-outage charge. -/
def payFirstBesideCharge (g : Payables.Guards) : List Payables.Line :=
  Payables.accrued g
    (Payables.confirmFullPayment ⟨[⟨1, 400, 100, false⟩, ⟨2, 300, 0, false⟩], [120]⟩ 1)

/-- `LDG-75`: the payment "removes only that order's matched first-unit and setup cost from
uncovered accrual" and "supplies no month coverage". The unpaid sibling order and the charge
still accrue. -/
@[req "LDG-75"]
theorem payment_leaves_sibling_charge_uncovered :
    payFirstBesideCharge Payables.current = [.order 2 300, .charge 120] := by decide

/-- With month-wide coverage, order 1's payment removes both the unpaid sibling and the
unrelated charge from accrual. -/
@[req "LDG-75"]
theorem month_wide_discharge_covers_sibling_charge :
    payFirstBesideCharge { Payables.current with orderScopedPayFirstDischarge := false } = [] := by
  decide

end Payables

section Cleanup

/-! ## Orphan cleanup -/

/-- Every `Provisiond.Reconcile` guard on, written out: no `ci.yml` row for that module reaches a
witness of this section. -/
def cleanupReconcileParams : Reconcile.Params :=
  ⟨true, true, true, .visibility, true, true, true, true, true⟩

/-- Account 1's machines: 11, which operation 1 produced, 12, which operation 2 produced, and 14,
which no row records. -/
def cleanupMachine (n : Nat) : Reconcile.Candidate := ⟨⟨1⟩, ⟨n⟩⟩

/-- Operation 1 settled and its machine reads `running`; operation 2 settled and its machine
still reads `provisioning`; operation 3 is `needs_reconciliation`, unsettled. Each row records the
one key registration its operation made, under the operation's number. Each machine's
`correlator_value` is an operation id, so its row records the operation that produced it. Operation
9 is not in the store. -/
def cleanupStore : Cleanup.Store := {
  ops := [⟨⟨1⟩, true, [1]⟩, ⟨⟨2⟩, true, [2]⟩, ⟨⟨3⟩, false, [3]⟩]
  machines := [⟨cleanupMachine 11, some ⟨1⟩, false, none⟩,
               ⟨cleanupMachine 12, some ⟨2⟩, true, none⟩] }

/-- The settled operation's tagged key. -/
def settledKey : Cleanup.Key := ⟨1, 1, some ⟨1⟩⟩
/-- A key with the same name pattern, tagged with an operation id the store does not hold. -/
def plantedKey : Cleanup.Key := ⟨9, 9, some ⟨9⟩⟩
/-- A key carrying the settled operation's own tag, which that operation's row does not record. -/
def copiedKey : Cleanup.Key := ⟨5, 5, some ⟨1⟩⟩
/-- A later registration under the settled operation's tag of a public key that an earlier,
distinct registration carried: fingerprint 7 is that earlier registration's, and this registration
is new, so no row records it. -/
def reregisteredKey : Cleanup.Key := ⟨6, 7, some ⟨1⟩⟩
/-- A key whose name carries no operation id, registered on the account by hand. -/
def untaggedKey : Cleanup.Key := ⟨8, 8, none⟩

/-- The account: one key per operation, the planted, copied, re-registered and untagged keys, a
recorded machine and an unrecorded one. -/
def cleanupWorld : Cleanup.World := {
  store := cleanupStore
  provider := [.key settledKey, .key ⟨2, 2, some ⟨2⟩⟩, .key ⟨3, 3, some ⟨3⟩⟩, .key plantedKey,
               .key copiedKey, .key reregisteredKey, .key untaggedKey,
               .billable (cleanupMachine 11), .billable (cleanupMachine 14)]
  knowledge :=
    { now := 0, dispatchedAt := 0, callWaitEndedAt := 0,
      windows := { declaredVisibility := 8, negative := 1000 }, live := true,
      knowledge := .unknown, commitment := .open, orderLanded := none, throttled := false,
      retriedIntoThrottle := false, meterStoppedAt := none }
  queued := []
  alarms := []
  outcomes := [] }

/-- One complete pass, then a deletion attempt for the settled key and the planted, copied and
re-registered ones: what the account still holds and what was reported. -/
def cleanupAfterPass (g : Cleanup.Guards) : List Cleanup.Resource × List Cleanup.Resource :=
  let w := Cleanup.run g cleanupReconcileParams cleanupWorld
    [.pass true [] true .found, .delete (.key settledKey) false, .delete (.key plantedKey) false,
     .delete (.key copiedKey) false, .delete (.key reregisteredKey) false]
  (w.provider, w.alarms)

/-- `PRV-9`: "The sweep reads ownership from the store and never from a key's name", and "a
fingerprint binds nothing", and the sweep reports a key with no stored owner "whatever its name or
tag". After one pass the settled operation's key is gone; the planted, copied, re-registered and
untagged keys stay and are reported with the unrecorded machine; the keys of the unsettled
operation and of the provisioning machine stay. -/
@[req "PRV-9"]
theorem unowned_key_survives_the_pass :
    cleanupAfterPass Cleanup.current =
      ([.key ⟨2, 2, some ⟨2⟩⟩, .key ⟨3, 3, some ⟨3⟩⟩, .key plantedKey, .key copiedKey,
        .key reregisteredKey, .key untaggedKey, .billable (cleanupMachine 11),
        .billable (cleanupMachine 14)],
       [.key plantedKey, .key copiedKey, .key reregisteredKey, .key untaggedKey,
        .billable (cleanupMachine 14)]) := by decide

/-- Keyed on the name alone, the planted key's operation counts as one whose row has vanished and
the copied and re-registered keys as the settled operation's own, and the sweep deletes all three,
keys the deployment does not own. The untagged key names no operation and is still reported. -/
@[req "PRV-9"]
theorem name_keyed_cleanup_deletes_unowned_key :
    cleanupAfterPass { Cleanup.current with ownershipFromStore := false } =
      ([.key ⟨2, 2, some ⟨2⟩⟩, .key ⟨3, 3, some ⟨3⟩⟩, .key untaggedKey,
        .billable (cleanupMachine 11), .billable (cleanupMachine 14)],
       [.key untaggedKey, .billable (cleanupMachine 14)]) := by decide

/-- One complete pass, which queues the settled key's deletion, then an interrupted pass that
yielded before it listed anything, then that deletion: what the account still holds. -/
def cleanupAfterInterruptedPass (g : Cleanup.Guards) : List Cleanup.Resource :=
  (Cleanup.run g cleanupReconcileParams cleanupWorld
    [.pass true [] true .found, .pass false [] true .found,
     .delete (.key settledKey) false]).provider

/-- `OPS-32`: "Only a complete account pass deletes a key". The interrupted pass leaves the
settled key to the next complete pass, so the deletion that follows it removes nothing. -/
@[req "OPS-32"]
theorem interrupted_pass_leaves_queued_key :
    cleanupAfterInterruptedPass Cleanup.current = cleanupWorld.provider := by decide

/-- One complete pass, the settled key's deletion with its reply lost after the provider removed
the key, then a second complete pass. -/
def cleanupAfterLostReply : Cleanup.World :=
  Cleanup.run Cleanup.current cleanupReconcileParams cleanupWorld
    [.pass true [] true .found, .delete (.key settledKey) true, .pass true [] true .found]

/-- `OPS-32`: a complete pass rebuilds the queue from its listing. The second pass no longer
lists the removed key, so it leaves the key unqueued, and a later delete event for it changes
nothing. -/
@[req "OPS-32"]
theorem lost_reply_key_leaves_the_queue :
    Cleanup.Resource.key settledKey ∉ cleanupAfterLostReply.queued ∧
      Cleanup.step Cleanup.current cleanupReconcileParams cleanupAfterLostReply
        (.delete (.key settledKey) false) = cleanupAfterLostReply := by decide

/-- Without the guard, the deletion an earlier pass queued goes ahead after a pass that yielded. -/
@[req "OPS-32"]
theorem interrupted_pass_deletes_queued_key :
    cleanupAfterInterruptedPass { Cleanup.current with completePassDeletes := false } =
      cleanupWorld.provider.filter (· != .key settledKey) := by decide

end Cleanup

section Startup

/-! ## Startup convergence -/

/-- Every guard of the composed modules on, written out: no `ci.yml` row for them reaches a witness
of this section. -/
def startupRules : Startup.Rules :=
  ⟨⟨true, true⟩, cleanupReconcileParams, ⟨true, true⟩, pilotGuardsOn⟩

/-- Every account alike: `cleanupWorld`, whose settled key a crash left unqueued, and one queued
create on an account that allows orders. -/
def startupWorld : Startup.World := fun _ =>
  ⟨cleanupWorld, ⟨true, true, 12000, [⟨⟨450, 0⟩, pilotTerms, .queued⟩]⟩, true⟩

/-- After the events, where account `n`'s create stands and whether its settled key is queued. -/
def startupAccount (g : Startup.Guards) (evs : List Startup.Event) (n : Nat) :
    List PilotStop.Phase × Bool :=
  let x := Startup.run g startupRules startupWorld evs ⟨n⟩
  (x.orders.creates.map (·.phase), x.cleanup.queued.contains (.key settledKey))

/-- A start, then a claim on account 1 before any pass. -/
def claimBeforePass (g : Startup.Guards) : List PilotStop.Phase × Bool :=
  startupAccount g [.start, .claim ⟨1⟩ 0] 1

/-- `OPS-15`: "the engine MUST NOT claim a create naming that account". The create still waits. -/
@[req "OPS-15"]
theorem create_waits_for_the_pass :
    claimBeforePass Startup.current = ([.queued], false) := by decide

/-- Without the wait the create is claimed while the settled key the crash left is unqueued. -/
@[req "OPS-15"]
theorem create_claimed_before_the_pass :
    claimBeforePass { Startup.current with createsWaitForPass := false } =
      ([.claimed], false) := by decide

/-- With the guard written out, so that its `ci.yml` row reds `create_waits_for_the_pass` alone:
account 1's pass is interrupted and account 2's completes. Account 1's create waits and account 2's
is claimed with its settled key queued. A later complete pass on account 1 does the same there. -/
@[req "OPS-15"]
theorem interrupted_account_waits_alone :
    let evs : List Startup.Event :=
      [.start, .pass ⟨1⟩ false [.key settledKey] true .found, .pass ⟨2⟩ true [] true .found,
       .claim ⟨1⟩ 0, .claim ⟨2⟩ 0]
    startupAccount ⟨true⟩ evs 1 = ([.queued], false) ∧
      startupAccount ⟨true⟩ evs 2 = ([.claimed], true) ∧
      startupAccount ⟨true⟩ (evs ++ [.pass ⟨1⟩ true [] true .found, .claim ⟨1⟩ 0]) 1 =
        ([.claimed], true) := by decide

end Startup


section Solvency

/-! ## Multi-tenant solvency, unseen billing, failover exposure and the recovery close -/

private def solvT1 : TenantId := ⟨1⟩
private def solvT2 : TenantId := ⟨2⟩
private def solvM1 : MachineId := ⟨1⟩
private def solvM2 : MachineId := ⟨2⟩
private def solvA1 : Solvency.AccountId := ⟨1⟩
private def solvA2 : Solvency.AccountId := ⟨2⟩
private def solvA3 : Solvency.AccountId := ⟨3⟩
private def solvK1 : Solvency.CredentialId := ⟨1⟩
private def solvK2 : Solvency.CredentialId := ⟨2⟩
private def solvK3 : Solvency.CredentialId := ⟨3⟩
private def solvC1 : Solvency.CurrencyId := ⟨1⟩
private def solvC2 : Solvency.CurrencyId := ⟨2⟩
private def solvR1 : Solvency.ResourceKey := (solvA1, ⟨1⟩)
private def solvR2 : Solvency.ResourceKey := (solvA2, ⟨1⟩)
private def solvR3 : Solvency.ResourceKey := (solvA3, ⟨1⟩)

/-- A deployment with rederivation 10 s, visibility window 5 s and negative window 20 s. -/
private def solvStart (creds : List (Solvency.AccountId × Solvency.CredentialId)) :
    Solvency.SystemState := .init creds 10 5 20

/-- One account, one credential. -/
private def solvOne : Solvency.SystemState := solvStart [(solvA1, solvK1)]

/-- Two accounts configured with the same credential. -/
private def solvShared : Solvency.SystemState := solvStart [(solvA1, solvK1), (solvA2, solvK1)]

/-- An acknowledged command. -/
private def solvDo (cmd : Solvency.Command) : Solvency.Event := .exec cmd true

/-- A standby holding exactly the first `n` commits of a history no failover has cut. -/
private def solvStandby (n : Nat) : WalHistory.Replica := ⟨(List.range n).map (⟨·⟩), n⟩

/-- Both currencies get a rate, and no time passes. Every create, sweep, decision, extension and
meter posting below comes after one of these, and again after a failover, which leaves none in
force. -/
private def solvRates : Solvency.Event := .elapse 0 [solvC1, solvC2]

/-- With a rate in force the first tenant enrols, pays in 100 and opens a create commitment of
`amount` for the first machine on `acc`, as order 1. Three commits. -/
private def solvOpened (acc : Solvency.AccountId) (amount : Int) : List Solvency.Event :=
  [ solvRates, solvDo (.enrolTenant solvT1), solvDo (.deposit solvT1 100),
    solvDo (.openCommitment solvT1 solvM1 ⟨1⟩ acc .create amount) ]

/-- That order settles on the first account at `rate` a second. Four commits. -/
private def solvOrdered (amount : Int) (rate : Rat) : List Solvency.Event :=
  solvOpened solvA1 amount ++
    [solvDo (.provisionMachine solvT1 solvM1 ⟨1⟩ solvR1 solvC1 rate 0 0 0 0)]

/-- 10 sat at 5 a second, run for the two seconds it buys and metered to nothing. Five commits, and
the clock at 2. -/
private def solvSpent : List Solvency.Event :=
  solvOrdered 10 5 ++ [.elapse 2 [solvC1], solvDo (.meterMachine solvM1 2)]

/-- The first machine's order at `rate` a second, sent and recorded, with no reply yet. It carries a
setup fee and a prepaid unit. `landed` says whether the provider has applied it, which the store does
not see. Four commits. -/
private def solvSent (rate : Rat) (setup unit : Nat) (landed : Bool) : List Solvency.Event :=
  solvOpened solvA1 50 ++
    [solvDo (.ambiguousCreate solvT1 solvM1 ⟨1⟩ solvR1 solvC1 rate setup unit)] ++
    (if landed then [.createLands ⟨1⟩] else [])

/-- The engine stops waiting for that reply, at instant 0. `PRV-36`'s windows start here. Five
commits. -/
private def solvLost (rate : Rat) (setup unit : Nat) (landed : Bool) : List Solvency.Event :=
  solvSent rate setup unit landed ++ [solvDo (.endCreateWait ⟨1⟩)]

/-- The first order is looked up at instant `at_` and the provider answers `answer`. -/
private def solvLookup (at_ : Nat) (answer : Solvency.Finding) : List Solvency.Event :=
  [.lookup ⟨1⟩, .lookupReply ⟨1⟩ solvR1 at_ answer]

/-- That order attaches on what was found, with no rounding credit and no attachment. A cleanup it
needs is episode 1. -/
private def solvObserved : Solvency.Event := solvDo (.resolveObserved ⟨1⟩ 0 0 ⟨1⟩)

/-- The first incident: a failover with no outage at instant `at_` onto the first `n` commits. -/
private def solvIncident (n at_ : Nat) (acked : Bool) : Solvency.Event :=
  .crashAndFailover ⟨1, none, at_, true⟩ 0 (solvStandby n) acked

/-- A trace runs to a reachable state with the decidable property. -/
private theorem solvRun {g : Solvency.Guards}
    {creds : List (Solvency.AccountId × Solvency.CredentialId)} {evs : List Solvency.Event}
    (P : Solvency.SystemState → Prop) [DecidablePred P]
    (h : Solvency.runSatisfies g (solvStart creds) evs (fun s => decide (P s)) = true) :
    ∃ s, Solvency.run? g (solvStart creds) evs = some s ∧ Solvency.Reach g s ∧ P s := by
  obtain ⟨s, h1, h2, h3⟩ := Solvency.runSatisfies_sound (.init creds 10 5 20) h
  exact ⟨s, h1, h2, of_decide_eq_true h3⟩

/-- `b` refuses `ev` after `pre`, and `g` admits it there with the decidable property. -/
private def solvFlip (b g : Solvency.Guards) (s0 : Solvency.SystemState)
    (pre : List Solvency.Event) (ev : Solvency.Event)
    (p : Solvency.SystemState → Solvency.SystemState → Bool) : Bool :=
  match Solvency.run? b s0 pre with
  | none => false
  | some s =>
    (Solvency.step? b s ev).isNone &&
      match Solvency.step? g s ev with
      | none => false
      | some s' => p s s'

private theorem solvFlip_sound {b g : Solvency.Guards}
    {creds : List (Solvency.AccountId × Solvency.CredentialId)} {pre : List Solvency.Event}
    {ev : Solvency.Event} (P : Solvency.SystemState → Solvency.SystemState → Prop)
    [∀ s s', Decidable (P s s')]
    (h : solvFlip b g (solvStart creds) pre ev (fun s s' => decide (P s s')) = true) :
    ∃ s, Solvency.Reach b s ∧
      (∀ s', ¬Solvency.Step b s ev s') ∧
      ∃ s', Solvency.Step g s ev s' ∧ P s s' := by
  unfold solvFlip at h
  cases hr : Solvency.run? b (solvStart creds) pre with
  | none => simp [hr] at h
  | some s =>
    simp only [hr, Bool.and_eq_true, Option.isNone_iff_eq_none] at h
    cases hs : Solvency.step? g s ev with
    | none => simp [hs] at h
    | some s' =>
      simp only [hs, decide_eq_true_eq] at h
      refine ⟨s, Solvency.reach_of_run? (.init creds 10 5 20) hr, fun x hx => ?_, s', hs, h.2⟩
      rw [Solvency.Step, h.1] at hx
      cases hx

/-- `g` refuses `ev` after `pre`, and `current` admits it there with the decidable property. -/
private def solvBlocked (g : Solvency.Guards) (s0 : Solvency.SystemState)
    (pre : List Solvency.Event) (ev : Solvency.Event)
    (p : Solvency.SystemState → Solvency.SystemState → Bool) : Bool :=
  match Solvency.run? Solvency.current s0 pre with
  | none => false
  | some s =>
    (Solvency.step? g s ev).isNone &&
      match Solvency.step? Solvency.current s ev with
      | none => false
      | some s' => p s s'

private theorem solvBlocked_sound {g : Solvency.Guards}
    {creds : List (Solvency.AccountId × Solvency.CredentialId)} {pre : List Solvency.Event}
    {ev : Solvency.Event} (P : Solvency.SystemState → Solvency.SystemState → Prop)
    [∀ s s', Decidable (P s s')]
    (h : solvBlocked g (solvStart creds) pre ev (fun s s' => decide (P s s')) = true) :
    ∃ s, Solvency.Reach Solvency.current s ∧ (∀ s', ¬Solvency.Step g s ev s') ∧
      ∃ s', Solvency.Step Solvency.current s ev s' ∧ P s s' := by
  unfold solvBlocked at h
  cases hr : Solvency.run? Solvency.current (solvStart creds) pre with
  | none => simp [hr] at h
  | some s =>
    simp only [hr, Bool.and_eq_true, Option.isNone_iff_eq_none] at h
    cases hs : Solvency.step? Solvency.current s ev with
    | none => simp [hs] at h
    | some s' =>
      simp only [hs, decide_eq_true_eq] at h
      refine ⟨s, Solvency.reach_of_run? (.init creds 10 5 20) hr, fun x hx => ?_, s', hs, h.2⟩
      rw [Solvency.Step, h.1] at hx
      cases hx

/-- `current` admits `pre` and then refuses `ev`. -/
private def solvRefused (s0 : Solvency.SystemState) (pre : List Solvency.Event)
    (ev : Solvency.Event) : Prop :=
  (Solvency.run? Solvency.current s0 pre).isSome = true ∧
    Solvency.run? Solvency.current s0 (pre ++ [ev]) = none

private instance (s0 : Solvency.SystemState) (pre : List Solvency.Event) (ev : Solvency.Event) :
    Decidable (solvRefused s0 pre ev) := by
  unfold solvRefused; infer_instance

/-- The resource bills and nothing in the store or an alarm says so: `no_silent_zombie_billing`
refuted. -/
private def solvUnseen (s : Solvency.SystemState) (key : Solvency.ResourceKey) : Prop :=
  (s.env.res key).status = .billing ∧ ¬Solvency.TrackedWithActiveRunway s key ∧
    ¬Solvency.HasOpenEpisodeOrReconciliation s.db key ∧ ¬Solvency.SweepDue s key ∧
    ¬Solvency.IncidentAlarmActive s.db

private theorem solvUnseen_of {s : Solvency.SystemState} {key : Solvency.ResourceKey}
    (h : (s.env.res key).status = .billing ∧ s.db.machineList = [] ∧ s.db.unresolved = [] ∧
      s.db.reports = [] ∧ (Solvency.openIncident s.db).isNone = true) : solvUnseen s key := by
  obtain ⟨hb, hm, hu, hp, hi⟩ := h
  have hrow : ∀ m, s.db.machines m = none := fun m => by
    simp [Solvency.Db.machines, hm, Solvency.assocGet]
  refine ⟨hb, ?_, ?_, ?_, ?_⟩
  · rintro ⟨m, mr, h, _⟩; rw [hrow] at h; cases h
  · rintro (⟨m, mr, h, _⟩ | ⟨r, h, _⟩ | h)
    · rw [hrow] at h; cases h
    · rw [hu] at h; cases h
    · rw [hp] at h; cases h
  · rintro ⟨m, mr, h, _⟩; rw [hrow] at h; cases h
  · rintro ⟨inc, h, hc⟩
    simp [Solvency.openIncident, h, hc] at hi

/-- `SweepDue` for a machine with this row, as a decidable check. -/
private def solvDue (s : Solvency.SystemState) (m : MachineId) (key : Solvency.ResourceKey) :
    Bool :=
  match s.db.machines m with
  | none => false
  | some mr => decide (mr.key = key) && !mr.gone && decide (mr.runwayUntil ≤ s.env.now) &&
      !Solvency.openEpisodeOn s.db m

private theorem solvDue_sound {s : Solvency.SystemState} {m : MachineId}
    {key : Solvency.ResourceKey} (h : solvDue s m key = true) : Solvency.SweepDue s key := by
  unfold solvDue at h
  cases hm : s.db.machines m with
  | none => simp [hm] at h
  | some mr =>
    simp only [hm, Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true'] at h
    exact ⟨m, mr, hm, h.1.1.1, h.1.1.2, h.1.2, h.2⟩

/-! ### The journey -/

private def solvBalances (s : Solvency.SystemState) (t : TenantId) : Option (Int × Int) :=
  (s.db.tenants t).map (fun x => (x.ledgerSum, x.available))

/-- What the commitment opened for a machine under `order` still holds. -/
private def solvReserved (s : Solvency.SystemState) (t : TenantId) (m : MachineId)
    (order : Nat := 1) : Option Int :=
  (s.db.books.commitment t (m, ⟨order⟩)).map (·.reserved)

/-- A machine's stored runway date and the episode that has it fenced. -/
private def solvRunway (s : Solvency.SystemState) (m : MachineId) :
    Option (Nat × Option EpisodeId) :=
  (s.db.machines m).map (fun mr => (mr.runwayUntil, mr.fencedBy))

private def solvCredit (s : Solvency.SystemState) (m : MachineId) : Option Rat :=
  (s.db.machines m).map (·.roundingCredit)

private def solvJourneyCreds : List (Solvency.AccountId × Solvency.CredentialId) :=
  [(solvA1, solvK1), (solvA2, solvK1), (solvA3, solvK2)]

/-- Two tenants fund, order and pay their fees; three seconds pass and the first machine, priced at
`3/2` a second, is metered. -/
private def solvMetered : List Solvency.Event :=
  [ solvRates, solvDo (.enrolTenant solvT1), solvDo (.enrolTenant solvT2),
    solvDo (.deposit solvT1 1000), solvDo (.deposit solvT2 500),
    solvDo (.attributeDeposit solvT1 solvT2 100),
    solvDo (.openCommitment solvT1 solvM1 ⟨1⟩ solvA1 .create 200),
    solvDo (.openCommitment solvT2 solvM2 ⟨2⟩ solvA3 .create 60),
    solvDo (.provisionMachine solvT1 solvM1 ⟨1⟩ solvR1 solvC1 (3 / 2) 0 0 7 5),
    solvDo (.provisionMachine solvT2 solvM2 ⟨2⟩ solvR3 solvC2 2 0 0 0 0),
    solvDo (.postFee ⟨1⟩ 2),
    .elapse 3 [solvC1, solvC2],
    solvDo (.meterMachine solvM1 3) ]

/-- The period turns over, the same increment is metered again, and the second machine's account
ends. A fee from its order arrives after the commitment is released. -/
private def solvSettled (release : Bool) : List Solvency.Event :=
  solvMetered ++
  [ solvDo (.resetMeterPeriod solvM1), .elapse 3 [solvC1, solvC2],
    solvDo (.meterMachine solvM1 3),
    solvDo (.recordTerminated solvA3), solvDo (.recordGone solvM2),
    solvDo (if release then .releaseCommitment solvT2 solvM2 ⟨2⟩ else .takeSnapshot solvT2),
    solvDo (.postFee ⟨2⟩ 9) ]

/-- A request on the first account is answered with a refusal of the credential two accounts share. -/
private def solvRefusal (release : Bool) : List Solvency.Event :=
  solvSettled release ++ [.request solvA1, solvDo (.authRefusal ⟨solvA1, .plain⟩)]

/-- Both accounts get a new credential, a caught-up standby is promoted after four seconds down, and
recovery runs. Each argument leaves out one thing the close waits for. The meter posts at the end
where there is a rate to post at, for the seconds since the promotion: the four before it had none. -/
private def solvRecovery (release resolved siblingPass : Bool) (marks wait : Nat)
    (priced : List Solvency.CurrencyId) : List Solvency.Event :=
  solvRefusal release ++
  [ solvDo (.replaceCredential solvA1 solvK3), solvDo (.replaceCredential solvA2 solvK3),
    solvDo (.startParent ⟨9⟩),
    .crashAndFailover ⟨1, none, 10, true⟩ 4 (solvStandby 21) true ] ++
  List.replicate marks (solvDo .markStep) ++
  (if resolved then [solvDo (.resolveParent ⟨9⟩)] else []) ++
  [ solvDo (.accountPass solvA1), solvDo (.accountPass solvA2), .elapse wait priced,
    solvDo (.accountPass solvA1) ] ++
  (if siblingPass then [solvDo (.accountPass solvA2)] else []) ++
  (if priced.isEmpty then [] else [solvDo (.meterMachine solvM1 wait)])

private def solvClose : Solvency.Event := solvDo (.closeIncident 1)

private def solvClosedAt (s : Solvency.SystemState) : Option (Option Nat) :=
  s.db.incident.map (·.closedAt)

/-- The whole journey, checked at each stop. Three seconds at `3/2` is `9/2`: a debit of 5 and a
credit of `1/2`, beside 14 sat of fees. The period reset sets the credit to 0, so the same increment
costs 5 again and not 4. The four seconds down are the operator's `rate_outage` and are never
debited. The second machine's gone-write posts the 12 sat its six seconds at 2 come to, before its
commitment goes back. The fee that arrives after that is 9 sat of operator deficiency and leaves its
tenant alone. The refusal stops both accounts on the credential. The
close records its instant, and the alarm that was up before it is down. -/
@[req "LDG-9"]
theorem solvency_multi_tenant_positive_witness :
    (∃ s, Solvency.run? Solvency.current (solvStart solvJourneyCreds) solvMetered = some s ∧
      Solvency.Reach Solvency.current s ∧
      s.db.books.postings.head? = some ⟨⟨solvT1, solvM1, ⟨1⟩, solvR1, .usage⟩, 5, 5, true⟩ ∧
      solvCredit s solvM1 = some (1 / 2) ∧ s.db.books.feeComputed solvR1 = 14 ∧
      solvReserved s solvT1 solvM1 = some 181 ∧
      solvBalances s solvT1 = some (881, 700) ∧ solvBalances s solvT2 = some (600, 540)) ∧
    (∃ s, Solvency.run? Solvency.current (solvStart solvJourneyCreds)
        (solvMetered ++ [solvDo (.resetMeterPeriod solvM1)]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvCredit s solvM1 = some 0) ∧
    (∃ s, Solvency.run? Solvency.current (solvStart solvJourneyCreds) (solvSettled true) = some s ∧
      Solvency.Reach Solvency.current s ∧
      s.db.books.usageComputed solvR1 = 10 ∧ solvCredit s solvM1 = some (1 / 2) ∧
      s.db.books.postings.head? = some ⟨⟨solvT2, solvM2, ⟨2⟩, solvR3, .operationFee⟩, 9, 0, false⟩ ∧
      s.db.books.operatorDeficiency = 9 ∧ s.db.books.absorbedOn solvR3 = 9 ∧
      solvBalances s solvT2 = some (588, 588)) ∧
    (∃ s, Solvency.run? Solvency.current (solvStart solvJourneyCreds) (solvRefusal true) = some s ∧
      Solvency.Reach Solvency.current s ∧
      s.db.status solvA1 = .authHalted ∧ s.db.status solvA2 = .authHalted ∧
      s.db.status solvA3 = .terminated ∧
      Solvency.mayDispatch Solvency.current s solvA2 = false) ∧
    (∃ s, Solvency.run? Solvency.current (solvStart solvJourneyCreds)
        (solvRecovery true true true 3 10 [solvC1]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvClosedAt s = some none) ∧
    (∃ s, Solvency.run? Solvency.current (solvStart solvJourneyCreds)
        (solvRecovery true true true 3 10 [solvC1] ++ [solvClose]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvClosedAt s = some (some 20) ∧
      (Solvency.openIncident s.db).isNone = true ∧
      s.db.books.usageComputed solvR1 = 25 ∧ solvCredit s solvM1 = some (1 / 2) ∧
      s.db.books.outageSecs solvR1 = 4 ∧
      solvBalances s solvT1 = some (861, 700) ∧ solvReserved s solvT1 solvM1 = some 161 ∧
      solvBalances s solvT2 = some (588, 588) ∧
      s.db.books.customerDebits = 51 ∧ s.db.books.operatorDeficiency = 9 ∧
      s.db.books.totalDeposits = 1500 ∧
      s.db.books.totalDeposits - s.db.books.customerDebits = s.db.books.tenantBalances) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_, solvRun _ ?_, solvRun _ ?_, solvRun _ ?_, solvRun _ ?_⟩ <;>
    decide +kernel

/-- `STO-56`, one condition at a time. The journey's close is admitted, and leaving out any one of
these refuses it with the alarm still up: step (3); the grace and rate-present time; rate-present
time alone; the waiting parent's resolution; the second pass on the sibling account; the release of
the commitment on the terminated account. On an empty fleet the grace alone still holds it. -/
@[req "STO-56"]
theorem solvency_recovery_close_waits_for_every_condition :
    let s0 := solvStart solvJourneyCreds
    let empty (wait : Nat) : List Solvency.Event :=
      [ solvIncident 0 0 true, solvDo .markStep, solvDo .markStep, solvDo .markStep,
        solvDo (.accountPass solvA1), .elapse wait [],
        solvDo (.accountPass solvA1) ]
    (Solvency.run? Solvency.current s0
      (solvRecovery true true true 3 10 [solvC1] ++ [solvClose])).isSome = true ∧
    solvRefused s0 (solvRecovery true true true 2 10 [solvC1]) solvClose ∧
    solvRefused s0 (solvRecovery true true true 3 9 [solvC1]) solvClose ∧
    solvRefused s0 (solvRecovery true true true 3 10 []) solvClose ∧
    solvRefused s0 (solvRecovery true false true 3 10 [solvC1]) solvClose ∧
    solvRefused s0 (solvRecovery true true false 3 10 [solvC1]) solvClose ∧
    solvRefused s0 (solvRecovery false true true 3 10 [solvC1]) solvClose ∧
    solvRefused solvOne (empty 9) solvClose ∧
    (Solvency.run? Solvency.current solvOne (empty 10 ++ [solvClose])).isSome = true := by
  decide +kernel

/-! ### One guard off at a time -/

/-- `LDG-31`: a 20 sat increment against a 10 sat commitment. The clamp stops at zero and books 10
to the operator. Without it the commitment goes negative, refuting
`multi_tenant_ledger_conservation`. -/
@[req "LDG-31"]
theorem solvency_unclamped_debit_breaks_conservation :
    let evs := solvOrdered 10 5 ++ [.elapse 4 [solvC1], solvDo (.meterMachine solvM1 4)]
    (∃ s, Solvency.run? Solvency.current solvOne evs = some s ∧
      Solvency.Reach Solvency.current s ∧
      solvReserved s solvT1 solvM1 = some 0 ∧ s.db.books.operatorDeficiency = 10) ∧
    (∃ s, Solvency.run? { Solvency.current with clampAtCommitment := false } solvOne evs = some s ∧
      Solvency.Reach { Solvency.current with clampAtCommitment := false } s ∧
      solvReserved s solvT1 solvM1 = some (-10)) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-39` and `OPS-33`: the first create's wait ends at instant 3 with its reply lost. The search
asked 19 seconds later comes back empty and does not release the commitment; neither does having
asked nothing at all. The one asked after the twenty seconds of the negative window, on a channel that
cannot be made authoritative, does, and the whole balance goes to a second machine. A later lookup
finds the order after all and its parked setup fee settles. The operator absorbs it. Without the guard
it comes out of an `available` that is already 0, refuting
`multi_tenant_clamping_and_solvency_floor`. -/
@[req "LDG-39"]
theorem solvency_released_fee_breaks_floor :
    let lost := solvOpened solvA1 100 ++
      [ solvDo (.ambiguousCreate solvT1 solvM1 ⟨1⟩ solvR1 solvC1 5 9 0), .createLands ⟨1⟩,
        .elapse 3 [solvC1], solvDo (.endCreateWait ⟨1⟩) ]
    let release := solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩)
    let evs := lost ++ [.elapse 20 [solvC1]] ++ solvLookup 23 (.empty false) ++
      [release, solvDo (.openCommitment solvT1 solvM2 ⟨2⟩ solvA1 .create 100)] ++
      solvLookup 23 .found ++ [solvObserved]
    solvRefused solvOne (lost ++ [.elapse 19 [solvC1]] ++ solvLookup 22 (.empty false)) release ∧
    solvRefused solvOne (lost ++ [.elapse 20 [solvC1]]) release ∧
    solvRefused solvOne (lost ++ [.elapse 20 [solvC1]] ++ solvLookup 23 .found) release ∧
    (∃ s, Solvency.run? Solvency.current solvOne evs = some s ∧
      Solvency.Reach Solvency.current s ∧
      solvBalances s solvT1 = some (100, 0) ∧ s.db.books.operatorDeficiency = 9) ∧
    (∃ s, Solvency.run? { Solvency.current with releasedDebitIsOperators := false } solvOne evs =
        some s ∧
      Solvency.Reach { Solvency.current with releasedDebitIsOperators := false } s ∧
      solvBalances s solvT1 = some (91, -9) ∧ s.db.books.operatorDeficiency = 0) := by
  refine ⟨?_, ?_, ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- The first order's commitment goes back at the negative window, a replacement create of 40 is opened
as order 2 for the same machine id, and then a lookup finds the first order and it attaches, at
instant 20 and at 1 a second. Its cleanup is episode 1. Eight commits. -/
private def solvReplaced : List Solvency.Event :=
  solvLost 1 9 4 true ++ [.elapse 20 [solvC1]] ++ solvLookup 20 (.empty false) ++
    [ solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩),
      solvDo (.openCommitment solvT1 solvM1 ⟨2⟩ solvA1 .create 40) ] ++
    solvLookup 20 .found ++ [solvObserved]

/-- `LDG-39` and `LDG-67`: the lost create parks a setup fee of 9 and a prepaid unit of 4. Observed
while its commitment is open, both draw on it: 13 of 50. Released first, at the negative window,
with a replacement create of 40 opened for the same machine, both are the operator's and so is a
later fee of 3 from that order; the replacement keeps its 40. Matching a commitment by purpose and
machine alone charges the replacement 16, refuting `observed_after_release_is_operator_deficiency`
and `late_fee_never_draws_on_a_replacement`. -/
@[req "LDG-67"]
theorem solvency_replacement_commitment_pays_late_fees :
    let replaced := solvReplaced ++ [solvDo (.postFee ⟨1⟩ 3)]
    let gOff : Solvency.Guards := { Solvency.current with debitsBoundToOrder := false }
    (∃ s, Solvency.run? Solvency.current solvOne
        (solvLost 1 9 4 true ++ [.elapse 5 [solvC1]] ++ solvLookup 5 .found ++ [solvObserved]) =
          some s ∧
      Solvency.Reach Solvency.current s ∧ solvReserved s solvT1 solvM1 = some 37 ∧
      s.db.books.operatorDeficiency = 0 ∧ s.db.unresolved = [] ∧ s.db.episodeList = [] ∧
      solvRunway s solvM1 = some (42, none)) ∧
    (∃ s, Solvency.run? Solvency.current solvOne replaced = some s ∧
      Solvency.Reach Solvency.current s ∧ solvReserved s solvT1 solvM1 2 = some 40 ∧
      solvReserved s solvT1 solvM1 = none ∧
      solvBalances s solvT1 = some (100, 60) ∧ s.db.books.operatorDeficiency = 16 ∧
      s.db.unresolved = []) ∧
    (∃ s, Solvency.run? gOff solvOne replaced = some s ∧ Solvency.Reach gOff s ∧
      solvReserved s solvT1 solvM1 2 = some 24 ∧ solvBalances s solvT1 = some (84, 60) ∧
      s.db.books.operatorDeficiency = 0) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-62` and `OPS-36`, with the replacement's 40 still open under the machine id: the attached
machine's cleanup window is open, and an extension of 30 under order 3 commits before the fence. The
cleanup aborts, with the date at 50. The machine is then extended again by 10. A late fee of 3 from its
own create is the operator's and five metered seconds come out of the extension. All along the
replacement holds its 40. An extension that asks for more than the 60 available is refused, and so is
one after the fence. -/
@[req "LDG-62"]
theorem solvency_extension_opens_beside_a_replacement :
    let extend (amount : Int) := solvDo (.openRunway solvT1 solvM1 ⟨3⟩ amount)
    let decided := solvDo (.decideCancellation ⟨1⟩)
    let extended := solvReplaced ++ [extend 30, decided]
    (∃ s, Solvency.run? Solvency.current solvOne extended = some s ∧
      Solvency.Reach Solvency.current s ∧ s.db.episodeList = [(⟨1⟩, ⟨solvM1, .closed .funded, 0, none⟩)] ∧
      solvRunway s solvM1 = some (50, none) ∧ solvReserved s solvT1 solvM1 3 = some 30 ∧
      solvReserved s solvT1 solvM1 2 = some 40 ∧ solvBalances s solvT1 = some (100, 30)) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (extended ++
        [ solvDo (.extendCommitment solvT1 solvM1 10), solvDo (.postFee ⟨1⟩ 3),
          solvDo (.meterMachine solvM1 5) ]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvReserved s solvT1 solvM1 3 = some 35 ∧
      solvReserved s solvT1 solvM1 2 = some 40 ∧ solvBalances s solvT1 = some (95, 20) ∧
      s.db.books.customerDebits = 5 ∧ s.db.books.operatorDeficiency = 16) ∧
    solvRefused solvOne solvReplaced (extend 61) ∧
    solvRefused solvOne (solvReplaced ++ [decided]) (extend 30) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_, ?_, ?_⟩ <;> decide +kernel

/-- `LDG-32` and `LDG-39`: a create resolved absent gives its whole reservation back. Where the
order landed and the machine is gone, the lookup may not be sent before the visibility window, and
nothing resolves without it; once it has read the machine gone the parked 13 are the operator's and
the tenant's 100 are all available again. Where nothing landed, that takes an authoritative search
asked after the negative window and costs nobody anything: one asked a second earlier, or one that
cannot be made authoritative, does not do. Neither order can be observed afterwards. -/
@[req "LDG-32"]
theorem solvency_absent_returns_the_reservation :
    let gone := solvLost 1 9 4 true ++ [.providerStop solvR1]
    let never := solvLost 1 9 4 false
    let absent := solvDo (.resolveAbsent ⟨1⟩)
    solvRefused solvOne (gone ++ [.elapse 4 [solvC1]]) (.lookup ⟨1⟩) ∧
    solvRefused solvOne (gone ++ [.elapse 5 [solvC1]]) absent ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (gone ++ [.elapse 5 [solvC1]] ++ solvLookup 5 .gone) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvBalances s solvT1 = some (100, 50) ∧
      solvReserved s solvT1 solvM1 = some 50) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (gone ++ [.elapse 5 [solvC1]] ++ solvLookup 5 .gone ++ [absent]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvBalances s solvT1 = some (100, 100) ∧
      solvReserved s solvT1 solvM1 = none ∧ s.db.books.customerDebits = 0 ∧
      s.db.books.operatorDeficiency = 13 ∧ s.db.unresolved = [] ∧ s.db.machineList = []) ∧
    solvRefused solvOne (gone ++ [.elapse 5 [solvC1]] ++ solvLookup 5 .gone ++ [absent])
      solvObserved ∧
    solvRefused solvOne (never ++ [.elapse 19 [solvC1]] ++ solvLookup 19 (.empty true)) absent ∧
    solvRefused solvOne (never ++ [.elapse 20 [solvC1]] ++ solvLookup 20 (.empty false)) absent ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (never ++ [.elapse 20 [solvC1]] ++ solvLookup 20 (.empty true) ++ [absent]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvBalances s solvT1 = some (100, 100) ∧
      solvReserved s solvT1 solvM1 = none ∧ s.db.books.operatorDeficiency = 0 ∧
      s.db.unresolved = []) ∧
    solvRefused solvOne (never ++ [.elapse 20 [solvC1]] ++ solvLookup 20 (.empty true) ++ [absent])
      solvObserved := by
  refine ⟨?_, ?_, solvRun _ ?_, solvRun _ ?_, ?_, ?_, ?_, solvRun _ ?_, ?_⟩ <;> decide +kernel

/-- `OPS-27`: the order landed, the machine is already gone and the lookup says so. Attaching it is
refused. Where that answer is taken for a match, a row is written for a machine that is not there and
its tenant pays 13 for it, refuting `attach_needs_a_recorded_match`. -/
@[req "OPS-27"]
theorem solvency_attaching_a_gone_machine_debits_its_tenant :
    ∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s solvObserved s') ∧
      ∃ s', Solvency.Step { Solvency.current with observeConfirmsPresence := false } s
          solvObserved s' ∧
        (s.env.res solvR1).status = .stopped ∧ solvBalances s' solvT1 = some (87, 50) ∧
        (s'.db.machines solvM1).map (·.gone) = some false := by
  exact solvFlip_sound (creds := [(solvA1, solvK1)])
    (pre := solvLost 1 9 4 true ++ [.providerStop solvR1, .elapse 5 [solvC1]] ++
      solvLookup 5 .gone)
    (fun s s' => (s.env.res solvR1).status = .stopped ∧ solvBalances s' solvT1 = some (87, 50) ∧
      (s'.db.machines solvM1).map (·.gone) = some false) (by decide +kernel)

/-- `OPS-27` and `LDG-39`: one lookup found the machine, the provider then stopped it, and a later lookup
read it gone. The earlier match no longer counts. The attach is refused with both answers on record, and
the create resolves absent: the parked 13 are the operator's and all of the tenant's 100 are available.
Without the guard the old match still attaches a machine that is known to be gone and its tenant pays
the 13, refuting `recorded_gone_never_attaches`. -/
@[req "OPS-27"]
theorem solvency_earlier_match_outlives_a_recorded_gone :
    let evs := solvLost 1 9 4 true ++ [.elapse 5 [solvC1]] ++ solvLookup 5 .found ++
      [.providerStop solvR1, .elapse 1 [solvC1]] ++ solvLookup 6 .gone
    (∃ s, Solvency.run? Solvency.current solvOne (evs ++ [solvDo (.resolveAbsent ⟨1⟩)]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvBalances s solvT1 = some (100, 100) ∧
      s.db.books.customerDebits = 0 ∧ s.db.books.operatorDeficiency = 13 ∧
      s.db.unresolved = [] ∧ s.db.machineList = []) ∧
    ∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s solvObserved s') ∧
      ∃ s', Solvency.Step { Solvency.current with observeConfirmsPresence := false } s
          solvObserved s' ∧
        s.env.findings.map (·.result) = [.gone, .found] ∧ solvBalances s' solvT1 = some (87, 50) ∧
        (s'.db.machines solvM1).map (·.gone) = some false := by
  refine ⟨solvRun _ (by decide +kernel), ?_⟩
  exact solvFlip_sound (creds := [(solvA1, solvK1)])
    (pre := solvLost 1 9 4 true ++ [.elapse 5 [solvC1]] ++ solvLookup 5 .found ++
      [.providerStop solvR1, .elapse 1 [solvC1]] ++ solvLookup 6 .gone)
    (fun s s' => s.env.findings.map (·.result) = [.gone, .found] ∧
      solvBalances s' solvT1 = some (87, 50) ∧
      (s'.db.machines solvM1).map (·.gone) = some false) (by decide +kernel)

/-- The order's account is refused by the provider, and only then is the resolution due. `landed` says
whether the order was applied. -/
private def solvHaltedCreate (landed : Bool) : List Solvency.Event :=
  solvLost 1 9 4 landed ++
    [.request solvA1, solvDo (.authRefusal ⟨solvA1, .plain⟩), .elapse 20 [solvC1]]

/-- `PRV-41` and `OPS-27`: "a prevented search or confirming read is no evidence of absence,
settlement or release". On the halted account the lookup is refused, so nothing is known of the order
and it resolves neither way, nor does its commitment go back. A lookup that was answered before the
halt still counts, and the order attaches on it. Resolving with no answer recorded attaches a machine
nobody asked about, and calls absent an order that landed: it bills on with nothing to say so,
refuting `halted_create_resolves_on_earlier_evidence`, `absent_needs_recorded_absence` and
`no_silent_zombie_billing`. -/
@[req "PRV-41"]
theorem solvency_unasked_provider_resolves_a_create :
    let absent := solvDo (.resolveAbsent ⟨1⟩)
    let gOff : Solvency.Guards := { Solvency.current with resolutionReadsEvidence := false }
    solvRefused solvOne (solvHaltedCreate true) (.lookup ⟨1⟩) ∧
    solvRefused solvOne (solvHaltedCreate false) absent ∧
    solvRefused solvOne (solvHaltedCreate true) (solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩)) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (solvLost 1 9 4 true ++ [.elapse 5 [solvC1]] ++ solvLookup 5 .found ++
          [.request solvA1, solvDo (.authRefusal ⟨solvA1, .plain⟩), solvObserved]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.db.status solvA1 = .authHalted ∧
      (s.db.machines solvM1).isSome = true) ∧
    (∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s solvObserved s') ∧
      ∃ s', Solvency.Step gOff s solvObserved s' ∧ s.db.status solvA1 = .authHalted ∧
        s.env.findings = [] ∧ (s'.db.machines solvM1).isSome = true) ∧
    (∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s absent s') ∧
      ∃ s', Solvency.Step gOff s absent s' ∧ s.db.status solvA1 = .authHalted ∧
        s.env.findings = [] ∧ solvUnseen s' solvR1) := by
  refine ⟨by decide +kernel, by decide +kernel, by decide +kernel, solvRun _ (by decide +kernel),
    ?_, ?_⟩
  · exact solvFlip_sound (creds := [(solvA1, solvK1)]) (pre := solvHaltedCreate true)
      (fun s s' => s.db.status solvA1 = .authHalted ∧ s.env.findings = [] ∧
        (s'.db.machines solvM1).isSome = true) (by decide +kernel)
  · obtain ⟨s, hr, hn, s', hs, h1, h2, hp⟩ := solvFlip_sound (b := Solvency.current)
      (g := { Solvency.current with resolutionReadsEvidence := false })
      (creds := [(solvA1, solvK1)]) (pre := solvHaltedCreate true)
      (ev := solvDo (.resolveAbsent ⟨1⟩))
      (fun s s' => s.db.status solvA1 = .authHalted ∧ s.env.findings = [] ∧
        (s'.env.res solvR1).status = .billing ∧ s'.db.machineList = [] ∧ s'.db.unresolved = [] ∧
        s'.db.reports = [] ∧ (Solvency.openIncident s'.db).isNone = true) (by decide +kernel)
    exact ⟨s, hr, hn, s', hs, h1, h2, solvUnseen_of hp⟩

/-- An order is sent at 0 and the engine stops waiting for its reply at 15, with nothing landed. A search
asked at 20 comes back empty, and the order lands after that. -/
private def solvSlowCreate : List Solvency.Event :=
  solvSent 1 0 0 false ++
    [.elapse 15 [solvC1], solvDo (.endCreateWait ⟨1⟩), .elapse 5 [solvC1]] ++
    solvLookup 20 (.empty true) ++ [.createLands ⟨1⟩]

/-- `PRV-36`: the windows run "from the end of the mutating call's wait", here instant 15, and ending the
wait does not stop the order. The search asked at 20 is inside the negative window, so its empty answer
resolves nothing, and the order lands straight after it. At 35 the same search can only find the machine,
and it attaches. Counted from the dispatch, the negative window is over at 20: the create is called
absent and the machine bills on with nothing to say so, refuting `absent_needs_recorded_absence`,
`no_create_resolves_while_its_order_is_in_flight` and `no_silent_zombie_billing`. -/
@[req "PRV-36"]
theorem solvency_window_from_dispatch_misses_a_late_landing :
    let absent := solvDo (.resolveAbsent ⟨1⟩)
    let gOff : Solvency.Guards := { Solvency.current with windowsRunFromWaitEnd := false }
    solvRefused solvOne (solvSent 1 0 0 false ++ [.elapse 15 [solvC1],
      solvDo (.endCreateWait ⟨1⟩), .elapse 4 [solvC1]]) (.lookup ⟨1⟩) ∧
    solvRefused solvOne (solvSlowCreate ++ [.elapse 15 [solvC1], .lookup ⟨1⟩])
      (.lookupReply ⟨1⟩ solvR1 35 (.empty true)) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (solvSlowCreate ++ [.elapse 15 [solvC1]] ++
        solvLookup 35 .found ++ [solvObserved]) = some s ∧ Solvency.Reach Solvency.current s ∧
      s.env.waitEnd ⟨1⟩ = some 15 ∧ (s.env.res solvR1).startedAt = 20 ∧
      (s.db.machines solvM1).map (·.billableFrom) = some 20 ∧ s.db.unresolved = []) ∧
    ∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s absent s') ∧
      ∃ s', Solvency.Step gOff s absent s' ∧ solvUnseen s' solvR1 := by
  refine ⟨by decide +kernel, by decide +kernel, solvRun _ (by decide +kernel), ?_⟩
  obtain ⟨s, hr, hn, s', hs, hp⟩ := solvFlip_sound (b := Solvency.current)
    (g := { Solvency.current with windowsRunFromWaitEnd := false })
    (creds := [(solvA1, solvK1)]) (pre := solvSlowCreate)
    (ev := solvDo (.resolveAbsent ⟨1⟩))
    (fun _ s' => (s'.env.res solvR1).status = .billing ∧ s'.db.machineList = [] ∧
      s'.db.unresolved = [] ∧ s'.db.reports = [] ∧
      (Solvency.openIncident s'.db).isNone = true) (by decide +kernel)
  exact ⟨s, hr, hn, s', hs, solvUnseen_of hp⟩

/-- `OPS-27` and `OPS-36`: an order may land even after its commitment went back. The search asked past the
negative window cannot be made authoritative, so its empty answer releases the 50 and leaves the order
unresolved. The order lands at 20, a lookup finds it, and it attaches with its cleanup open and its 13
sat of fees the operator's. An authoritative search asked at the same instant is final: nothing lands
afterwards. -/
@[req "OPS-27"]
theorem solvency_order_lands_after_its_release :
    let waited := solvLost 1 9 4 false ++ [.elapse 20 [solvC1]]
    (∃ s, Solvency.run? Solvency.current solvOne (waited ++ solvLookup 20 (.empty false) ++
        [solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩), .createLands ⟨1⟩] ++ solvLookup 20 .found ++
        [solvObserved]) = some s ∧ Solvency.Reach Solvency.current s ∧
      (s.env.res solvR1).startedAt = 20 ∧ solvBalances s solvT1 = some (100, 100) ∧
      s.db.episodeList = [(⟨1⟩, ⟨solvM1, .attempting, 0, none⟩)] ∧ s.db.books.operatorDeficiency = 13) ∧
    solvRefused solvOne (waited ++ solvLookup 20 (.empty true)) (.createLands ⟨1⟩) := by
  refine ⟨solvRun _ ?_, ?_⟩ <;> decide +kernel

/-- `PRV-36`: the wait ends at 0 in a commit nobody acknowledged, a lookup asked at 5 reads the machine
gone, and the failover takes the wait-end away. Written again at 5 it still says 0, so the answer in
hand is timely and settles the order there and then. -/
@[req "PRV-36"]
theorem solvency_replayed_wait_end_keeps_its_evidence :
    let lost := solvSent 1 9 4 true ++ [ .exec (.endCreateWait ⟨1⟩) false, .providerStop solvR1,
      .elapse 5 [solvC1] ] ++ solvLookup 5 .gone ++ [solvIncident 4 5 true]
    let absent := solvDo (.resolveAbsent ⟨1⟩)
    solvRefused solvOne lost absent ∧
    (∃ s, Solvency.run? Solvency.current solvOne (lost ++ [solvDo (.endCreateWait ⟨1⟩)]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.env.now = 5 ∧
      s.db.unresolved.map (·.waitEndedAt) = [some 0]) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (lost ++ [solvDo (.endCreateWait ⟨1⟩), absent]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.env.now = 5 ∧ s.db.unresolved = [] ∧
      solvBalances s solvT1 = some (100, 100)) := by
  refine ⟨?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `PRV-36`: the same trace where a wait-end written again records its own instant. The wait now ends at
5, the answer asked at 5 is too early for it, and the *absent* resolution it was good for is refused with
the order still unresolved. That refutes `a_wait_ends_at_one_instant` and
`a_replayed_wait_end_keeps_timely_evidence`. -/
@[req "PRV-36"]
theorem solvency_restarted_wait_discards_timely_evidence :
    let replayed := solvSent 1 9 4 true ++ [ .exec (.endCreateWait ⟨1⟩) false, .providerStop solvR1,
      .elapse 5 [solvC1] ] ++ solvLookup 5 .gone ++
      [solvIncident 4 5 true, solvDo (.endCreateWait ⟨1⟩)]
    let absent := solvDo (.resolveAbsent ⟨1⟩)
    let gOff : Solvency.Guards := { Solvency.current with waitEndsOnce := false }
    (Solvency.run? Solvency.current solvOne (replayed ++ [absent])).isSome = true ∧
    (∃ s, Solvency.run? gOff solvOne replayed = some s ∧ Solvency.Reach gOff s ∧
      s.db.unresolved.map (·.waitEndedAt) = [some 5] ∧
      s.env.findings.map (fun f => (f.result, f.askedAt)) = [(.gone, 5)]) ∧
    Solvency.run? gOff solvOne (replayed ++ [absent]) = none := by
  refine ⟨?_, solvRun _ ?_, ?_⟩ <;> decide +kernel

/-- `OPS-33`: a lookup at 5 matches the order while its machine is still being provisioned. It attaches
nothing, and the searches that come back empty past the negative window then neither release the
commitment nor resolve the order absent. The machine lands, is found, and attaches on its own 50. -/
@[req "OPS-33"]
theorem solvency_in_progress_match_holds_its_commitment :
    let matched := solvLost 1 9 4 false ++ [.elapse 5 [solvC1]] ++ solvLookup 5 .provisioning
    let searched (final : Bool) := matched ++ [.elapse 15 [solvC1]] ++ solvLookup 20 (.empty final)
    let release := solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩)
    solvRefused solvOne matched solvObserved ∧
    solvRefused solvOne (searched false) release ∧ solvRefused solvOne (searched true) release ∧
    solvRefused solvOne (searched true) (solvDo (.resolveAbsent ⟨1⟩)) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (searched false ++ [.createLands ⟨1⟩] ++ solvLookup 20 .found ++ [solvObserved]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvReserved s solvT1 solvM1 = some 37 ∧
      s.db.books.operatorDeficiency = 0 ∧ s.db.unresolved = []) := by
  refine ⟨?_, ?_, ?_, ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `OPS-33`: the match at 5 against an authoritative search that comes back empty at 20. The order stays
among those on their way and lands, and the machine is found and pays its fees from its own commitment.
Without the guard that search takes the order out, so the machine the provider is building can no longer
land in the model; and an empty search that cannot be made authoritative gives the commitment back, the
machine lands all the same and its 13 sat of fees fall on the operator. That refutes
`a_matched_order_outlives_an_empty_search` and `in_progress_match_holds_the_commitment`. -/
@[req "OPS-33"]
theorem solvency_empty_search_erases_a_matched_order :
    let searched (final : Bool) := solvLost 1 9 4 false ++ [.elapse 5 [solvC1]] ++
      solvLookup 5 .provisioning ++ [.elapse 15 [solvC1]] ++ solvLookup 20 (.empty final)
    let lands : Solvency.Event := .createLands ⟨1⟩
    let release := solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩)
    let gOff : Solvency.Guards := { Solvency.current with matchOutlivesEmptySearch := false }
    (∃ s, Solvency.run? Solvency.current solvOne (searched true) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.env.creates.map (·.order) = [⟨1⟩] ∧
      s.db.unresolved.map (·.order) = [⟨1⟩]) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (searched true ++ [lands] ++ solvLookup 20 .found ++ [solvObserved]) = some s ∧
      Solvency.Reach Solvency.current s ∧ (s.env.res solvR1).status = .billing ∧
      solvReserved s solvT1 solvM1 = some 37 ∧ s.db.books.operatorDeficiency = 0) ∧
    solvRefused solvOne (searched false) release ∧
    (∃ s, Solvency.run? gOff solvOne (searched true) = some s ∧ Solvency.Reach gOff s ∧
      s.env.creates = [] ∧ s.db.unresolved.map (·.order) = [⟨1⟩]) ∧
    Solvency.run? gOff solvOne (searched true ++ [lands]) = none ∧
    (∃ s, Solvency.run? gOff solvOne
        (searched false ++ [release, lands] ++ solvLookup 20 .found ++ [solvObserved]) = some s ∧
      Solvency.Reach gOff s ∧ (s.env.res solvR1).status = .billing ∧
      solvReserved s solvT1 solvM1 = none ∧ s.db.books.operatorDeficiency = 13) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_, ?_, solvRun _ ?_, ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- An order whose commitment went back at the negative window is found after all, at instant 20.
Its cleanup is episode 1. Seven commits. -/
private def solvLateAttach : List Solvency.Event :=
  solvLost 1 9 4 true ++ [.elapse 20 [solvC1]] ++ solvLookup 20 (.empty false) ++
    [solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩)] ++ solvLookup 20 .found ++ [solvObserved]

/-- `OPS-36`: the late attach opens its cleanup in its own commit, with the 13 sat of fees the
operator's and the tenant's 100 untouched. Without the guard the machine runs on with no funding and
no episode, refuting `attach_is_funded_or_has_its_cleanup`. -/
@[req "OPS-36"]
theorem solvency_late_attach_without_cleanup :
    let gOff : Solvency.Guards := { Solvency.current with lateAttachEnqueuesCleanup := false }
    (∃ s, Solvency.run? Solvency.current solvOne solvLateAttach = some s ∧
      Solvency.Reach Solvency.current s ∧ s.db.episodeList = [(⟨1⟩, ⟨solvM1, .attempting, 0, none⟩)] ∧
      solvRunway s solvM1 = some (20, none) ∧ solvBalances s solvT1 = some (100, 100) ∧
      s.db.books.operatorDeficiency = 13) ∧
    (∃ s, Solvency.run? gOff solvOne solvLateAttach = some s ∧ Solvency.Reach gOff s ∧
      (s.env.res solvR1).status = .billing ∧ s.db.episodeList = [] ∧
      solvReserved s solvT1 solvM1 = none ∧ solvDue s solvM1 solvR1 = true) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `OPS-36` and `LDG-62`: the late-attached machine survives. An extension of 40 commits before the
fence, opens a commitment of its own, and the cleanup aborts with the date at 60. A fee of 3 that
then arrives for the old order is the operator's: the 40 stay whole and no customer has been
debited. With no extension the same cleanup fences the machine, and from then on the extension is
refused. -/
@[req "OPS-36"]
theorem solvency_late_attach_survives_by_extension :
    let extend := solvDo (.openRunway solvT1 solvM1 ⟨2⟩ 40)
    let decided := solvDo (.decideCancellation ⟨1⟩)
    (∃ s, Solvency.run? Solvency.current solvOne
        (solvLateAttach ++ [extend, decided, solvDo (.postFee ⟨1⟩ 3)]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.db.episodeList = [(⟨1⟩, ⟨solvM1, .closed .funded, 0, none⟩)] ∧
      solvRunway s solvM1 = some (60, none) ∧ solvReserved s solvT1 solvM1 2 = some 40 ∧
      solvBalances s solvT1 = some (100, 60) ∧ s.db.books.customerDebits = 0 ∧
      s.db.books.operatorDeficiency = 16 ∧
      s.db.books.totalDeposits - s.db.books.customerDebits = s.db.books.tenantBalances) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (solvLateAttach ++ [decided]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvRunway s solvM1 = some (20, some ⟨1⟩)) ∧
    solvRefused solvOne (solvLateAttach ++ [decided]) extend := by
  refine ⟨solvRun _ ?_, solvRun _ ?_, ?_⟩ <;> decide +kernel

/-- `LDG-35`: a second open of 80 against 20 left. Authorized against an earlier read it is
admitted and `available` falls to -60. -/
@[req "LDG-35"]
theorem solvency_stale_snapshot_breaks_floor :
    ∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s
        (solvDo (.openCommitment solvT1 solvM2 ⟨2⟩ solvA1 .create 80)) s') ∧
      ∃ s', Solvency.Step { Solvency.current with serializedAuth := false } s
          (solvDo (.openCommitment solvT1 solvM2 ⟨2⟩ solvA1 .create 80)) s' ∧
        solvBalances s' solvT1 = some (100, -60) := by
  exact solvFlip_sound (creds := [(solvA1, solvK1)])
    (pre := [ solvRates, solvDo (.enrolTenant solvT1), solvDo (.deposit solvT1 100),
      solvDo (.takeSnapshot solvT1),
      solvDo (.openCommitment solvT1 solvM1 ⟨1⟩ solvA1 .create 80) ])
    (fun _ s' => solvBalances s' solvT1 = some (100, -60)) (by decide +kernel)

/-- `OPS-27`: with the record the resource is an unresolved create; without it the resource bills and
nothing says so. -/
@[req "OPS-27"]
theorem solvency_untracked_order_creates_zombie_billing :
    (∃ s, Solvency.run? Solvency.current solvOne (solvSent 1 0 0 true) = some s ∧
      Solvency.Reach Solvency.current s ∧
      (s.env.res solvR1).status = .billing ∧ s.db.Awaits solvR1) ∧
    (∃ s, Solvency.Reach { Solvency.current with trackProviderOrders := false } s ∧
      solvUnseen s solvR1) := by
  refine ⟨solvRun _ (by decide +kernel), ?_⟩
  obtain ⟨s, _, hr, hp⟩ := solvRun (g := { Solvency.current with trackProviderOrders := false })
    (creds := [(solvA1, solvK1)]) (evs := solvSent 1 0 0 true)
    (fun s => (s.env.res solvR1).status = .billing ∧ s.db.machineList = [] ∧
      s.db.unresolved = [] ∧ s.db.reports = [] ∧ (Solvency.openIncident s.db).isNone = true)
    (by decide +kernel)
  exact ⟨s, hr, solvUnseen_of hp⟩

private def solvBeforeCrash : List Solvency.Event :=
  [ solvRates, solvDo (.enrolTenant solvT1), solvDo (.deposit solvT1 1000),
    solvDo (.openCommitment solvT1 solvM1 ⟨1⟩ solvA1 .create 500),
    solvDo (.provisionMachine solvT1 solvM1 ⟨1⟩ solvR1 solvC1 10 0 0 3 0), .elapse 5 [solvC1],
    solvDo (.meterMachine solvM1 5) ]

/-- The failover after a two-second outage, onto a standby holding the first `n` commits. -/
private def solvCrash (n outage : Nat) : Solvency.Event :=
  .crashAndFailover ⟨1, none, 5 + outage, true⟩ outage (solvStandby n) true

/-- `STO-7`: the standby is one acknowledged commit, the meter posting, behind. The outage is two
seconds either way. The caught-up standby is promoted, after two seconds or after two million; the
lagging one is refused. With the guard off it is promoted: the acknowledged commit is gone, all of
`bounded_operator_exposure_under_crash_failover`'s hypotheses still hold, with an outage of 2, a lag
of 0 and no unposted fee, and its bound does not. Only the loss differs. -/
@[req "STO-7"]
theorem solvency_async_failover_breaks_exposure_bound :
    (Solvency.run? Solvency.current solvOne (solvBeforeCrash ++ [solvCrash 5 2])).isSome = true ∧
    (Solvency.run? Solvency.current solvOne
      (solvBeforeCrash ++ [solvCrash 5 2000000])).isSome = true ∧
    ∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s (solvCrash 4 2) s') ∧
      ∃ s', Solvency.Step { Solvency.current with syncCommitFailover := false } s
          (solvCrash 4 2) s' ∧
        (⟨⟨4⟩, 4, true⟩ : WalHistory.Ack) ∈ s.acks ∧
        s.history[4]? = some ⟨4⟩ ∧ s'.history[4]? = some ⟨5⟩ ∧
        s.db.books.customerDebits = 53 ∧ s'.db.books.customerDebits = 3 ∧
        (s'.db.machines solvM1).map (·.key) = some solvR1 ∧
        (s'.env.res solvR1).rate = 10 ∧
        (s'.env.res solvR1).outageUnmetered ≤ 2 ∧ (s'.env.res solvR1).runUnmetered ≤ 0 ∧
        (s'.env.res solvR1).feesUnposted ≤ 0 ∧
        ¬(Solvency.unbilledProviderCost s' solvR1 ≤
          10 * ((2 + 0 : Nat) : Rat) + (((0 : Nat) : Int) : Rat) + 1) := by
  refine ⟨by decide +kernel, by decide +kernel, ?_⟩
  exact solvFlip_sound (b := Solvency.current)
    (g := { Solvency.current with syncCommitFailover := false })
    (creds := [(solvA1, solvK1)]) (pre := solvBeforeCrash) (ev := solvCrash 4 2)
    (fun s s' => (⟨⟨4⟩, 4, true⟩ : WalHistory.Ack) ∈ s.acks ∧
        s.history[4]? = some ⟨4⟩ ∧ s'.history[4]? = some ⟨5⟩ ∧
        s.db.books.customerDebits = 53 ∧ s'.db.books.customerDebits = 3 ∧
        (s'.db.machines solvM1).map (·.key) = some solvR1 ∧
        (s'.env.res solvR1).rate = 10 ∧
        (s'.env.res solvR1).outageUnmetered ≤ 2 ∧ (s'.env.res solvR1).runUnmetered ≤ 0 ∧
        (s'.env.res solvR1).feesUnposted ≤ 0 ∧
        ¬(Solvency.unbilledProviderCost s' solvR1 ≤
          10 * ((2 + 0 : Nat) : Rat) + (((0 : Nat) : Int) : Rat) + 1))
    (by decide +kernel)

/-- `OPS-48`: what an ordinary failover may lose, and what it costs. The order at 10 a second with a
setup fee of 7 was recorded and sent; five seconds later its machine is attached, and that commit is
never acknowledged. After two seconds down the promoted store has no row and no posting for a
resource the provider has billed for seven seconds. The exposure is all 77 of it, not 0, and the
unresolved create still names it. Attached again on the same recorded lookup, the fee is posted and
70 are left. A row
whose fee posting was lost instead is exposed by exactly that fee. -/
@[req "OPS-48"]
theorem solvency_lost_provisioning_commit_is_exposed :
    let lost := solvLost 10 7 0 true ++ [.elapse 5 [solvC1]] ++ solvLookup 5 .found ++
      [ .exec (.resolveObserved ⟨1⟩ 0 0 ⟨1⟩) false,
        .crashAndFailover ⟨1, none, 7, true⟩ 2 (solvStandby 5) true ]
    (∃ s, Solvency.run? Solvency.current solvOne lost = some s ∧ Solvency.Reach Solvency.current s ∧
      s.db.machineList = [] ∧ s.db.Awaits solvR1 ∧ s.db.books.postings = [] ∧
      (s.env.res solvR1).status = .billing ∧ Solvency.operatorExposure s solvR1 = 77 ∧
      (Solvency.openIncident s.db).isSome = true) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (lost ++ [solvRates, solvObserved]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.db.unresolved = [] ∧
      (s.db.machines solvM1).isSome = true ∧ solvReserved s solvT1 solvM1 = some 43 ∧
      Solvency.operatorExposure s solvR1 = 70) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (solvOrdered 50 10 ++ [.exec (.postFee ⟨1⟩ 4) false, solvIncident 4 0 true]) = some s ∧
      Solvency.Reach Solvency.current s ∧ (s.db.machines solvM1).isSome = true ∧
      s.db.books.feeComputed solvR1 = 0 ∧ (s.env.res solvR1).feesUnposted = 4 ∧
      Solvency.operatorExposure s solvR1 = 4) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `OPS-43`: an order sent before the commit that records it is acknowledged. `current` refuses it.
With the guard off the failover takes the record with it: nothing in the promoted store names a
resource billed for seven seconds, only the incident's alarm is up, and only the second pass finds
it, at 127 five seconds later. This refutes `create_waits_for_an_acknowledged_record`. -/
@[req "OPS-43"]
theorem solvency_order_before_its_record_is_orphaned :
    let order : Solvency.Event :=
      .exec (.provisionMachine solvT1 solvM1 ⟨1⟩ solvR1 solvC1 10 0 0 7 0) false
    let gOff : Solvency.Guards := { Solvency.current with createAwaitsRecordAck := false }
    let orphaned := solvOpened solvA1 50 ++
      [order, .elapse 5 [solvC1], .crashAndFailover ⟨1, none, 7, true⟩ 2 (solvStandby 3) true]
    solvRefused solvOne (solvOpened solvA1 50) order ∧
    (∃ s, Solvency.run? gOff solvOne orphaned = some s ∧ Solvency.Reach gOff s ∧
      s.db.machineList = [] ∧ s.db.unresolved = [] ∧ s.db.reports = [] ∧
      (s.env.res solvR1).status = .billing ∧ Solvency.operatorExposure s solvR1 = 77 ∧
      (Solvency.openIncident s.db).isSome = true) ∧
    (∃ s, Solvency.run? gOff solvOne (orphaned ++
        [solvDo (.accountPass solvA1), .elapse 5 [solvC1], solvDo (.accountPass solvA1)]) = some s ∧
      Solvency.Reach gOff s ∧ solvR1 ∈ s.db.reports ∧
      Solvency.operatorExposure s solvR1 = 127) := by
  refine ⟨by decide +kernel, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `STO-56`: with a machine running, the establishment is repeated with its own id and instant after
two steps and a pass. The record keeps them. Without the guard a fresh record replaces it and
recovery starts again. -/
@[req "STO-56"]
theorem solvency_repeated_establishment_resets_progress :
    let evs := solvOrdered 50 1 ++
      [ solvIncident 4 0 true, solvDo .markStep, solvDo .markStep, solvDo (.accountPass solvA1),
        solvIncident 4 0 true ]
    (∃ s, Solvency.run? Solvency.current solvOne evs = some s ∧
      Solvency.Reach Solvency.current s ∧
      s.db.incident.map (fun i => (i.stepsCompleted, i.firstPass)) = some (2, [(solvA1, 0)])) ∧
    (∃ s, Solvency.run? { Solvency.current with matchingEstablishmentIsNoOp := false } solvOne evs =
        some s ∧
      Solvency.Reach { Solvency.current with matchingEstablishmentIsNoOp := false } s ∧
      s.db.incident.map (fun i => (i.stepsCompleted, i.firstPass)) = some (0, [])) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- The first incident is established and acknowledged; three seconds later a second one supersedes
it, and `acked` says whether that reply arrived. -/
private def solvSuperseded (acked : Bool) : List Solvency.Event :=
  solvOrdered 50 1 ++ [ solvIncident 4 0 true, .elapse 3 [solvC1],
    .crashAndFailover ⟨2, some 1, 3, true⟩ 0 (solvStandby 5) acked ]

/-- `STO-56`: while the second incident is unacknowledged both components are stopped. Its own retry
starts them; a retry of it with another instant is refused, and so is a replay of the first
incident's establishment, before the second is acknowledged and after. Matching any record the store
ever held lets the replay start the components on a store whose latest incident nobody has
acknowledged, refuting `superseded_incident_retry_is_refused` and
`components_start_only_on_the_latest_incident`. -/
@[req "STO-56"]
theorem solvency_superseded_retry_starts_components :
    let own (at_ : Nat) : Solvency.Event :=
      .crashAndFailover ⟨2, some 1, at_, true⟩ 0 (solvStandby 5) true
    (∃ s, Solvency.run? Solvency.current solvOne (solvSuperseded false ++ [own 3]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.running = true) ∧
    solvRefused solvOne (solvSuperseded false) (own 4) ∧
    solvRefused solvOne (solvSuperseded true) (solvIncident 4 0 true) ∧
    ∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s (solvIncident 4 0 true) s') ∧
      ∃ s', Solvency.Step { Solvency.current with retryNamesLatestIncident := false } s
          (solvIncident 4 0 true) s' ∧
        s.running = false ∧ s'.running = true ∧
        s'.db.incident.map (fun i => (i.incidentId, i.restoreInstant)) = some (2, 3) := by
  refine ⟨solvRun _ (by decide +kernel), by decide +kernel, by decide +kernel, ?_⟩
  exact solvFlip_sound (creds := [(solvA1, solvK1)]) (pre := solvSuperseded false)
    (fun s s' => s.running = false ∧ s'.running = true ∧
      s'.db.incident.map (fun i => (i.incidentId, i.restoreInstant)) = some (2, 3))
    (by decide +kernel)

/-- A spent machine on a restored store. All three steps are marked, both passes are done and the
wall-clock grace has ended at 12, but its currency had no rate for any of it. -/
private def solvOutage : List Solvency.Event :=
  solvSpent ++
  [ solvIncident 5 2 true, solvDo .markStep, solvDo .markStep, solvDo .markStep,
    solvDo (.accountPass solvA1), .elapse 10 [], solvDo (.accountPass solvA1) ]

/-- The rate is back for one second of the ten the grace is measured in, and the sweep opens the
machine's episode at 13. -/
private def solvPaused : List Solvency.Event :=
  solvOutage ++ [.elapse 1 [solvC1], solvDo (.sweepExhausted solvM1 ⟨1⟩)]

/-- `OPS-41`: the machine's grace is paused, not spent. While there is no rate the sweep routes
nothing. Once there is, it opens the episode, the worker defers, the close is refused, and both go
through when ten seconds with a rate have passed. Without the guard the worker fences the machine
after one, and that fence alone lets the incident close, refuting
`cancellation_never_discharges_a_currency`. -/
@[req "OPS-41"]
theorem solvency_cancellation_bypasses_paused_grace :
    let decided := solvDo (.decideCancellation ⟨1⟩)
    let gOff : Solvency.Guards := { Solvency.current with cancelWaitsForRateTime := false }
    solvRefused solvOne solvOutage (solvDo (.sweepExhausted solvM1 ⟨1⟩)) ∧
    solvRefused solvOne solvPaused decided ∧ solvRefused solvOne solvPaused solvClose ∧
    solvRefused solvOne (solvPaused ++ [.elapse 8 [solvC1]]) decided ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (solvPaused ++ [.elapse 9 [solvC1], decided, .dispatchCancellation ⟨1⟩, solvClose]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvClosedAt s = some (some 22) ∧
      solvRunway s solvM1 = some (2, some ⟨1⟩)) ∧
    (∃ s, Solvency.run? gOff solvOne (solvPaused ++ [decided, solvClose]) = some s ∧
      Solvency.Reach gOff s ∧ (s.env.res solvR1).status = .billing ∧
      s.db.incident.map (fun i => Solvency.rateTimeOf i.rateBaseline solvC1) = some 2 ∧
      Solvency.rateTimeOf s.env.rateTime solvC1 = 3 ∧ solvClosedAt s = some (some 13)) := by
  refine ⟨?_, ?_, ?_, ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- A machine is fenced by a commit whose acknowledgement is lost. Seven commits, six of them
acknowledged. -/
private def solvFenceUnacked : List Solvency.Event :=
  solvSpent ++
    [solvDo (.sweepExhausted solvM1 ⟨1⟩), .exec (.decideCancellation ⟨1⟩) false]

/-- `OPS-42` and `STO-7`: the worker does not call the provider on that fence. It repeats the
transaction, the eighth commit is acknowledged, and then it calls. Every standby that may be
promoted holds the fence, so after the failover it stands and the tenant's extension is refused.
Sent on the unacknowledged one, the call outlives the fence: the standby without it is promoted, and
the same extension is admitted on a machine whose cancellation the provider may still act on. That
refutes `cancellation_waits_for_an_acknowledged_fence`, `sent_cancellation_keeps_its_fence` and
`no_extension_races_a_sent_cancellation`. -/
@[req "STO-7"]
theorem solvency_unacknowledged_fence_races_an_extension :
    let send : Solvency.Event := .dispatchCancellation ⟨1⟩
    let extend := solvDo (.extendCommitment solvT1 solvM1 20)
    let acked := solvFenceUnacked ++ [solvDo (.decideCancellation ⟨1⟩), send]
    let gOff : Solvency.Guards := { Solvency.current with dispatchAwaitsFenceAck := false }
    solvRefused solvOne solvFenceUnacked send ∧
    solvRefused solvOne acked (solvIncident 6 2 true) ∧
    solvRefused solvOne acked (solvIncident 7 2 true) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (acked ++ [solvIncident 8 2 true, solvRates]) =
        some s ∧ Solvency.Reach Solvency.current s ∧
      s.env.cancelsSent = [((⟨1⟩, 0), solvM1)] ∧ solvRunway s solvM1 = some (2, some ⟨1⟩)) ∧
    solvRefused solvOne (acked ++ [solvIncident 8 2 true, solvRates]) extend ∧
    (∃ s, Solvency.run? gOff solvOne
        (solvFenceUnacked ++ [send, solvIncident 6 2 true, solvRates, extend]) = some s ∧
      Solvency.Reach gOff s ∧ s.env.cancelsSent = [((⟨1⟩, 0), solvM1)] ∧
      s.env.calls = [⟨⟨1⟩, 0, solvM1, solvR1, .lost 2, none⟩] ∧
      s.db.episodeList = [(⟨1⟩, ⟨solvM1, .attempting, 0, none⟩)] ∧ solvRunway s solvM1 = some (6, none) ∧
      solvReserved s solvT1 solvM1 = some 20) := by
  refine ⟨?_, ?_, ?_, solvRun _ ?_, ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- A spent machine's cancellation is fenced, acknowledged and sent, at instant 2. Seven commits. -/
private def solvCancelling : List Solvency.Event :=
  solvSpent ++ [ solvDo (.sweepExhausted solvM1 ⟨1⟩), solvDo (.decideCancellation ⟨1⟩),
    .dispatchCancellation ⟨1⟩ ]

/-- `OPS-42`: one attempt, one cancellation. While it is unsettled, waiting or lost, a second one is
refused, also by the process that starts after a restart. Once the provider has refused it and the
episode is retried, the next goes out. Without the guard two are with the provider for one attempt,
refuting `no_second_cancellation_while_one_is_unsettled`. -/
@[req "OPS-42"]
theorem solvency_one_attempt_sends_two_cancellations :
    let send : Solvency.Event := .dispatchCancellation ⟨1⟩
    solvRefused solvOne (solvCancelling ++ [.cancelLost ⟨1⟩]) send ∧
    solvRefused solvOne (solvCancelling ++ [.processRestart]) send ∧
    (Solvency.run? Solvency.current solvOne (solvCancelling ++
      [ .cancelAnswered ⟨1⟩ .refused, solvDo (.episodeEvent ⟨1⟩ (.settled .failed)),
        solvDo (.episodeEvent ⟨1⟩ .retry), solvDo (.decideCancellation ⟨1⟩), send ])).isSome =
          true ∧
    ∃ s, Solvency.Reach Solvency.current s ∧ (∀ s', ¬Solvency.Step Solvency.current s send s') ∧
      ∃ s', Solvency.Step { Solvency.current with oneCancelPerAttempt := false } s send s' ∧
        s'.env.calls.map (fun c => (c.episode, c.known, c.fate)) =
          [(⟨1⟩, .waiting, none), (⟨1⟩, .waiting, none)] := by
  refine ⟨by decide +kernel, by decide +kernel, by decide +kernel, ?_⟩
  exact solvFlip_sound (creds := [(solvA1, solvK1)]) (pre := solvCancelling)
    (fun _ s' => s'.env.calls.map (fun c => (c.episode, c.known, c.fate)) =
      [(⟨1⟩, .waiting, none), (⟨1⟩, .waiting, none)]) (by decide +kernel)

/-- That cancellation is refused, the episode stalls in a commit nobody acknowledged, and the failover
promotes the seven commits before it. The episode is `attempting` again under its old fence, with
nothing unsettled and every other condition of a dispatch met. -/
private def solvSettlementLost : List Solvency.Event :=
  solvCancelling ++ [ .cancelAnswered ⟨1⟩ .refused,
    .exec (.episodeEvent ⟨1⟩ (.settled .failed)) false, solvIncident 7 2 true,
    solvDo .markStep, solvDo .markStep, solvDo .markStep, .elapse 10 [solvC1] ]

/-- `OPS-42` and `STO-7`: the settlement was lost, not the cancellation. Attempt 0 is on record as sent,
so the store that has it `attempting` again sends nothing, before the worker decides again or after. The
recorded refusal settles it a second time and an operator's `retry` puts the episode on attempt 1. The
old fence does not carry that attempt: it goes out only once the worker has decided it and that commit
is acknowledged, and then once. Without the guard the first attempt's
cancellation is sent twice, refuting `no_attempt_is_ever_sent_twice`. -/
@[req "OPS-42"]
theorem solvency_failover_resends_a_settled_attempt :
    let send : Solvency.Event := .dispatchCancellation ⟨1⟩
    let decided := solvDo (.decideCancellation ⟨1⟩)
    let retried := solvSettlementLost ++
      [solvDo (.episodeEvent ⟨1⟩ (.settled .failed)), solvDo (.episodeEvent ⟨1⟩ .retry)]
    solvRefused solvOne (solvSettlementLost ++ [decided]) send ∧
    solvRefused solvOne solvSettlementLost (solvDo (.episodeEvent ⟨1⟩ .retry)) ∧
    solvRefused solvOne retried send ∧
    solvRefused solvOne (retried ++ [.exec (.decideCancellation ⟨1⟩) false]) send ∧
    solvRefused solvOne (retried ++ [decided, send]) send ∧
    (∃ s, Solvency.run? Solvency.current solvOne (retried ++ [decided, send]) = some s ∧
      Solvency.Reach Solvency.current s ∧
      s.db.episodeList = [(⟨1⟩, ⟨solvM1, .attempting, 1, some 1⟩)] ∧
      s.env.cancelsSent = [((⟨1⟩, 1), solvM1), ((⟨1⟩, 0), solvM1)] ∧
      s.env.calls.map (·.attempt) = [1] ∧ s.env.settled.map (·.attempt) = [0]) ∧
    ∃ s, Solvency.Reach Solvency.current s ∧ (∀ s', ¬Solvency.Step Solvency.current s send s') ∧
      ∃ s', Solvency.Step { Solvency.current with oneCancelPerAttempt := false } s send s' ∧
        s.db.episodeList = [(⟨1⟩, ⟨solvM1, .attempting, 0, some 0⟩)] ∧ s.env.calls = [] ∧
        s.env.settled.map (fun c => (c.attempt, c.known)) = [(0, .answered .refused)] ∧
        s'.env.cancelsSent = [((⟨1⟩, 0), solvM1), ((⟨1⟩, 0), solvM1)] := by
  refine ⟨by decide +kernel, by decide +kernel, by decide +kernel, by decide +kernel,
    by decide +kernel, solvRun _ (by decide +kernel), ?_⟩
  exact solvFlip_sound (creds := [(solvA1, solvK1)]) (pre := solvSettlementLost)
    (fun s s' => s.db.episodeList = [(⟨1⟩, ⟨solvM1, .attempting, 0, some 0⟩)] ∧ s.env.calls = [] ∧
      s.env.settled.map (fun c => (c.attempt, c.known)) = [(0, .answered .refused)] ∧
      s'.env.cancelsSent = [((⟨1⟩, 0), solvM1), ((⟨1⟩, 0), solvM1)]) (by decide +kernel)

/-- `OPS-41` and `OPS-42`: the provider refuses the first cancellation, the episode stalls and an operator
retries it. The fence and its acknowledged decision are attempt 0's, so attempt 1 sends nothing until the
worker has decided it. Without the guard it goes out on them, with no decision of its own on record,
refuting `a_retry_waits_for_its_own_decision`. -/
@[req "OPS-42"]
theorem solvency_undecided_retry_sends_its_cancellation :
    let send : Solvency.Event := .dispatchCancellation ⟨1⟩
    let retried := solvCancelling ++ [ .cancelAnswered ⟨1⟩ .refused,
      solvDo (.episodeEvent ⟨1⟩ (.settled .failed)), solvDo (.episodeEvent ⟨1⟩ .retry) ]
    (Solvency.run? Solvency.current solvOne
      (retried ++ [solvDo (.decideCancellation ⟨1⟩), send])).isSome = true ∧
    ∃ s, Solvency.Reach Solvency.current s ∧ (∀ s', ¬Solvency.Step Solvency.current s send s') ∧
      ∃ s', Solvency.Step { Solvency.current with retryAwaitsDecision := false } s send s' ∧
        s'.db.episodeList = [(⟨1⟩, ⟨solvM1, .attempting, 1, none⟩)] ∧
        s'.env.cancelsSent = [((⟨1⟩, 1), solvM1), ((⟨1⟩, 0), solvM1)] := by
  refine ⟨by decide +kernel, ?_⟩
  exact solvFlip_sound (creds := [(solvA1, solvK1)])
    (pre := solvCancelling ++ [ .cancelAnswered ⟨1⟩ .refused,
      solvDo (.episodeEvent ⟨1⟩ (.settled .failed)), solvDo (.episodeEvent ⟨1⟩ .retry) ])
    (fun _ s' => s'.db.episodeList = [(⟨1⟩, ⟨solvM1, .attempting, 1, none⟩)] ∧
      s'.env.cancelsSent = [((⟨1⟩, 1), solvM1), ((⟨1⟩, 0), solvM1)]) (by decide +kernel)

/-- `OPS-48`: `failed` waits for the provider's refusal. It is refused while the cancellation is
waiting, after its reply was lost, and where the provider accepted a date, and then neither a keep nor
an extension gets past the fence. On the recorded refusal the episode stalls, the keep clears the fence
and the extension is admitted. A lost one is read once the visibility window has passed, and what that
read finds settles it. Without the guard the episode is called failed and kept while the cancellation
is on its way: the fence is gone, the extension is admitted and the provider may still act. That
refutes `failed_needs_the_providers_refusal` and `no_extension_races_a_sent_cancellation`. -/
@[req "OPS-48"]
theorem solvency_unanswered_cancellation_gives_up_its_fence :
    let failed := solvDo (.episodeEvent ⟨1⟩ (.settled .failed))
    let keep := solvDo (.episodeEvent ⟨1⟩ .keep)
    let extend := solvDo (.extendCommitment solvT1 solvM1 20)
    let scheduled := solvCancelling ++
      [.cancelAnswered ⟨1⟩ (.scheduled 9), solvDo (.episodeEvent ⟨1⟩ (.settled .scheduled))]
    let unknown := solvCancelling ++
      [.cancelLost ⟨1⟩, solvDo (.episodeEvent ⟨1⟩ (.settled .needsReconciliation))]
    let gOff : Solvency.Guards := { Solvency.current with episodeAwaitsOutcome := false }
    solvRefused solvOne solvCancelling failed ∧
    solvRefused solvOne (solvCancelling ++ [.cancelLost ⟨1⟩]) failed ∧
    solvRefused solvOne (solvCancelling ++ [.cancelAnswered ⟨1⟩ (.scheduled 9)]) failed ∧
    solvRefused solvOne scheduled keep ∧ solvRefused solvOne scheduled extend ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (solvCancelling ++ [.cancelAnswered ⟨1⟩ .refused, failed, keep, extend]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.env.calls = [] ∧
      solvRunway s solvM1 = some (6, none)) ∧
    solvRefused solvOne (unknown ++ [.elapse 4 [solvC1]]) (.readCancellation ⟨1⟩) ∧
    solvRefused solvOne (unknown ++ [.elapse 5 [solvC1]])
      (solvDo (.episodeEvent ⟨1⟩ (.resolved .notApplied false))) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (unknown ++ [ .elapse 5 [solvC1],
        .readCancellation ⟨1⟩, .cancellationRead ⟨1⟩,
        solvDo (.episodeEvent ⟨1⟩ (.resolved .notApplied false)) ]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.env.calls = [] ∧
      s.db.episodeList = [(⟨1⟩, ⟨solvM1, .stalled, 0, some 0⟩)] ∧ solvRunway s solvM1 = some (2, some ⟨1⟩)) ∧
    (∃ s, Solvency.run? gOff solvOne (solvCancelling ++ [failed, keep, extend]) = some s ∧
      Solvency.Reach gOff s ∧ s.env.calls = [⟨⟨1⟩, 0, solvM1, solvR1, .waiting, none⟩] ∧
      solvRunway s solvM1 = some (6, none) ∧ solvReserved s solvT1 solvM1 = some 20) := by
  refine ⟨?_, ?_, ?_, ?_, ?_, solvRun _ ?_, ?_, ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-64`: a machine at 1 a second runs two seconds, seven more while its currency has no rate, and
one after the rate returns. Three seconds may be charged and not a fourth. The posting debits 3,
records the seven as `rate_outage`, and leaves the mark at the clock. Without the guard the meter goes
back for the outage and debits the customer 10, refuting `rate_outage_is_never_debited_later`. -/
@[req "LDG-64"]
theorem solvency_returning_rate_debits_the_outage :
    let back := solvOrdered 50 1 ++ [.elapse 2 [solvC1], .elapse 7 [], .elapse 1 [solvC1]]
    let gOff : Solvency.Guards := { Solvency.current with rateOutageIsOperators := false }
    solvRefused solvOne back (solvDo (.meterMachine solvM1 4)) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (back ++ [solvDo (.meterMachine solvM1 3)]) =
        some s ∧ Solvency.Reach Solvency.current s ∧
      s.db.books.customerDebits = 3 ∧ s.db.books.outageSecs solvR1 = 7 ∧
      solvReserved s solvT1 solvM1 = some 47 ∧ s.db.books.postings.length = 3 ∧
      (s.db.machines solvM1).map (·.mark) = some s.env.now ∧
      Solvency.operatorExposure s solvR1 = 7 ∧ Solvency.unbilledProviderCost s solvR1 = 0) ∧
    (∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s (solvDo (.meterMachine solvM1 10)) s') ∧
      ∃ s', Solvency.Step gOff s (solvDo (.meterMachine solvM1 10)) s' ∧
        s'.db.books.customerDebits = 10 ∧ s'.db.books.outageSecs solvR1 = 0) := by
  refine ⟨by decide +kernel, solvRun _ (by decide +kernel), ?_⟩
  exact solvFlip_sound (creds := [(solvA1, solvK1)])
    (pre := solvOrdered 50 1 ++ [.elapse 2 [solvC1], .elapse 7 [], .elapse 1 [solvC1]])
    (fun _ s' => s'.db.books.customerDebits = 10 ∧ s'.db.books.outageSecs solvR1 = 0)
    (by decide +kernel)

/-- A funded create on the second account is recorded, sent and applied by the provider, and its reply
is lost with the process. On the restored store recovery runs up to the second account's second
pass. Four commits before the restore. -/
private def solvHalfPassed : List Solvency.Event :=
  solvOpened solvA2 50 ++
  [ solvDo (.ambiguousCreate solvT1 solvM1 ⟨1⟩ solvR2 solvC1 1 0 0), .createLands ⟨1⟩,
    solvIncident 4 0 true, solvDo .markStep, solvDo .markStep, solvDo .markStep,
    solvDo (.accountPass solvA1), solvDo (.accountPass solvA2), .elapse 10 [],
    solvDo (.accountPass solvA1) ]

/-- `STO-56`: every configured account is discharged on its own. The second has had one pass, is not
terminated and has a create outstanding whose machine bills. The close is refused until its second pass
is done, which reports that machine. Accepting the first account's pass for both closes the incident
with the second neither passed nor terminated, refuting `recovery_close_requires_valid_attestation`.
That is the only guard switched off. -/
@[req "STO-56"]
theorem solvency_partial_account_close_skips_an_account :
    (∃ s, Solvency.run? Solvency.current solvShared
        (solvHalfPassed ++ [solvDo (.accountPass solvA2), solvClose]) = some s ∧
      Solvency.Reach Solvency.current s ∧
      solvClosedAt s = some (some 10) ∧ solvR2 ∈ s.db.reports) ∧
    (∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s solvClose s') ∧
      ∃ s', Solvency.Step { Solvency.current with everyAccountDischarged := false } s
          solvClose s' ∧
        solvClosedAt s' = some (some 10) ∧
        s'.db.incident.map (fun i => (i.secondPass, i.terminatedAtEstablishment)) =
          some ([solvA1], some []) ∧
        s'.db.status solvA2 = .healthy ∧ Solvency.OutstandingWork s'.db solvA2 ∧
        (s'.env.res solvR2).status = .billing ∧ solvR2 ∉ s'.db.reports) := by
  refine ⟨solvRun _ (by decide +kernel), ?_⟩
  exact solvFlip_sound (creds := [(solvA1, solvK1), (solvA2, solvK1)]) (pre := solvHalfPassed)
    (fun _ s' => solvClosedAt s' = some (some 10) ∧
      s'.db.incident.map (fun i => (i.secondPass, i.terminatedAtEstablishment)) =
        some ([solvA1], some []) ∧
      s'.db.status solvA2 = .healthy ∧ Solvency.OutstandingWork s'.db solvA2 ∧
      (s'.env.res solvR2).status = .billing ∧ solvR2 ∉ s'.db.reports) (by decide +kernel)

/-- The provider ends the account a machine runs on, and the machine is recorded gone and its
commitment released. Three commits. -/
private def solvEnded : List Solvency.Event :=
  [ solvDo (.recordTerminated solvA1), solvDo (.recordGone solvM1),
    solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩) ]

/-- `STO-56`: a termination recorded only after establishment is not evidence, so the close is
refused; without the guard the recorded status is enough. Where the record kept no snapshot, an
attestation naming a commit that does not show the termination is refused, and one naming a commit
that does is accepted and closes the incident. -/
@[req "STO-56"]
theorem solvency_unattested_terminated_close_admitted :
    let marks := [solvDo .markStep, solvDo .markStep, solvDo .markStep, .elapse 10 []]
    let legacy := solvOrdered 50 1 ++ solvEnded ++
      [.crashAndFailover ⟨1, none, 0, false⟩ 0 (solvStandby 7) true] ++ marks
    solvRefused solvOne legacy solvClose ∧
    solvRefused solvOne legacy (solvDo (.recordAttestation ⟨solvA1, ⟨3⟩⟩)) ∧
    (Solvency.run? Solvency.current solvOne
      (legacy ++ [solvDo (.recordAttestation ⟨solvA1, ⟨4⟩⟩), solvClose])).isSome = true ∧
    ∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s solvClose s') ∧
      ∃ s', Solvency.Step { Solvency.current with requireTerminatedAttestation := false } s
          solvClose s' ∧
        s.db.incident.map (fun i => (i.terminatedAtEstablishment, i.secondPass)) =
          some (some [], []) ∧
        solvClosedAt s' = some (some 10) := by
  refine ⟨by decide +kernel, by decide +kernel, by decide +kernel, ?_⟩
  exact solvFlip_sound (creds := [(solvA1, solvK1)])
    (pre := solvOrdered 50 1 ++ [solvIncident 4 0 true] ++ solvEnded ++
      [solvDo .markStep, solvDo .markStep, solvDo .markStep, .elapse 10 []])
    (fun s s' => s.db.incident.map (fun i => (i.terminatedAtEstablishment, i.secondPass)) =
        some (some [], []) ∧ solvClosedAt s' = some (some 10)) (by decide +kernel)

/-- A funded order waits while a request on its account is answered with a refusal. Four commits. -/
private def solvRefusedRequest (acc : Solvency.AccountId) : List Solvency.Event :=
  solvOpened acc 50 ++ [.request solvA1, solvDo (.authRefusal ⟨solvA1, .plain⟩)]

/-- `PRV-41`: the process that saw the refusal has gone and only the recorded status is left. An
order, a recovery pass and the lookup of an unresolved create are all refused on it. With the status
ignored, all three are sent. -/
@[req "PRV-41"]
theorem solvency_ignored_auth_halt_dispatches :
    (∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s
        (solvDo (.ambiguousCreate solvT1 solvM1 ⟨1⟩ solvR1 solvC1 1 0 0)) s') ∧
      ∃ s', Solvency.Step { Solvency.current with haltDispatchOnAuthFailure := false } s
          (solvDo (.ambiguousCreate solvT1 solvM1 ⟨1⟩ solvR1 solvC1 1 0 0)) s' ∧
        s.db.status solvA1 = .authHalted ∧ solvA1 ∈ s'.lastDispatches) ∧
    (∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s (solvDo (.accountPass solvA1)) s') ∧
      ∃ s', Solvency.Step { Solvency.current with haltDispatchOnAuthFailure := false } s
          (solvDo (.accountPass solvA1)) s' ∧
        s.db.status solvA1 = .authHalted ∧ solvA1 ∈ s'.lastDispatches) ∧
    (∃ s, Solvency.Reach Solvency.current s ∧
      (∀ s', ¬Solvency.Step Solvency.current s (.lookup ⟨1⟩) s') ∧
      ∃ s', Solvency.Step { Solvency.current with haltDispatchOnAuthFailure := false } s
          (.lookup ⟨1⟩) s' ∧
        s.db.status solvA1 = .authHalted ∧ solvA1 ∈ s'.lastDispatches) := by
  refine ⟨?_, ?_, ?_⟩
  · exact solvFlip_sound (creds := [(solvA1, solvK1)])
      (pre := solvRefusedRequest solvA1 ++ [.processRestart])
      (fun s s' => s.db.status solvA1 = .authHalted ∧ solvA1 ∈ s'.lastDispatches)
      (by decide +kernel)
  · exact solvFlip_sound (creds := [(solvA1, solvK1)])
      (pre := solvRefusedRequest solvA1 ++ [solvIncident 4 0 true])
      (fun s s' => s.db.status solvA1 = .authHalted ∧ solvA1 ∈ s'.lastDispatches)
      (by decide +kernel)
  · exact solvFlip_sound (creds := [(solvA1, solvK1)])
      (pre := solvHaltedCreate true ++ [.processRestart])
      (fun s s' => s.db.status solvA1 = .authHalted ∧ solvA1 ∈ s'.lastDispatches)
      (by decide +kernel)

/-- The same refusal during recovery. -/
private def solvSiblingPass : List Solvency.Event :=
  solvOpened solvA2 50 ++
    [solvIncident 3 0 true, .request solvA1, solvDo (.authRefusal ⟨solvA1, .plain⟩)]

/-- `PRV-41`: the first account's credential is refused and the second is configured with it. An
order and a recovery pass on the second are both refused. Where the refusal stops only the account
that saw it, both go out on the refused credential, refuting
`refusal_stops_every_account_on_the_credential`. -/
@[req "PRV-41"]
theorem solvency_unshared_stop_reaches_sibling_account :
    let order := solvDo (.provisionMachine solvT1 solvM1 ⟨1⟩ solvR2 solvC1 1 0 0 0 0)
    let pass := solvDo (.accountPass solvA2)
    let gOff : Solvency.Guards := { Solvency.current with stopSharedCredential := false }
    solvRefused solvShared (solvRefusedRequest solvA2) order ∧
    solvRefused solvShared solvSiblingPass pass ∧
    (∃ s, Solvency.run? gOff solvShared ((solvRefusedRequest solvA2) ++ [order]) = some s ∧
      Solvency.Reach gOff s ∧ s.env.credentialOf solvA2 = s.env.credentialOf solvA1 ∧
      s.db.status solvA1 = .authHalted ∧ solvK1 ∈ s.env.stoppedCredentials ∧
      s.lastDispatches = [solvA2]) ∧
    (∃ s, Solvency.run? gOff solvShared (solvSiblingPass ++ [pass]) = some s ∧
      Solvency.Reach gOff s ∧ s.env.credentialOf solvA2 = s.env.credentialOf solvA1 ∧
      s.db.status solvA1 = .authHalted ∧ solvK1 ∈ s.env.stoppedCredentials ∧
      s.lastDispatches = [solvA2]) := by
  refine ⟨by decide +kernel, by decide +kernel, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `PRV-41`: "at most one request outstanding" on a credential the provider has not accepted,
whichever account sends it. With one out on the first account, a request, an order and a recovery
pass on the second are refused. A create waiting for its reply counts, and so does the lookup that
resolves it. An answer proves the credential and any number may go out; a lost
reply proves nothing and leaves room for one. A restart or a replaced credential starts again.
Without the guard two go out on a credential nobody has seen accepted, refuting
`unproven_credential_carries_one_request`. -/
@[req "PRV-41"]
theorem solvency_unproven_credential_carries_two_requests :
    let first : Solvency.Event := .request solvA1
    let second : Solvency.Event := .request solvA2
    let rotated := [ first, solvDo (.authRefusal ⟨solvA1, .plain⟩), solvDo (.replaceCredential solvA1 solvK3),
      solvDo (.replaceCredential solvA2 solvK3) ]
    let gOff : Solvency.Guards := { Solvency.current with serializeUnprovenCredential := false }
    solvRefused solvShared [first] second ∧
    solvRefused solvShared (solvOpened solvA2 50 ++ [first])
      (solvDo (.provisionMachine solvT1 solvM1 ⟨1⟩ solvR2 solvC1 1 0 0 0 0)) ∧
    solvRefused solvShared [solvIncident 0 0 true, first] (solvDo (.accountPass solvA2)) ∧
    (∃ s, Solvency.run? Solvency.current solvShared [first, .reply ⟨solvA1, .plain⟩ true, first, second] =
        some s ∧ Solvency.Reach Solvency.current s ∧
      s.env.accepted = [solvK1] ∧ (s.env.requestsOn solvK1).length = 2) ∧
    (Solvency.run? Solvency.current solvShared
      [first, .reply ⟨solvA1, .plain⟩ false, second]).isSome = true ∧
    solvRefused solvShared [first, .reply ⟨solvA1, .plain⟩ false, second] first ∧
    solvRefused solvShared [first, .reply ⟨solvA1, .plain⟩ true, .processRestart, first] second ∧
    solvRefused solvShared (rotated ++ [first]) second ∧
    solvRefused solvShared (solvSent 1 0 0 false) second ∧
    solvRefused solvShared (solvLost 1 0 0 false ++ [.elapse 5 [solvC1], second]) (.lookup ⟨1⟩) ∧
    solvRefused solvShared (solvLost 1 0 0 false ++ [.elapse 5 [solvC1], .lookup ⟨1⟩]) second ∧
    (∃ s, Solvency.run? gOff solvShared [first, second] = some s ∧ Solvency.Reach gOff s ∧
      s.env.accepted = [] ∧ (s.env.requestsOn solvK1).length = 2) ∧
    (∃ s, Solvency.run? gOff solvShared
        (solvLost 1 0 0 false ++ [.elapse 5 [solvC1], second, .lookup ⟨1⟩]) = some s ∧
      Solvency.Reach gOff s ∧ s.env.accepted = [] ∧ (s.env.requestsOn solvK1).length = 2) := by
  refine ⟨?_, ?_, ?_, solvRun _ ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-64`, for an outage the machine does not outlive. At 1 a second it runs two seconds, metered, and
then its currency has no rate again. Three seconds in, the meter runs for the record alone and debits
nothing; asking it to charge even one second is refused. Four more seconds pass and the provider stops
the machine. The gone-write books the rest: all seven seconds are the operator's, the customer has paid
for two, and the exposure is exactly the seven. Without the guard no `rate_outage` is ever recorded and
the gone-write debits the customer for all nine, refuting `machine_exit_closes_the_rate_outage`. -/
@[req "LDG-64"]
theorem solvency_exit_in_an_outage_closes_its_deficiency :
    let dark := solvOrdered 50 1 ++
      [.elapse 2 [solvC1], solvDo (.meterMachine solvM1 2), .elapse 3 []]
    let gone := dark ++ [ solvDo (.meterMachine solvM1 0), .elapse 4 [], .providerStop solvR1,
      solvDo (.recordGone solvM1) ]
    let gOff : Solvency.Guards := { Solvency.current with rateOutageIsOperators := false }
    solvRefused solvOne dark (solvDo (.meterMachine solvM1 1)) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (dark ++ [solvDo (.meterMachine solvM1 0)]) =
        some s ∧ Solvency.Reach Solvency.current s ∧ s.env.rated = [] ∧
      s.db.books.customerDebits = 2 ∧ s.db.books.outageSecs solvR1 = 3) ∧
    (∃ s, Solvency.run? Solvency.current solvOne gone = some s ∧
      Solvency.Reach Solvency.current s ∧ s.env.rated = [] ∧
      (s.db.machines solvM1).map (·.gone) = some true ∧
      s.db.books.outageSecs solvR1 = 7 ∧ (s.env.res solvR1).unratedSecs = 7 ∧
      s.db.books.customerDebits = 2 ∧ solvReserved s solvT1 solvM1 = some 48 ∧
      Solvency.operatorExposure s solvR1 = 7 ∧ Solvency.unbilledProviderCost s solvR1 = 0) ∧
    (∃ s, Solvency.run? gOff solvOne gone = some s ∧ Solvency.Reach gOff s ∧
      (s.db.machines solvM1).map (·.gone) = some true ∧ s.db.books.outageSecs solvR1 = 0 ∧
      s.db.books.customerDebits = 9) := by
  refine ⟨?_, solvRun _ ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-64`: the same for a machine no row ever held. Its create's reply is lost, it bills two seconds
and then three more with no rate, and exits before a lookup reads it gone. The *absent* resolution books
the three as `rate_outage` beside the 13 sat of fees, and the tenant has all of its 100 back. -/
@[req "LDG-64"]
theorem solvency_matched_gone_create_books_its_outage :
    ∃ s, Solvency.run? Solvency.current solvOne (solvLost 1 9 4 true ++
        [.elapse 2 [solvC1], .elapse 3 [], .providerStop solvR1] ++ solvLookup 5 .gone ++
        [solvDo (.resolveAbsent ⟨1⟩)]) = some s ∧
      Solvency.Reach Solvency.current s ∧ (s.env.res solvR1).unratedSecs = 3 ∧
      s.db.books.outageSecs solvR1 = 3 ∧ s.db.books.operatorDeficiency = 13 ∧
      solvBalances s solvT1 = some (100, 100) :=
  solvRun _ (by decide +kernel)

/-- `LDG-64`: that trace where the *absent* resolution books fees alone. The order is resolved, no row
will ever hold the machine, and the three seconds with no rate are on nobody's record, refuting
`matched_gone_order_leaves_no_unbooked_outage`. -/
@[req "LDG-64"]
theorem solvency_matched_gone_create_hides_its_outage :
    let resolved := solvLost 1 9 4 true ++
      [.elapse 2 [solvC1], .elapse 3 [], .providerStop solvR1] ++ solvLookup 5 .gone ++
      [solvDo (.resolveAbsent ⟨1⟩)]
    let gOff : Solvency.Guards := { Solvency.current with matchedGoneBooksOutage := false }
    (∃ s, Solvency.run? Solvency.current solvOne resolved = some s ∧
      Solvency.Reach Solvency.current s ∧ s.db.books.outageSecs solvR1 = 3) ∧
    (∃ s, Solvency.run? gOff solvOne resolved = some s ∧ Solvency.Reach gOff s ∧
      s.db.unresolved = [] ∧ (s.env.res solvR1).unratedSecs = 3 ∧
      s.db.books.outageSecs solvR1 = 0 ∧ s.db.books.operatorDeficiency = 13) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-38`: a machine at 1 a second exits five seconds after its last posting. Its funding stays until
the gone-write, which posts the 5. Rolled back by a failover, the gone-write posts them again, and the
45 left go back. At 5 a second against 10, three such seconds are 15 sat: 10 are the customer's and 5 the
operator's. -/
@[req "LDG-38"]
theorem solvency_exit_posts_its_increment_before_the_release :
    let exited := solvOrdered 50 1 ++ [.elapse 5 [solvC1], .providerStop solvR1]
    let gone := solvDo (.recordGone solvM1)
    let release := solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩)
    let undone := exited ++ [.exec (.recordGone solvM1) false, solvIncident 4 5 true]
    solvRefused solvOne exited release ∧ solvRefused solvOne undone release ∧
    (∃ s, Solvency.run? Solvency.current solvOne (undone ++ [gone, release]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.db.books.customerDebits = 5 ∧
      solvReserved s solvT1 solvM1 = none ∧ solvBalances s solvT1 = some (95, 95) ∧
      s.db.books.operatorDeficiency = 0 ∧ Solvency.unbilledProviderCost s solvR1 = 0) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (solvOrdered 10 5 ++ [.elapse 3 [solvC1], .providerStop solvR1, gone]) = some s ∧
      Solvency.Reach Solvency.current s ∧ s.db.books.customerDebits = 10 ∧
      s.db.books.operatorDeficiency = 5) := by
  refine ⟨?_, ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-38`: that exit where the gone-write only marks the row. The machine is gone with five priced
seconds on no posting, the release waits for nothing and the tenant has all of its 100 back: the 5 sat of
use are nobody's. That refutes `machine_exit_posts_its_priced_increment`,
`gone_machine_has_no_unposted_priced_time` and `no_release_with_unposted_priced_time`. -/
@[req "LDG-38"]
theorem solvency_unposted_exit_releases_its_commitment :
    let closed := solvOrdered 50 1 ++ [ .elapse 5 [solvC1], .providerStop solvR1,
      solvDo (.recordGone solvM1), solvDo (.releaseCommitment solvT1 solvM1 ⟨1⟩) ]
    let gOff : Solvency.Guards := { Solvency.current with exitPostsIncrement := false }
    let unposted (g : Solvency.Guards) (s : Solvency.SystemState) : Option Nat :=
      (s.db.machines solvM1).map (·.chargeable g (s.env.res solvR1))
    (∃ s, Solvency.run? Solvency.current solvOne closed = some s ∧
      Solvency.Reach Solvency.current s ∧ unposted Solvency.current s = some 0 ∧
      s.db.books.customerDebits = 5 ∧ solvBalances s solvT1 = some (95, 95)) ∧
    (∃ s, Solvency.run? gOff solvOne closed = some s ∧ Solvency.Reach gOff s ∧
      (s.db.machines solvM1).map (·.gone) = some true ∧ unposted gOff s = some 5 ∧
      s.db.books.customerDebits = 0 ∧ s.db.books.operatorDeficiency = 0 ∧
      solvBalances s solvT1 = some (100, 100)) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-38`: a gone-write replayed on a machine already gone. Its mark is at the last increment's end, so
nothing is appended: the head posting is still the 5 sat of the exit, also where a failover rolled the
first gone-write back and the second one posts it. Without the guard every replay appends a usage posting
of 0, refuting `replayed_exit_posts_nothing`. -/
@[req "LDG-38"]
theorem solvency_replayed_exit_appends_an_empty_posting :
    let exited := solvOrdered 50 1 ++ [.elapse 5 [solvC1], .providerStop solvR1]
    let gone := solvDo (.recordGone solvM1)
    let gOff : Solvency.Guards := { Solvency.current with markDiscardsReplays := false }
    let usage (s : Solvency.SystemState) : List Int :=
      (s.db.books.postings.filter (fun p => decide (p.owed.kind = .usage))).map
        (·.computed)
    (∃ s, Solvency.run? Solvency.current solvOne (exited ++ [gone, gone, gone]) = some s ∧
      Solvency.Reach Solvency.current s ∧ usage s = [5] ∧ s.db.books.customerDebits = 5) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (exited ++
        [.exec (.recordGone solvM1) false, solvIncident 4 5 true, gone, gone]) = some s ∧
      Solvency.Reach Solvency.current s ∧ usage s = [5]) ∧
    (∃ s, Solvency.run? gOff solvOne (exited ++ [gone, gone, gone]) = some s ∧
      Solvency.Reach gOff s ∧ usage s = [0, 0, 5] ∧ s.db.books.customerDebits = 5) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-38`: 14 sat at 5 a second buy two seconds and leave 4. The machine is cancelled at 2, and the
provider answers with a date, bills until 5 and stops. With the date at 2 the gone-write posts nothing
past it: the customer has paid 10, and the three seconds after are the operator's exposure. That holds
too where a failover rolls back the commit that stored the date. With the date at 9 the stop comes first
and all five seconds are posted. Without the guard the date changes nothing: the gone-write debits the
customer's last 4 for time after the cancellation took effect, refuting
`no_posting_past_the_cancellation_date`. -/
@[req "LDG-38"]
theorem solvency_exit_bills_past_the_cancellation_date :
    let sent := solvOrdered 14 5 ++ [ .elapse 2 [solvC1], solvDo (.meterMachine solvM1 2),
      solvDo (.sweepExhausted solvM1 ⟨1⟩), solvDo (.decideCancellation ⟨1⟩),
      .dispatchCancellation ⟨1⟩ ]
    let settled := Solvency.Command.episodeEvent ⟨1⟩ (.settled .scheduled)
    let ends : List Solvency.Event :=
      [.elapse 3 [solvC1], .providerStop solvR1, solvDo (.recordGone solvM1)]
    let dated (d : Nat) := sent ++ [.cancelAnswered ⟨1⟩ (.scheduled d), solvDo settled] ++ ends
    let gOff : Solvency.Guards := { Solvency.current with cancellationDateStopsMeter := false }
    let row (s : Solvency.SystemState) : Option (Nat × Option Nat × Bool) :=
      (s.db.machines solvM1).map (fun mr => (mr.meteredSecs, mr.endsAt, mr.gone))
    (∃ s, Solvency.run? Solvency.current solvOne (dated 2) = some s ∧
      Solvency.Reach Solvency.current s ∧ (s.env.res solvR1).billedSecs = 5 ∧
      row s = some (2, some 2, true) ∧ s.db.books.usageComputed solvR1 = 10 ∧
      s.db.books.customerDebits = 10 ∧ solvReserved s solvT1 solvM1 = some 4 ∧
      Solvency.unbilledProviderCost s solvR1 = 15) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (sent ++ [ .cancelAnswered ⟨1⟩ (.scheduled 2), .exec settled false, solvIncident 7 2 true ] ++
          ends) = some s ∧
      Solvency.Reach Solvency.current s ∧ row s = some (2, some 2, true) ∧
      s.db.books.customerDebits = 10) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (dated 9) = some s ∧
      Solvency.Reach Solvency.current s ∧ row s = some (5, some 9, true) ∧
      s.db.books.usageComputed solvR1 = 25) ∧
    (∃ s, Solvency.run? gOff solvOne (dated 2) = some s ∧ Solvency.Reach gOff s ∧
      row s = some (5, some 2, true) ∧ s.db.books.usageComputed solvR1 = 25 ∧
      s.db.books.customerDebits = 14 ∧ solvReserved s solvT1 solvM1 = some 0) := by
  refine ⟨solvRun _ ?_, solvRun _ ?_, solvRun _ ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-38`: the machine above, dispatched at 2 with its mark at 2, 10 sat debited and 4 reserved. Two
priced seconds pass unposted, then two with no rate. A posting of no seconds books those two as an outage,
so the mark is at 4 when the provider answers with a date of 4. That closes the boundary: with a rate
back, no meter posting of a second is admitted, one of none changes nothing, and the gone-write debits
nothing and leaves the mark at 4. Two single guards each turn that into a debit of the customer's last 4
sat with the mark at 6, from the gone-write and from the meter alike: with `boundaryHoldsMark` off the
date bounds the priced seconds alone, and with `cancellationDateStopsMeter` off it bounds nothing. Both
refute `no_posting_past_the_cancellation_date` and `closed_boundary_discards_the_increment`. -/
@[req "LDG-38"]
theorem solvency_booked_outage_reopens_a_closed_boundary :
    let closed := solvOrdered 14 5 ++ [ .elapse 2 [solvC1], solvDo (.meterMachine solvM1 2),
      solvDo (.sweepExhausted solvM1 ⟨1⟩), solvDo (.decideCancellation ⟨1⟩),
      .dispatchCancellation ⟨1⟩, .elapse 2 [solvC1], .elapse 2 [], solvDo (.meterMachine solvM1 0),
      .cancelAnswered ⟨1⟩ (.scheduled 4) ]
    let gone := closed ++ [.providerStop solvR1, solvDo (.recordGone solvM1)]
    let priced := closed ++ [.elapse 0 [solvC1]]
    let markOff : Solvency.Guards := { Solvency.current with boundaryHoldsMark := false }
    let dateOff : Solvency.Guards := { Solvency.current with cancellationDateStopsMeter := false }
    let row (s : Solvency.SystemState) : Option (Nat × Nat × Bool) :=
      (s.db.machines solvM1).map (fun mr => (mr.mark, mr.meteredSecs, mr.gone))
    let kept (evs : List Solvency.Event) (isGone : Bool) : Prop :=
      ∃ s, Solvency.run? Solvency.current solvOne evs = some s ∧ Solvency.Reach Solvency.current s ∧
        row s = some (4, 2, isGone) ∧ s.db.books.usageComputed solvR1 = 10 ∧
        s.db.books.customerDebits = 10 ∧ solvReserved s solvT1 solvM1 = some 4 ∧
        s.db.books.outageSecs solvR1 = 2
    let debited (g : Solvency.Guards) (evs : List Solvency.Event) (isGone : Bool) : Prop :=
      ∃ s, Solvency.run? g solvOne evs = some s ∧ Solvency.Reach g s ∧
        row s = some (6, 4, isGone) ∧ s.db.books.usageComputed solvR1 = 20 ∧
        s.db.books.customerDebits = 14 ∧ solvReserved s solvT1 solvM1 = some 0
    kept closed false ∧ kept gone true ∧
    kept (priced ++ [solvDo (.meterMachine solvM1 0)]) false ∧
    solvRefused solvOne priced (solvDo (.meterMachine solvM1 1)) ∧
    solvRefused solvOne priced (solvDo (.meterMachine solvM1 2)) ∧
    debited markOff gone true ∧ debited markOff (priced ++ [solvDo (.meterMachine solvM1 2)]) false ∧
    debited dateOff gone true ∧ debited dateOff (priced ++ [solvDo (.meterMachine solvM1 2)]) false := by
  refine ⟨solvRun _ ?_, solvRun _ ?_, solvRun _ ?_, ?_, ?_, solvRun _ ?_, solvRun _ ?_, solvRun _ ?_,
    solvRun _ ?_⟩ <;> decide +kernel

/-! ### Runway that is not there, and runway that is -/

/-- A row is not runway. A machine metered to zero is due for the sweep while it bills. An episode
is closed as `abandoned` once its cancellation, sent and never answered, can no longer act, and not a
second earlier. That leaves the machine due again: the closed id is refused and a fresh one opens. -/
@[req "OPS-48"]
theorem solvency_abandoned_episode_is_swept_again :
    let unknown := solvCancelling ++
      [.cancelLost ⟨1⟩, solvDo (.episodeEvent ⟨1⟩ (.settled .needsReconciliation))]
    let abandon := solvDo (.episodeEvent ⟨1⟩ (.resolved .abandoned false))
    let abandoned := unknown ++ [.elapse 5 [solvC1], abandon]
    (∃ s, Solvency.run? Solvency.current solvOne solvSpent = some s ∧
      Solvency.Reach Solvency.current s ∧
      (s.env.res solvR1).status = .billing ∧ solvDue s solvM1 solvR1 = true) ∧
    solvRefused solvOne (unknown ++ [.elapse 4 [solvC1]]) abandon ∧
    (∃ s, Solvency.run? Solvency.current solvOne abandoned = some s ∧
      Solvency.Reach Solvency.current s ∧
      (s.env.res solvR1).status = .billing ∧ solvDue s solvM1 solvR1 = true ∧
      solvRunway s solvM1 = some (2, none) ∧
      s.db.episodeList = [(⟨1⟩, ⟨solvM1, .closed .abandoned, 0, some 0⟩)]) ∧
    solvRefused solvOne abandoned (solvDo (.sweepExhausted solvM1 ⟨1⟩)) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (abandoned ++ [solvDo (.sweepExhausted solvM1 ⟨2⟩)]) = some s ∧
      Solvency.Reach Solvency.current s ∧ Solvency.openEpisodeOn s.db solvM1 = true) := by
  refine ⟨solvRun _ ?_, ?_, solvRun _ ?_, ?_, solvRun _ ?_⟩ <;> decide +kernel

/-- `LDG-16` and `LDG-33`: 10 sat at 5 a second is a date of 2. At instant 1 the machine is covered;
at 2, with no meter posting since and the commitment still reading 10, it is due, and the sweep
takes it. A sweep that reads only the amount refuses it, refuting `sweep_opens_an_episode`. -/
@[req "LDG-16"]
theorem solvency_stale_amount_hides_expired_runway :
    let sweep := solvDo (.sweepExhausted solvM1 ⟨1⟩)
    let gOff : Solvency.Guards := { Solvency.current with sweepReadsClock := false }
    solvRefused solvOne (solvOrdered 10 5 ++ [.elapse 1 [solvC1]]) sweep ∧
    (∃ s, Solvency.Reach Solvency.current s ∧ (∀ s', ¬Solvency.Step gOff s sweep s') ∧
      ∃ s', Solvency.Step Solvency.current s sweep s' ∧
        (s.env.res solvR1).status = .billing ∧ solvReserved s solvT1 solvM1 = some 10 ∧
        solvDue s solvM1 solvR1 = true ∧ Solvency.openEpisodeOn s'.db solvM1 = true) := by
  refine ⟨by decide +kernel, ?_⟩
  exact solvBlocked_sound (creds := [(solvA1, solvK1)])
    (pre := solvOrdered 10 5 ++ [.elapse 2 [solvC1]])
    (fun s s' => (s.env.res solvR1).status = .billing ∧ solvReserved s solvT1 solvM1 = some 10 ∧
      solvDue s solvM1 solvR1 = true ∧ Solvency.openEpisodeOn s'.db solvM1 = true)
    (by decide +kernel)

/-- `LDG-33` and `OPS-41`, with the mark at 0 and the clock at 2: 10 usable sat at 5 a second. The
stored date of 2 has passed and the sweep opens an episode. The worker counts from now, gets 4 and
aborts: no fence, and the date it wrote keeps the sweep away at 3. At 4, metered, nothing is left;
the next episode fences. A worker that counts from the mark gets 2 back and fences a machine with
two seconds of runway, refuting `worker_never_fences_a_machine_with_runway`. -/
@[req "OPS-41"]
theorem solvency_lagging_mark_fences_a_funded_machine :
    let swept := solvOrdered 10 5 ++ [.elapse 2 [solvC1], solvDo (.sweepExhausted solvM1 ⟨1⟩)]
    let decided := solvDo (.decideCancellation ⟨1⟩)
    let gOff : Solvency.Guards := { Solvency.current with workerCountsFromNow := false }
    (Runway.runwayUntil Runway.current 0 (some 0) 10 0 5 = 2 ∧
      Runway.runwayUntil Runway.current 2 (some 0) 10 0 5 = 4 ∧
      Runway.abortDate Runway.current 2 (some 0) 10 0 5 = true) ∧
    (∃ s, Solvency.run? Solvency.current solvOne swept = some s ∧ Solvency.Reach Solvency.current s ∧
      s.env.now = 2 ∧ (s.db.machines solvM1).map (·.mark) = some 0 ∧
      solvRunway s solvM1 = some (2, none) ∧ solvReserved s solvT1 solvM1 = some 10) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (swept ++ [decided]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvRunway s solvM1 = some (4, none) ∧
      s.db.episodeList = [(⟨1⟩, ⟨solvM1, .closed .funded, 0, none⟩)] ∧ s.env.cancelsSent = []) ∧
    solvRefused solvOne (swept ++ [decided]) (.dispatchCancellation ⟨1⟩) ∧
    solvRefused solvOne (swept ++ [decided, .elapse 1 [solvC1]])
      (solvDo (.sweepExhausted solvM1 ⟨2⟩)) ∧
    (∃ s, Solvency.run? Solvency.current solvOne
        (swept ++ [ decided, .elapse 2 [solvC1], solvDo (.meterMachine solvM1 4),
          solvDo (.sweepExhausted solvM1 ⟨2⟩), solvDo (.decideCancellation ⟨2⟩) ]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvRunway s solvM1 = some (4, some ⟨2⟩)) ∧
    (∃ s, Solvency.run? gOff solvOne (swept ++ [decided]) = some s ∧ Solvency.Reach gOff s ∧
      solvRunway s solvM1 = some (2, some ⟨1⟩) ∧ solvReserved s solvT1 solvM1 = some 10) := by
  refine ⟨by decide, solvRun _ ?_, solvRun _ ?_, ?_, ?_, solvRun _ ?_, solvRun _ ?_⟩ <;>
    decide +kernel

/-- `LDG-62`: a spent machine's episode is decided for the fence, unless an extension of its own
commitment commits first. Then the date moves to 6, the worker aborts and the episode closes as
funded. No event settles an episode that way without the worker's decision, and after the fence the
extension is refused. -/
@[req "LDG-62"]
theorem solvency_extension_restores_runway :
    let swept := solvSpent ++ [solvDo (.sweepExhausted solvM1 ⟨1⟩)]
    let decided := solvDo (.decideCancellation ⟨1⟩)
    let extend := solvDo (.extendCommitment solvT1 solvM1 20)
    solvRefused solvOne (swept ++ [extend]) (solvDo (.episodeEvent ⟨1⟩ (.settled .noMutation))) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (swept ++ [extend, decided]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvReserved s solvT1 solvM1 = some 20 ∧
      solvRunway s solvM1 = some (6, none) ∧ solvDue s solvM1 solvR1 = false ∧
      s.db.episodeList = [(⟨1⟩, ⟨solvM1, .closed .funded, 0, none⟩)]) ∧
    (∃ s, Solvency.run? Solvency.current solvOne (swept ++ [decided]) = some s ∧
      Solvency.Reach Solvency.current s ∧ solvRunway s solvM1 = some (2, some ⟨1⟩)) ∧
    solvRefused solvOne (swept ++ [decided]) extend := by
  refine ⟨?_, solvRun _ ?_, solvRun _ ?_, ?_⟩ <;> decide +kernel

end Solvency

end Provisiond.Witnesses
