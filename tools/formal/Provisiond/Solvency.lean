import Provisiond.Req
import Provisiond.Types
import Provisiond.Meter
import Provisiond.Ledger
import Provisiond.Tables
import Provisiond.WalHistory
import Provisiond.Runway

/-! Multi-tenant solvency, unseen billing, failover exposure and the recovery close, in one machine
(`LDG-9`, `LDG-16`, `LDG-31`, `LDG-32`, `LDG-33`, `LDG-35`, `LDG-39`, `LDG-62`, `LDG-66`, `LDG-67`,
`OPS-27`, `OPS-36`, `OPS-41`, `OPS-42`, `OPS-48`, `PRV-41`, `STO-7`, `STO-54`, `STO-56`).

The state keeps apart what a failover can roll back (`Db`, one per commit in `wal`) and what it
cannot (`Env`: the provider, time, configuration, the process's memory, the operation ids already
used, the cancellations already sent). A failover promotes a prefix of the commit history, so a
rolled-back row or posting is really gone while the provider's charge stands. The headline results,
each over every reachable state or transition:

1. `multi_tenant_ledger_conservation`, `multi_tenant_clamping_and_solvency_floor`: usage, setup,
   operation and first-unit debits all go through `Provisiond.Ledger.clamp`.
2. Every fee names the order it arose under and draws on that order's commitment alone:
   `observed_draws_on_its_own_commitment`, `observed_after_release_is_operator_deficiency`,
   `late_fee_never_draws_on_a_replacement`, `late_fee_never_draws_on_an_extension`.
3. A create resolved *absent* gives its commitment back and never attaches or debits afterwards:
   `absent_releases_the_commitment`, `resolved_order_never_attaches`,
   `acknowledged_resolution_is_permanent`, `attach_needs_a_present_machine`.
4. `no_silent_zombie_billing`: what the provider bills has runway left on the clock, an open episode,
   an unresolved create or report, or is what the exhaustion sweep selects next, or an incident's
   alarm is up. Runway is a stored date: `expired_or_unrelated_runway_is_due_for_the_sweep`,
   `runway_expires_without_a_posting`, and `sweep_opens_an_episode` shows the sweep case is acted on.
5. The cancellation worker derives the date again from the later of now and the mark before it fences:
   `runway_until_is_the_ldg33_derivation`, `worker_abort_is_ops41`,
   `decision_follows_the_rederived_date`, `worker_never_fences_a_machine_with_runway`.
6. A late attach carries its cleanup and can still buy runway: `late_attach_enqueues_its_cleanup`,
   `extension_is_admitted_before_the_fence`, `extension_before_the_fence_aborts_cleanup`.
7. The provider hears of a cancellation only after its fence is acknowledged, and nothing takes that
   fence back: `cancellation_waits_for_an_acknowledged_fence`, `sent_cancellation_keeps_its_fence`,
   `no_extension_races_a_sent_cancellation`. A create waits for its record in the same way:
   `create_waits_for_an_acknowledged_record`.
8. `bounded_operator_exposure_under_crash_failover`, for every provider resource, with or without a
   row, over an outage, a lag and unposted fees given as hypotheses. Exposure is read from the
   provider: `acknowledged_machine_exposure_after_failover` covers the rows a failover keeps and
   `unrecorded_resource_is_exposed_in_full` a resource whose row is not there, or not yet.
9. `sync_failover_preserves_acknowledged_commits`, from `Provisiond.WalHistory`'s premises, and
   `matching_establishment_changes_nothing`, `superseded_incident_retry_is_refused`,
   `components_start_only_on_the_latest_incident`.
10. `recovery_close_requires_valid_attestation`, `alarm_clears_only_at_the_close`, and
    `cancellation_never_discharges_a_currency`: a fence is no way round unspent grace.
11. `refusal_stops_every_account_on_the_credential`, `auth_halted_refuses_recovery_dispatch`,
    `unproven_credential_carries_one_request`, `unproven_credential_refuses_a_second_request`.

Each field of `Guards` is one mechanism (`ADR-0025`); `Provisiond.Witnesses` runs a trace with it
off that breaks the matching result.

Assumed, not proved:
* `PromotionPremise`: the promoted replica is a true prefix of the history and, under
  `syncCommitFailover`, reported every acknowledged commit flushed. Both are platform duties.
* The outage, lag and unposted-fee bounds. No transition enforces them;
  `elapsed_time_is_never_refused`.
* A termination recorded by `SEC-46` means the provider has stopped every resource on the account.
* An operation id is never generated twice.

Not modelled:
* one rate, fixed at the order, stands for both provider cost and customer price, so margin is absent,
  as is the protected wind-down amount (`LDG-33`). With nothing protected there is nothing to open a
  wind-down commitment for, so a late attach always takes `OPS-36`'s deficiency arm: its fees, and the
  time the meter posts before an extension, are the operator's;
* a rate outage in full. The sweep, the worker, an extension, a create, a re-derivation and the meter
  all wait for a rate here, but the seconds of the outage are metered when it ends, and `LDG-64`'s
  bound on how long it may last is absent;
* a create's dispatch record as a commit of its own. Here the record and the order are one step, which
  `create_waits_for_an_acknowledged_record` keeps to an acknowledged commit; a record whose reply is
  lost is repeated before anything is sent, and only the repeat appears;
* an extension beside a replacement create's commitment, which `openRunway` refuses until that
  commitment is released;
* `OPS-41`'s step 2, which exempts an operator's retry and a suspended tenant from the funding
  re-check: every cancellation here is a funding cancellation;
* a meter that starts at the end of the prepaid unit (`ADR-0033`): here it starts with the billing,
  which can only bring the date forward;
* abandoning an ambiguous create (`OPS-31`), and giving a reported resource a row;
* the quarantine of creates found after a restore: an order whose dispatch record was lost may be
  sent again here, which only adds states;
* `API-63`'s termination is several commands here, not one transaction; this only adds intermediate
  states;
* that the sweep, the worker, a pass or the operator eventually acts: the results are about safety and
  about what is admitted, not about liveness.
-/

open Std

namespace Provisiond.Solvency

/-! ## Finite association maps -/

/-- Lookup by key in an association list. -/
def assocGet [DecidableEq K] : List (K × V) → K → Option V
  | [], _ => none
  | (k, v) :: rest, q => if q = k then some v else assocGet rest q

/-- Update an existing key in place, or append a new entry if absent. -/
def assocSet [DecidableEq K] : List (K × V) → K → V → List (K × V)
  | [], k, v => [(k, v)]
  | (k', v') :: rest, k, v =>
      if k = k' then (k, v) :: rest else (k', v') :: assocSet rest k v

/-- Remove the first entry matching `k`. -/
def assocErase [DecidableEq K] : List (K × V) → K → List (K × V)
  | [], _ => []
  | (k', v') :: rest, k =>
      if k = k' then rest else (k', v') :: assocErase rest k

/-- Distinct-keys invariant for an association list. -/
def NoDupKeys [DecidableEq K] : List (K × V) → Prop
  | [] => True
  | (k, _) :: rest => assocGet rest k = none ∧ NoDupKeys rest

/-- Sum an integer projection over all entries of an association list. -/
def assocSum (f : V → Int) : List (K × V) → Int
  | [] => 0
  | (_, v) :: rest => f v + assocSum f rest

theorem assocGet_set_self [DecidableEq K] (l : List (K × V)) (k : K) (v : V) :
    assocGet (assocSet l k v) k = some v := by
  induction l with
  | nil => simp [assocSet, assocGet]
  | cons p rest ih =>
    rcases p with ⟨k', v'⟩
    by_cases h : k = k'
    · subst h; simp [assocSet, assocGet]
    · simp [assocSet, assocGet, h, ih]

theorem assocGet_set_other [DecidableEq K] (l : List (K × V)) (k k' : K) (v : V) (hne : k' ≠ k) :
    assocGet (assocSet l k v) k' = assocGet l k' := by
  induction l with
  | nil => simp [assocSet, assocGet, hne]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    by_cases h : k = k0
    · subst h
      simp [assocSet, assocGet, hne]
    · by_cases h2 : k' = k0
      · subst h2; simp [assocSet, assocGet, h]
      · simp [assocSet, assocGet, h, h2, ih]

theorem assocGet_erase_self [DecidableEq K] (l : List (K × V)) (k : K) (hnd : NoDupKeys l) :
    assocGet (assocErase l k) k = none := by
  induction l with
  | nil => simp [assocErase, assocGet]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    rcases hnd with ⟨habs, hrest⟩
    by_cases h : k = k0
    · subst h; simp [assocErase, habs]
    · simp [assocErase, assocGet, h, ih hrest]

theorem assocGet_erase_other [DecidableEq K] (l : List (K × V)) (k k' : K) (hne : k' ≠ k) :
    assocGet (assocErase l k) k' = assocGet l k' := by
  induction l with
  | nil => simp [assocErase, assocGet]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    by_cases h : k = k0
    · subst h; simp [assocErase, assocGet, hne]
    · by_cases h2 : k' = k0
      · subst h2; simp [assocErase, assocGet, h]
      · simp [assocErase, assocGet, h, h2, ih]

theorem noDupKeys_set [DecidableEq K] (l : List (K × V)) (k : K) (v : V) (hnd : NoDupKeys l) :
    NoDupKeys (assocSet l k v) := by
  induction l with
  | nil => simp [assocSet, NoDupKeys, assocGet]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    rcases hnd with ⟨habs, hrest⟩
    by_cases h : k = k0
    · subst h; simp [assocSet, NoDupKeys, habs, hrest]
    · simp only [assocSet, h, ite_false, NoDupKeys]
      refine ⟨?_, ih hrest⟩
      rw [assocGet_set_other rest k k0 v (Ne.symm h)]
      exact habs

theorem noDupKeys_erase [DecidableEq K] (l : List (K × V)) (k : K) (hnd : NoDupKeys l) :
    NoDupKeys (assocErase l k) := by
  induction l with
  | nil => simp [assocErase, NoDupKeys]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    rcases hnd with ⟨habs, hrest⟩
    by_cases h : k = k0
    · subst h; simp [assocErase, hrest]
    · simp only [assocErase, h, ite_false, NoDupKeys]
      refine ⟨?_, ih hrest⟩
      rw [assocGet_erase_other rest k k0 (Ne.symm h)]
      exact habs

theorem assocSum_set_none [DecidableEq K] (f : V → Int) (l : List (K × V)) (k : K) (v : V)
    (hnone : assocGet l k = none) :
    assocSum f (assocSet l k v) = assocSum f l + f v := by
  induction l with
  | nil => simp [assocSet, assocSum]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    simp only [assocGet] at hnone
    split at hnone
    · cases hnone
    · rename_i hne
      simp only [assocSet, hne, ite_false, assocSum, ih hnone]
      omega

theorem assocSum_set_some [DecidableEq K] (f : V → Int) (l : List (K × V)) (k : K) (old v : V)
    (hnd : NoDupKeys l) (hsome : assocGet l k = some old) :
    assocSum f (assocSet l k v) = assocSum f l - f old + f v := by
  induction l with
  | nil => simp [assocGet] at hsome
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    rcases hnd with ⟨_, hrest⟩
    by_cases h : k = k0
    · subst h
      simp only [assocGet, ite_true, Option.some.injEq] at hsome
      subst hsome
      simp only [assocSet, ite_true, assocSum]
      omega
    · simp only [assocGet, h, ite_false] at hsome
      simp only [assocSet, h, ite_false, assocSum, ih hrest hsome]
      omega

theorem assocSum_erase_some [DecidableEq K] (f : V → Int) (l : List (K × V)) (k : K) (old : V)
    (hnd : NoDupKeys l) (hsome : assocGet l k = some old) :
    assocSum f (assocErase l k) = assocSum f l - f old := by
  induction l with
  | nil => simp [assocGet] at hsome
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    rcases hnd with ⟨_, hrest⟩
    by_cases h : k = k0
    · subst h
      simp only [assocGet, ite_true, Option.some.injEq] at hsome
      subst hsome
      simp only [assocErase, ite_true, assocSum]
      omega
    · simp only [assocGet, h, ite_false] at hsome
      simp only [assocErase, h, ite_false, assocSum, ih hrest hsome]
      omega

/-- Writing back what is there changes nothing. -/
theorem assocSet_same [DecidableEq K] {l : List (K × V)} {k : K} {v : V}
    (h : assocGet l k = some v) : assocSet l k v = l := by
  induction l with
  | nil => simp [assocGet] at h
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    by_cases hk : k = k0
    · subst hk
      simp only [assocGet, ite_true, Option.some.injEq] at h
      subst h; simp [assocSet]
    · simp only [assocGet, hk, ite_false] at h
      simp [assocSet, hk, ih h]

/-- Looking up after a keyed update of every value updates the looked-up value. -/
theorem assocGet_map_val [DecidableEq K] (g : K → V → V) (l : List (K × V)) (k : K) :
    assocGet (l.map (fun p => (p.1, g p.1 p.2))) k = (assocGet l k).map (g k) := by
  induction l with
  | nil => simp [assocGet]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    by_cases h : k = k0
    · subst h; simp [assocGet]
    · simp [assocGet, h, ih]

/-- A prefix shadows what it is prepended to. -/
theorem assocGet_append [DecidableEq K] (l r : List (K × V)) (k : K) :
    assocGet (l ++ r) k = (assocGet l k).or (assocGet r k) := by
  induction l with
  | nil => simp [assocGet]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    by_cases h : k = k0
    · subst h; simp [assocGet]
    · simp [assocGet, h, ih]

theorem assocGet_mem [DecidableEq K] {l : List (K × V)} {k : K} {v : V}
    (h : assocGet l k = some v) : (k, v) ∈ l := by
  induction l with
  | nil => simp [assocGet] at h
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    by_cases hk : k = k0
    · subst hk
      simp only [assocGet, ite_true, Option.some.injEq] at h
      subst h
      exact List.mem_cons_self
    · simp only [assocGet, hk, ite_false] at h
      exact List.mem_cons_of_mem _ (ih h)

theorem mem_assocGet [DecidableEq K] {l : List (K × V)} {k : K} {v : V}
    (hnd : NoDupKeys l) (hmem : (k, v) ∈ l) : assocGet l k = some v := by
  induction l with
  | nil => cases hmem
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    rcases hnd with ⟨habs, hrest⟩
    cases hmem with
    | head => simp [assocGet]
    | tail _ hm =>
      by_cases hk : k = k0
      · subst hk
        have := ih hrest hm
        rw [habs] at this
        cases this
      · simp [assocGet, hk, ih hrest hm]

/-! ## Accounts, provider resources and money -/

structure AccountId where
  n : Nat
  deriving DecidableEq, Repr

structure ProviderId where
  n : Nat
  deriving DecidableEq, Repr

/-- An opaque name for the credential an account is configured with; never the secret or a value
derived from it (`PRV-41`). -/
structure CredentialId where
  n : Nat
  deriving DecidableEq, Repr

structure CurrencyId where
  n : Nat
  deriving DecidableEq, Repr

/-- One provider resource: the account it bills to and its identifier there. -/
abbrev ResourceKey := AccountId × ProviderId

/-- Recorded provider account status (`STO-47`). `authHalted` is `credentials_rejected`. -/
inductive AccountState
  | healthy
  | unreachable
  | authHalted
  | terminated
  deriving DecidableEq, Repr

/-- What the provider itself is doing with a resource. -/
inductive ResourceStatus
  | absent
  | billing
  | stopped
  deriving DecidableEq, Repr

/-- One resource on the provider's side: the order that created it (its correlator), the rate it was
ordered at, when billing began, and what the provider has charged. `billedSecs` and `feesCharged`
are the whole charge. `runUnmetered` and `outageUnmetered` split the time charged since the last
acknowledged meter posting by whether the engine was running or down, and `feesUnposted` is the fees
no acknowledged posting covers. A store rollback cannot turn any of them back. -/
structure Resource where
  status          : ResourceStatus := .absent
  order           : Option OperationId := none
  rate            : Rat := 0
  startedAt       : Nat := 0
  billedSecs      : Nat := 0
  runUnmetered    : Nat := 0
  outageUnmetered : Nat := 0
  feesCharged     : Nat := 0
  feesUnposted    : Nat := 0
  deriving DecidableEq, Repr

/-- Which operation's authority a commitment carries. `LDG-39` says of a late attach's wind-down
commitment that it "belongs to a different operation and MUST NOT be decremented by this fee".
`extension` is the commitment `LDG-62` "opens" "where the machine has none": it funds the machine it
was opened for and pays no fee of the order the machine came from. -/
inductive CommitmentPurpose
  | create
  | windDown
  | extension
  deriving DecidableEq, Repr

/-- An open commitment for one machine on one provider account (`LDG-9`, `LDG-31`, `LDG-32`).
`order` is the operation it was opened for, and is what tells it from a later commitment under the
same machine id. -/
structure Commitment where
  account  : AccountId
  order    : OperationId
  purpose  : CommitmentPurpose
  reserved : Int
  deriving DecidableEq, Repr

/-- One tenant's accounting state (`LDG-9`, `LDG-31`, `LDG-35`). -/
structure TenantState where
  ledgerSum         : Int
  available         : Int
  snapshotAvailable : Int
  commitmentList    : List (MachineId × Commitment)
  deriving DecidableEq, Repr

def TenantState.commitments (t : TenantState) (m : MachineId) : Option Commitment :=
  assocGet t.commitmentList m

/-- Sum of reserved amounts across a tenant's open commitments (`LDG-9`). -/
@[req "LDG-9"]
def sumReserved (cs : List (MachineId × Commitment)) : Int :=
  assocSum (fun c => c.reserved) cs

/-- `LDG-31`'s machine-attributable debits: "`usage_debit`, `setup_fee_debit`,
`operation_fee_debit`, `first_unit_debit`". -/
@[req "LDG-31"]
inductive DebitKind
  | usage
  | setupFee
  | operationFee
  | firstUnit
  deriving DecidableEq, Repr

/-- The purpose-only rule: a create's own obligations stay off a wind-down commitment. It is not
enough, because a replacement commitment has the same purpose; `Commitment.pays` is the rule. -/
@[req "LDG-39"]
def DebitKind.drawsOn : DebitKind → CommitmentPurpose → Bool
  | .setupFee, .create | .firstUnit, .create => true
  | .setupFee, .windDown | .firstUnit, .windDown => false
  | .setupFee, .extension | .firstUnit, .extension => false
  | .usage, _ | .operationFee, _ => true

/-- What a computed debit is for. `order` is the operation the obligation arose under and `resource`
the provider resource it was charged on, so neither has to be guessed from the machine id. -/
@[req "LDG-67"]
structure Obligation where
  tenant   : TenantId
  machine  : MachineId
  order    : OperationId
  resource : ResourceKey
  kind     : DebitKind
  deriving DecidableEq, Repr

/-- One computed debit and its split. `computed` is what the meter or fee schedule produced,
`customer` is the ledger debit, and `paired` says whether an eligible commitment was open. A zero
computed debit is kept as evidence that the increment was metered; it moves no balance. -/
structure Posting where
  owed     : Obligation
  computed : Int
  customer : Int
  paired   : Bool
  deriving DecidableEq, Repr

/-- The part of a computed debit the operator bears (`LDG-31`, `LDG-66`). -/
@[req "LDG-66"]
def Posting.absorbed (p : Posting) : Int := p.computed - p.customer

/-- Sum an integer projection over postings. -/
def sumPostings (f : Posting → Int) : List Posting → Int
  | [] => 0
  | p :: ps => f p + sumPostings f ps

/-- Every tenant's ledger, with the postings the debits came from. -/
structure Books where
  tenantList    : List (TenantId × TenantState)
  totalDeposits : Int
  postings      : List Posting
  deriving DecidableEq, Repr

def Books.empty : Books := { tenantList := [], totalDeposits := 0, postings := [] }

/-- Everything customers have been debited, across tenants and debit kinds. -/
@[req "LDG-9"]
def Books.customerDebits (b : Books) : Int := sumPostings (·.customer) b.postings

/-- Everything the operator has absorbed, across tenants and debit kinds (`LDG-66`). -/
@[req "LDG-66"]
def Books.operatorDeficiency (b : Books) : Int := sumPostings Posting.absorbed b.postings

/-- Total ledger balance across all enrolled tenants (`LDG-9`). -/
@[req "LDG-9"]
def Books.tenantBalances (b : Books) : Int := assocSum (·.ledgerSum) b.tenantList

/-- What the meter computed for a provider resource, before any clamp. -/
def Books.usageComputed (b : Books) (key : ResourceKey) : Int :=
  sumPostings (fun p => if p.owed.resource = key ∧ p.owed.kind = .usage then p.computed else 0)
    b.postings

/-- The fees computed for a provider resource, before any clamp. -/
def Books.feeComputed (b : Books) (key : ResourceKey) : Int :=
  sumPostings (fun p => if p.owed.resource = key ∧ p.owed.kind ≠ .usage then p.computed else 0)
    b.postings

/-- What customers were actually debited for a provider resource, all kinds together. -/
def Books.customerDebited (b : Books) (key : ResourceKey) : Int :=
  sumPostings (fun p => if p.owed.resource = key then p.customer else 0) b.postings

/-- What the operator absorbed for a provider resource, all kinds together. -/
def Books.absorbedOn (b : Books) (key : ResourceKey) : Int :=
  sumPostings (fun p => if p.owed.resource = key then p.absorbed else 0) b.postings

/-- The open commitment under a machine id, if there is one. -/
def Books.commitment (b : Books) (tid : TenantId) (m : MachineId) : Option Commitment :=
  (assocGet b.tenantList tid).bind (·.commitments m)

/-! ## The store -/

/-- A managed machine row. `key` is its provider resource, `order` the create it came from and
`billableFrom` the instant its billing began; `gone` records an evidenced absence. `runwayUntil` is
`machines.runway_until`, the date some writer derived and stored: it does not move with the clock or
with a meter posting. `fencedBy` is `machines.destroy_committed`, which "holds the episode, not the
attempt" (`OPS-42`). -/
structure MachineRecord where
  tenant                : TenantId
  key                   : ResourceKey
  order                 : OperationId
  billableFrom          : Nat
  currency              : CurrencyId
  providerRate          : Rat
  meteredSecs           : Nat
  roundingCredit        : Rat
  gone                  : Bool
  runwayUntil           : Nat
  fencedBy              : Option EpisodeId
  unreleasedAttachments : Nat
  deriving DecidableEq, Repr

/-- The instant the machine is metered up to. -/
def MachineRecord.mark (mr : MachineRecord) : Nat := mr.billableFrom + mr.meteredSecs

/-- A cancellation has fenced the machine. -/
def MachineRecord.fenced (mr : MachineRecord) : Bool := mr.fencedBy.isSome

/-- `LDG-33`'s `floor(usable_sats / current_customer_rate)`, in seconds. -/
@[req "LDG-33"]
def MachineRecord.secondsBought (mr : MachineRecord) (usable : Int) : Nat :=
  ((usable : Rat) / mr.providerRate).floor.toNat

/-- `LDG-33`'s derivation at instant `now`: `max(now, mark) + floor(usable_sats / rate)`. Every
writer of the stored date computes this, and so does the cancellation worker's re-check (`OPS-41`).
`now` is an argument of its own: a mark that lags the clock does not stand in for it.
`runway_until_is_the_ldg33_derivation` ties it to `Provisiond.Runway.runwayUntil`. -/
@[req "LDG-33"]
def MachineRecord.deriveRunway (mr : MachineRecord) (now : Nat) (usable : Int) : Nat :=
  max now mr.mark + mr.secondsBought usable

/-- This commitment funds this machine: it is on the account the resource bills to, and it is either
the create's own, opened for the order the row came from, or one an extension opened for the machine
(`LDG-62`). A replacement create's commitment under the same machine id is neither. -/
@[req "LDG-62"]
def Commitment.Funds (c : Commitment) (mr : MachineRecord) : Prop :=
  c.account = mr.key.1 ∧
    ((c.purpose = .create ∧ c.order = mr.order) ∨ c.purpose = .extension)

instance (c : Commitment) (mr : MachineRecord) : Decidable (c.Funds mr) := by
  unfold Commitment.Funds; infer_instance

/-- `LDG-33`'s `usable_sats`: what the machine's own commitment still holds. Nothing is protected
here; see the module's list of what is not modelled. -/
@[req "LDG-33"]
def Books.usable (b : Books) (m : MachineId) (mr : MachineRecord) : Int :=
  match b.commitment mr.tenant m with
  | none => 0
  | some c => if c.Funds mr then c.reserved else 0

/-- The row with its date derived again from these books at instant `now`. -/
@[req "LDG-33"]
def MachineRecord.rederived (mr : MachineRecord) (now : Nat) (b : Books) (m : MachineId) :
    MachineRecord :=
  { mr with runwayUntil := mr.deriveRunway now (b.usable m mr) }

/-- What this machine's meter owes for. -/
def MachineRecord.usage (mr : MachineRecord) (m : MachineId) : Obligation :=
  ⟨mr.tenant, m, mr.order, mr.key, .usage⟩

/-- What an operation id was issued for: the commitment opened with it. Kept after the commitment is
released, which is how a late obligation still finds its tenant and machine. -/
structure OrderRecord where
  tenant  : TenantId
  machine : MachineId
  account : AccountId
  purpose : CommitmentPurpose
  deriving DecidableEq, Repr

/-- An unresolved create and the obligations parked on it until it resolves (`OPS-27`, `LDG-67`).
`key` names the resource the order would have produced and `currency` what it is priced in. `sentAt`
is when the request went out: `OPS-33`'s negative window and `PRV-36`'s visibility window run from
it. -/
@[req "LDG-67"]
structure ParkedCreate where
  order     : OperationId
  tenant    : TenantId
  machine   : MachineId
  key       : ResourceKey
  currency  : CurrencyId
  sentAt    : Nat
  setupFee  : Nat
  firstUnit : Nat
  deriving DecidableEq, Repr

def ParkedCreate.owes (r : ParkedCreate) (kind : DebitKind) : Obligation :=
  ⟨r.tenant, r.machine, r.order, r.key, kind⟩

def ParkedCreate.fees (r : ParkedCreate) : Nat := r.setupFee + r.firstUnit

/-- An exposure-reducing cancellation episode, in `Provisiond.Tables`' states (`OPS-48`). -/
structure EpisodeRecord where
  machine : MachineId
  state   : Tables.Episode
  deriving DecidableEq, Repr

/-- `STO-56`'s incident-keyed attestation. It names the account and the commit retained as
evidence; whether that commit shows the termination is read from the history, not asserted. -/
@[req "STO-56"]
structure Attestation where
  account  : AccountId
  evidence : WalHistory.CommitId
  deriving DecidableEq, Repr

/-- `STO-56`'s incident record. `restoreInstant` is the instant of the transaction that inserted it;
a retry has to bring the same one. `establishedAt` is the length of the promoted history it was
established on. `terminatedAtEstablishment` is `none` only for a record established before those
snapshots were kept. The incident's alarm is up exactly while `closedAt` is empty. -/
@[req "STO-56"]
structure RecoveryIncident where
  incidentId                : Nat
  supersedes                : Option Nat
  restoreInstant            : Nat
  establishedAt             : Nat
  stepsCompleted            : Nat
  graceEndsAt               : Option Nat
  rateBaseline              : List (CurrencyId × Nat)
  firstPass                 : List (AccountId × Nat)
  secondPass                : List AccountId
  terminatedAtEstablishment : Option (List AccountId)
  attestations              : List Attestation
  closedAt                  : Option Nat
  deriving DecidableEq, Repr

/-- Everything a failover can roll back: the contents of the component's store. `orders` says what
each operation id was issued for and `dispatched` which creates have been sent; `unresolved` holds
creates that may have been dispatched, with their parked fees; `reports` holds resources a complete
account pass found with no record behind them (`OPS-32`). -/
structure Db where
  books          : Books
  machineList    : List (MachineId × MachineRecord)
  episodeList    : List (EpisodeId × EpisodeRecord)
  orders         : List (OperationId × OrderRecord)
  dispatched     : List OperationId
  unresolved     : List ParkedCreate
  reports        : List ResourceKey
  statusList     : List (AccountId × AccountState)
  incident       : Option RecoveryIncident
  pastIncidents  : List RecoveryIncident
  runningParents : List OperationId
  waitingParents : List OperationId
  deriving DecidableEq, Repr

def Db.empty : Db :=
  { books := .empty, machineList := [], episodeList := [], orders := [], dispatched := [],
    unresolved := [], reports := [], statusList := [], incident := none, pastIncidents := [],
    runningParents := [], waitingParents := [] }

def Db.tenants (db : Db) (tid : TenantId) : Option TenantState := assocGet db.books.tenantList tid

def Db.machines (db : Db) (m : MachineId) : Option MachineRecord := assocGet db.machineList m

/-- An unresolved create names this resource. -/
def Db.Awaits (db : Db) (key : ResourceKey) : Prop := ∃ r ∈ db.unresolved, r.key = key

instance (db : Db) (key : ResourceKey) : Decidable (db.Awaits key) := by
  unfold Db.Awaits; infer_instance

/-- Recorded account status; an account with no record is `healthy`, `SEC-46`'s default row. -/
def Db.status (db : Db) (acc : AccountId) : AccountState :=
  (assocGet db.statusList acc).getD .healthy

/-! ## Outside the store -/

/-- What a failover cannot roll back: the provider, elapsed time, the deployment's configuration and
the process's own memory. `terminated` holds accounts the provider has ended. `issued` holds every
operation id ever used: an id is generated once, so a rollback does not make one available again.
`rated` holds the currencies with a rate in force now (`LDG-59`). `pending` holds requests the
process has sent and has no reply to, and `accepted` the credentials the provider has accepted in
this process (`PRV-41`). `cancelsSent` holds every cancellation request ever sent, by episode and
machine: a rollback does not call one back. -/
structure Env where
  now                : Nat
  issued             : List OperationId
  pending            : List AccountId
  resources          : List (ResourceKey × Resource)
  terminated         : List AccountId
  credentials        : List (AccountId × CredentialId)
  stoppedCredentials : List CredentialId
  accepted           : List CredentialId
  cancelsSent        : List (EpisodeId × MachineId)
  rated              : List CurrencyId
  rateTime           : List (CurrencyId × Nat)
  rederivationSecs   : Nat
  visibilitySecs     : Nat
  negativeWindowSecs : Nat
  deriving DecidableEq, Repr

def Env.res (e : Env) (key : ResourceKey) : Resource := (assocGet e.resources key).getD {}

/-- The credential an account is configured with; `none` for an account not configured. -/
@[req "PRV-41"]
def Env.credentialOf (e : Env) (acc : AccountId) : Option CredentialId :=
  assocGet e.credentials acc

/-- A request is outstanding on this credential, from whichever account it was sent. -/
@[req "PRV-41"]
def Env.outstandingOn (e : Env) (cred : CredentialId) : Bool :=
  e.pending.any (fun a => decide (e.credentialOf a = some cred))

/-- The provider answered a request on this account with something other than an `authentication`
refusal, so it has accepted the account's credential in this process. -/
@[req "PRV-41"]
def Env.accept (e : Env) (acc : AccountId) : Env :=
  match e.credentialOf acc with
  | none => e
  | some cred => { e with accepted := cred :: e.accepted }

def rateTimeOf (l : List (CurrencyId × Nat)) (c : CurrencyId) : Nat := (assocGet l c).getD 0

/-- Provider time on one resource: it is charged for exactly while it bills. -/
def Resource.elapse (dt : Nat) (outage : Bool) (r : Resource) : Resource :=
  if r.status = .billing then
    { r with
      billedSecs := r.billedSecs + dt
      runUnmetered := if outage then r.runUnmetered else r.runUnmetered + dt
      outageUnmetered := if outage then r.outageUnmetered + dt else r.outageUnmetered }
  else r

/-- An acknowledged posting of `dt` seconds takes them off the unmetered clocks. -/
def Resource.consume (dt : Nat) (r : Resource) : Resource :=
  { r with
    runUnmetered := r.runUnmetered - dt
    outageUnmetered := r.outageUnmetered - (dt - r.runUnmetered) }

/-- The provider accepts an order: billing starts now, and its fees are due at once. `posted` says
whether an acknowledged posting covers them. -/
def Resource.start (order : OperationId) (rate : Rat) (now fees : Nat) (posted : Bool) : Resource :=
  { status := .billing, order := some order, rate := rate, startedAt := now, feesCharged := fees
    feesUnposted := if posted then 0 else fees }

/-- One more fee charged by the provider. -/
def Resource.charge (n : Nat) (posted : Bool) (r : Resource) : Resource :=
  { r with
    feesCharged := r.feesCharged + n
    feesUnposted := if posted then r.feesUnposted else r.feesUnposted + n }

/-- An acknowledged posting covers fees charged earlier. -/
def Resource.settle (n : Nat) (posted : Bool) (r : Resource) : Resource :=
  { r with feesUnposted := if posted then r.feesUnposted - n else r.feesUnposted }

/-- Everything the provider has charged for a resource: its time at its rate, and its fees. Nothing
in the store is read. -/
@[req "LDG-35"]
def Resource.charged (r : Resource) : Rat :=
  r.rate * (r.billedSecs : Rat) + ((r.feesCharged : Int) : Rat)

/-- Time passing. No account status, window or outage length refuses it. `priced` is the currencies
that have a rate over it, and still have one at its end. -/
def Env.elapse (e : Env) (dt : Nat) (outage : Bool) (priced : List CurrencyId) : Env :=
  { e with
    now := e.now + dt
    resources := e.resources.map (fun p => (p.1, Resource.elapse dt outage p.2))
    rated := priced
    rateTime := priced.eraseDups.foldl
      (fun l c => assocSet l c (rateTimeOf l c + dt)) e.rateTime }

def Env.setRes (e : Env) (key : ResourceKey) (r : Resource) : Env :=
  { e with resources := assocSet e.resources key r }

/-! ## Guards -/

/-- One switch per safety mechanism (`ADR-0025`); `Provisiond.Witnesses` holds what each one off
admits. -/
structure Guards where
  /-- `LDG-31`: a debit stops at the commitment's remaining amount. -/
  clampAtCommitment : Bool
  /-- `LDG-39`: a debit whose commitment was released is the operator's, never available's. -/
  releasedDebitIsOperators : Bool
  /-- `LDG-39`: a debit draws on the commitment of the order it arose under, not on whichever
  commitment is open for the machine id. -/
  debitsBoundToOrder : Bool
  /-- `LDG-16`: the sweep routes on the runway date and the clock, not on the last written amount. -/
  sweepReadsClock : Bool
  /-- `LDG-33`, `OPS-41`: the worker re-derives from the later of now and the mark, not from the
  mark alone. -/
  workerCountsFromNow : Bool
  /-- `LDG-35`: an open authorizes against the live balance rather than an earlier read. -/
  serializedAuth : Bool
  /-- `OPS-27`: an ambiguous create leaves an unresolved record. -/
  trackProviderOrders : Bool
  /-- `OPS-43`, `STO-7`: the order goes out only after the commit that records it is acknowledged.
  -/
  createAwaitsRecordAck : Bool
  /-- `OPS-27`: a create attaches only a machine the direct read finds; one that landed and is gone
  resolves absent. -/
  observeConfirmsPresence : Bool
  /-- `OPS-36`: a late attach enqueues its cleanup cancellation in its own commit. -/
  lateAttachEnqueuesCleanup : Bool
  /-- `STO-7`: a promoted standby holds every acknowledged commit. This is the deployment and
  platform premise `Provisiond.WalHistory.SynchronousCommit` states; it says nothing about how long
  the outage lasted. -/
  syncCommitFailover : Bool
  /-- `STO-56`: repeating establishment with a committed id changes nothing on that record. -/
  matchingEstablishmentIsNoOp : Bool
  /-- `STO-56`: a retry matches the latest incident alone, never one it superseded. -/
  retryNamesLatestIncident : Bool
  /-- `OPS-41`: a funding cancellation also waits for the grace its currency has not spent. -/
  cancelWaitsForRateTime : Bool
  /-- `OPS-42`, `STO-7`: the provider call waits for the fence to be acknowledged. -/
  dispatchAwaitsFenceAck : Bool
  /-- `STO-56`: every configured account is discharged before the close, not just one. -/
  everyAccountDischarged : Bool
  /-- `STO-56`: the terminated-account exception needs evidence from establishment. -/
  requireTerminatedAttestation : Bool
  /-- `PRV-41`: a recorded `credentials_rejected` is read before each dispatch. -/
  haltDispatchOnAuthFailure : Bool
  /-- `PRV-41`: a refusal stops the credential, on every account configured with it. -/
  stopSharedCredential : Bool
  /-- `PRV-41`: a credential the provider has not accepted yet carries one request at a time. -/
  serializeUnprovenCredential : Bool
  deriving DecidableEq, Repr

/-- Every guard enabled. -/
@[req "LDG-9"]
def current : Guards :=
  { clampAtCommitment := true
    releasedDebitIsOperators := true
    debitsBoundToOrder := true
    sweepReadsClock := true
    workerCountsFromNow := true
    serializedAuth := true
    trackProviderOrders := true
    createAwaitsRecordAck := true
    observeConfirmsPresence := true
    lateAttachEnqueuesCleanup := true
    syncCommitFailover := true
    matchingEstablishmentIsNoOp := true
    retryNamesLatestIncident := true
    cancelWaitsForRateTime := true
    dispatchAwaitsFenceAck := true
    everyAccountDischarged := true
    requireTerminatedAttestation := true
    haltDispatchOnAuthFailure := true
    stopSharedCredential := true
    serializeUnprovenCredential := true }

/-! ## The system: a store history beside the outside world -/

/-- `wal` pairs each commit with the store it left, so a prefix of the history is a store. `acks`
records, per commit, whether its acknowledgement was received. `running` is false between a
failover's establishing commit and its acknowledgement. -/
structure SystemState where
  env            : Env
  base           : Db
  wal            : List (WalHistory.CommitId × Db)
  acks           : List WalHistory.Ack
  nextToken      : Nat
  running        : Bool
  lastDispatches : List AccountId
  deriving DecidableEq, Repr

def SystemState.init (credentials : List (AccountId × CredentialId))
    (rederivationSecs visibilitySecs negativeWindowSecs : Nat) : SystemState :=
  { env :=
      { now := 0, issued := [], pending := [], resources := [], terminated := [],
        credentials := credentials, stoppedCredentials := [], accepted := [], cancelsSent := [],
        rated := [], rateTime := [],
        rederivationSecs := rederivationSecs,
        visibilitySecs := visibilitySecs,
        negativeWindowSecs := negativeWindowSecs }
    base := .empty, wal := [], acks := [], nextToken := 0, running := true, lastDispatches := [] }

/-- The store after the first `n` commits of a history. -/
def snapAt (base : Db) (wal : List (WalHistory.CommitId × Db)) : Nat → Db
  | 0 => base
  | n + 1 => (wal[n]?.map (·.2)).getD base

/-- The live store: the one the whole history leaves. -/
def SystemState.db (s : SystemState) : Db := snapAt s.base s.wal s.wal.length

/-- The commit history, as `Provisiond.WalHistory` reads one. -/
@[req "STO-7"]
def SystemState.history (s : SystemState) : WalHistory.History := s.wal.map (·.1)

/-- What one admitted command does. -/
structure Effect where
  env        : Env
  db         : Db
  dispatched : List AccountId := []

/-- Append the effect's store as one commit, with or without its acknowledgement. -/
def commit (s : SystemState) (eff : Effect) (acked : Bool) : SystemState :=
  { s with
    env := eff.env
    wal := s.wal ++ [(⟨s.nextToken⟩, eff.db)]
    acks := s.acks ++ [⟨⟨s.nextToken⟩, s.wal.length, acked⟩]
    nextToken := s.nextToken + 1
    lastDispatches := eff.dispatched }

/-! ## What the theorems speak about -/

/-- An open commitment funds the machine (`LDG-62`). -/
def Funding (b : Books) (m : MachineId) (mr : MachineRecord) : Prop :=
  ∃ c, b.commitment mr.tenant m = some c ∧ c.Funds mr

/-- The machine has runway left at `now`: its own commitment is open and its stored date has not
been reached. `LDG-16`: "An instant reached has passed". A positive remaining amount is not enough:
between two meter postings it is stale, and it may belong to another order. -/
@[req "OPS-48"]
def Funded (now : Nat) (b : Books) (m : MachineId) (mr : MachineRecord) : Prop :=
  Funding b m mr ∧ now < mr.runwayUntil

/-- What the sweep reads: "where its stored `runway_until` has passed". Without the guard, the last
written amount alone. -/
@[req "LDG-16"]
def datePassed (g : Guards) (now : Nat) (b : Books) (m : MachineId) (mr : MachineRecord) : Bool :=
  if g.sweepReadsClock then decide (mr.runwayUntil ≤ now)
  else match b.commitment mr.tenant m with
    | none => true
    | some c => decide (c.reserved ≤ 0)

/-- The date the cancellation worker re-derives at `now`, from what its transaction reads
(`OPS-41`). Without the guard it counts from the mark alone, which is the date the sweep already saw
pass. -/
@[req "OPS-41"]
def workerDate (g : Guards) (now : Nat) (b : Books) (m : MachineId) (mr : MachineRecord) : Nat :=
  if g.workerCountsFromNow then mr.deriveRunway now (b.usable m mr)
  else mr.mark + mr.secondsBought (b.usable m mr)

def openEpisodeOn (db : Db) (m : MachineId) : Bool :=
  db.episodeList.any (fun p => decide (p.2.machine = m) && p.2.state.isOpen)

/-- The resource has a row, and that row has runway left on the clock. -/
def TrackedWithActiveRunway (s : SystemState) (key : ResourceKey) : Prop :=
  ∃ m mr, s.db.machines m = some mr ∧ mr.key = key ∧ Funded s.env.now s.db.books m mr

/-- An open cancellation episode on the resource's machine, an unresolved create naming the
resource, or an account pass's report of it. -/
def HasOpenEpisodeOrReconciliation (db : Db) (key : ResourceKey) : Prop :=
  (∃ m mr, db.machines m = some mr ∧ mr.key = key ∧ openEpisodeOn db m = true) ∨
  db.Awaits key ∨ key ∈ db.reports

/-- The exhaustion sweep's own predicate: a present machine whose stored date has passed, with no
episode open. `sweep_opens_an_episode` is what makes this a state the system acts on and not a gap,
as soon as the machine's currency has a rate. -/
@[req "OPS-48"]
def SweepDue (s : SystemState) (key : ResourceKey) : Prop :=
  ∃ m mr, s.db.machines m = some mr ∧ mr.key = key ∧ mr.gone = false ∧
    mr.runwayUntil ≤ s.env.now ∧ openEpisodeOn s.db m = false

/-- A recovery incident is open, which is what its alarm reports. -/
@[req "STO-56"]
def IncidentAlarmActive (db : Db) : Prop :=
  ∃ inc, db.incident = some inc ∧ inc.closedAt = none

/-- The last transition sent a request to this account (`PRV-41`). -/
def DispatchedToProvider (s : SystemState) (acc : AccountId) : Prop :=
  acc ∈ s.lastDispatches

/-- Everything the provider has charged for a resource less what customers were actually debited for
it: the operator's whole exposure, absorbed amounts included. It is read from the provider's side, so
a row or a fee posting the store has lost raises it and never hides it. One rate stands for cost and
price, so no margin hides any of it either. -/
@[req "LDG-66"]
def operatorExposure (s : SystemState) (key : ResourceKey) : Rat :=
  (s.env.res key).charged - (s.db.books.customerDebited key : Rat)

/-- The part of that exposure no posting covers yet, time and fees alike. -/
@[req "LDG-38"]
def unbilledProviderCost (s : SystemState) (key : ResourceKey) : Rat :=
  (s.env.res key).charged -
    ((s.db.books.usageComputed key : Rat) + (s.db.books.feeComputed key : Rat))

/-- No machine row names this resource. -/
def Unrecorded (db : Db) (key : ResourceKey) : Prop :=
  ∀ m mr, db.machines m = some mr → mr.key ≠ key

/-! ## Commands -/

/-- What a running component, or the operator through it, commits to the store. -/
inductive Command
  | enrolTenant (tid : TenantId)
  | deposit (tid : TenantId) (amount : Int)
  | attributeDeposit (src dst : TenantId) (amount : Int)
  | takeSnapshot (tid : TenantId)
  | openCommitment (tid : TenantId) (m : MachineId) (order : OperationId) (acc : AccountId)
      (purpose : CommitmentPurpose) (amount : Int)
  | extendCommitment (tid : TenantId) (m : MachineId) (amount : Int)
  | openRunway (tid : TenantId) (m : MachineId) (order : OperationId) (amount : Int)
  | releaseCommitment (tid : TenantId) (m : MachineId)
  | postFee (order : OperationId) (amount : Nat)
  | meterMachine (m : MachineId) (dt : Nat)
  | resetMeterPeriod (m : MachineId)
  | rederiveRunway (m : MachineId)
  | provisionMachine (tid : TenantId) (m : MachineId) (key : ResourceKey) (cur : CurrencyId)
      (rate credit : Rat) (attachments setupFee firstUnit : Nat)
  | ambiguousCreate (tid : TenantId) (m : MachineId) (key : ResourceKey) (cur : CurrencyId)
      (rate : Rat) (setupFee firstUnit : Nat) (landed : Bool)
  | resolveObserved (order : OperationId) (credit : Rat) (attachments : Nat) (cleanup : EpisodeId)
  | resolveAbsent (order : OperationId)
  | dismissReport (key : ResourceKey)
  | sweepExhausted (m : MachineId) (eid : EpisodeId)
  | decideCancellation (eid : EpisodeId)
  | episodeEvent (eid : EpisodeId) (ev : Tables.Event)
  | recordGone (m : MachineId)
  | releaseAttachment (m : MachineId)
  | recordUnreachable (acc : AccountId)
  | recordHealthy (acc : AccountId)
  | recordTerminated (acc : AccountId)
  | authRefusal (acc : AccountId)
  | replaceCredential (acc : AccountId) (cred : CredentialId)
  | startParent (op : OperationId)
  | resolveParent (op : OperationId)
  | markStep
  | accountPass (acc : AccountId)
  | recordAttestation (att : Attestation)
  | closeIncident (incidentId : Nat)
  deriving DecidableEq, Repr

/-! ### Money -/

def bookEnrol (b : Books) (tid : TenantId) : Option Books :=
  match assocGet b.tenantList tid with
  | some _ => none
  | none =>
    some { b with
      tenantList := assocSet b.tenantList tid
        { ledgerSum := 0, available := 0, snapshotAvailable := 0, commitmentList := [] } }

def bookDeposit (b : Books) (tid : TenantId) (amount : Int) : Option Books :=
  match assocGet b.tenantList tid with
  | none => none
  | some t =>
    if 0 ≤ amount then
      some { b with
        tenantList := assocSet b.tenantList tid
          { t with ledgerSum := t.ledgerSum + amount, available := t.available + amount }
        totalDeposits := b.totalDeposits + amount }
    else none

/-- `WIR-42`'s correction pair: one amount leaves one tenant's ledger and enters another's. -/
def bookAttribute (b : Books) (src dst : TenantId) (amount : Int) : Option Books :=
  match assocGet b.tenantList src, assocGet b.tenantList dst with
  | some tSrc, some tDst =>
    if src ≠ dst ∧ 0 ≤ amount ∧ amount ≤ tSrc.available then
      some { b with
        tenantList := assocSet
          (assocSet b.tenantList src
            { tSrc with ledgerSum := tSrc.ledgerSum - amount
                        available := tSrc.available - amount })
          dst
          { tDst with ledgerSum := tDst.ledgerSum + amount
                      available := tDst.available + amount } }
    else none
  | _, _ => none

def bookSnapshot (b : Books) (tid : TenantId) : Option Books :=
  match assocGet b.tenantList tid with
  | none => none
  | some t =>
    some { b with
      tenantList := assocSet b.tenantList tid { t with snapshotAvailable := t.available } }

/-- `LDG-9`: "The spending authority check is `available ≥ required_commitment`". -/
@[req "LDG-9"]
def bookOpen (g : Guards) (b : Books) (tid : TenantId) (m : MachineId)
    (order : OperationId) (acc : AccountId) (purpose : CommitmentPurpose) (amount : Int) :
    Option Books :=
  match assocGet b.tenantList tid with
  | none => none
  | some t =>
    match t.commitments m with
    | some _ => none
    | none =>
      if 0 ≤ amount ∧ amount ≤ (if g.serializedAuth then t.available else t.snapshotAvailable) then
        some { b with
          tenantList := assocSet b.tenantList tid
            { t with
              available := t.available - amount
              commitmentList := assocSet t.commitmentList m
                { account := acc, order := order, purpose := purpose, reserved := amount } } }
      else none

/-- `LDG-62`: an extension adds to the open commitment from the live balance. It buys something: an
extension by nothing would move the date for free. -/
@[req "LDG-62"]
def bookExtend (b : Books) (tid : TenantId) (m : MachineId) (amount : Int) : Option Books :=
  match assocGet b.tenantList tid with
  | none => none
  | some t =>
    match t.commitments m with
    | none => none
    | some c =>
      if 0 < amount ∧ amount ≤ t.available then
        some { b with
          tenantList := assocSet b.tenantList tid
            { t with
              available := t.available - amount
              commitmentList := assocSet t.commitmentList m
                { c with reserved := c.reserved + amount } } }
      else none

/-- `LDG-32`: the remaining amount goes back in full. When that may happen is `releasable`'s. -/
@[req "LDG-32"]
def bookRelease (b : Books) (tid : TenantId) (m : MachineId) : Option Books :=
  match assocGet b.tenantList tid with
  | none => none
  | some t =>
    match t.commitments m with
    | none => none
    | some c =>
      some { b with
        tenantList := assocSet b.tenantList tid
          { t with
            available := t.available + c.reserved
            commitmentList := assocErase t.commitmentList m } }

/-- `LDG-39`: whether this commitment pays for this obligation. It has to be on the account that was
charged and opened for the order the obligation arose under. Provider time is the one obligation a
wind-down or an extension's commitment also pays for: neither ever pays a fee of the machine's
create. Without the guard only the purpose is compared, and a replacement create's commitment
passes. -/
@[req "LDG-39"]
def Commitment.pays (g : Guards) (c : Commitment) (o : Obligation) : Bool :=
  if g.debitsBoundToOrder then
    decide (c.account = o.resource.1) &&
      (decide (c.order = o.order) || (decide (o.kind = .usage) && decide (c.purpose ≠ .create)))
  else o.kind.drawsOn c.purpose

/-- A debit with no commitment it may draw on. `LDG-39` says "the fee is an operator deficiency
(`LDG-66`, cause `unrecoverable_setup_fee`) and the customer is not charged"; without the guard it
is taken from the tenant's available balance. -/
@[req "LDG-39"]
def bookUnpaired (g : Guards) (b : Books) (t : TenantState) (o : Obligation) (computed : Int) :
    Books :=
  let customer := if g.releasedDebitIsOperators then 0 else computed
  { b with
    tenantList := assocSet b.tenantList o.tenant
      { t with ledgerSum := t.ledgerSum - customer, available := t.available - customer }
    postings := ⟨o, computed, customer, false⟩ :: b.postings }

/-- Every machine-attributable debit, usage and fees alike, through `Provisiond.Ledger.clamp`:
the ledger entry and the commitment fall together, and the rest is the operator's (`LDG-31`). -/
@[req "LDG-31"]
def bookDebit (g : Guards) (b : Books) (o : Obligation) (computed : Int) : Option Books :=
  match assocGet b.tenantList o.tenant with
  | none => none
  | some t =>
    match t.commitments o.machine with
    | none => some (bookUnpaired g b t o computed)
    | some c =>
      if c.pays g o then
        let customer :=
          if g.clampAtCommitment then (Ledger.clamp c.reserved computed).1 else computed
        some { b with
          tenantList := assocSet b.tenantList o.tenant
            { t with
              ledgerSum := t.ledgerSum - customer
              commitmentList := assocSet t.commitmentList o.machine
                { c with reserved := c.reserved - customer } }
          postings := ⟨o, computed, customer, true⟩ :: b.postings }
      else some (bookUnpaired g b t o computed)

/-- A create's fees settle together, each as its own posting under the create's own order
(`LDG-39`, `LDG-67`). -/
@[req "LDG-67"]
def bookCreateFees (g : Guards) (b : Books) (r : ParkedCreate) : Option Books :=
  (bookDebit g b (r.owes .setupFee) r.setupFee).bind
    (fun b' => bookDebit g b' (r.owes .firstUnit) r.firstUnit)

/-- `LDG-39` for a machine that landed and is gone: "the fee is an **operator deficiency**" "and the
customer is not charged". -/
@[req "LDG-39"]
def bookAbsorbed (b : Books) (r : ParkedCreate) : Books :=
  { b with postings := ⟨r.owes .firstUnit, r.firstUnit, 0, false⟩ ::
      ⟨r.owes .setupFee, r.setupFee, 0, false⟩ :: b.postings }

/-- `LDG-32` on a create resolved absent: its own commitment, where it is still open, closes and
goes back in full. One that `OPS-33` already released, or a replacement's under the same machine id,
is left alone. -/
@[req "LDG-32"]
def bookReleaseOwn (b : Books) (r : ParkedCreate) : Books :=
  match b.commitment r.tenant r.machine with
  | none => b
  | some c =>
    if c.order = r.order ∧ c.purpose = .create then (bookRelease b r.tenant r.machine).getD b else b

/-- A command that touches the books and nothing else. -/
def onBooks (s : SystemState) (b : Option Books) : Option Effect :=
  b.map (fun b' => { env := s.env, db := { s.db with books := b' } })

/-- An operation id is spent on the commitment opened with it, and stays spent whatever becomes of
the store. A create's commitment is for a machine that does not exist yet; one for a machine that
does is an extension's (`cmdOpenRunway`). -/
@[req "LDG-39"]
def cmdOpen (g : Guards) (s : SystemState) (tid : TenantId) (m : MachineId) (order : OperationId)
    (acc : AccountId) (purpose : CommitmentPurpose) (amount : Int) : Option Effect :=
  if order ∈ s.env.issued ∨ purpose = .extension ∨
      (purpose = .create ∧ s.db.machines m ≠ none) then none
  else (bookOpen g s.db.books tid m order acc purpose amount).map (fun b =>
    { env := { s.env with issued := order :: s.env.issued }
      db := { s.db with books := b, orders := (order, ⟨tid, m, acc, purpose⟩) :: s.db.orders } })

/-- What an extension needs of the machine row, all in its own transaction: it is this tenant's, it
is present, "`machines.destroy_committed IS NULL`", and its currency has a rate (`LDG-40`: "With no
rate for the machine's currency an extension halts"). -/
@[req "LDG-62"]
def extendable (s : SystemState) (tid : TenantId) (mr : MachineRecord) : Prop :=
  mr.tenant = tid ∧ mr.gone = false ∧ mr.fencedBy = none ∧ mr.currency ∈ s.env.rated

instance (s : SystemState) (tid : TenantId) (mr : MachineRecord) : Decidable (extendable s tid mr) := by
  unfold extendable; infer_instance

/-- `LDG-62`'s extension of the commitment that funds the machine. The date is derived again in the
same commit. -/
@[req "LDG-62"]
def cmdExtend (s : SystemState) (tid : TenantId) (m : MachineId) (amount : Int) : Option Effect :=
  match s.db.machines m with
  | none => none
  | some mr =>
    if extendable s tid mr ∧ (s.db.books.commitment tid m).any (fun c => decide (c.Funds mr)) = true then
      (bookExtend s.db.books tid m amount).map (fun b =>
        { env := s.env
          db := { s.db with
            books := b
            machineList := assocSet s.db.machineList m (mr.rederived s.env.now b m) } })
    else none

/-- `LDG-62`: an extension "opens one where the machine has none", which is `OPS-36`'s way for a
late attach to survive. The commitment is the extension's own, under an operation id of its own, so
no obligation of the earlier order can reach it (`LDG-39`). -/
@[req "LDG-62"]
def cmdOpenRunway (g : Guards) (s : SystemState) (tid : TenantId) (m : MachineId)
    (order : OperationId) (amount : Int) : Option Effect :=
  match s.db.machines m with
  | none => none
  | some mr =>
    if extendable s tid mr ∧ order ∉ s.env.issued ∧ 0 < amount then
      (bookOpen g s.db.books tid m order mr.key.1 .extension amount).map (fun b =>
        { env := { s.env with issued := order :: s.env.issued }
          db := { s.db with
            books := b
            orders := (order, ⟨tid, m, mr.key.1, .extension⟩) :: s.db.orders
            machineList := assocSet s.db.machineList m (mr.rederived s.env.now b m) } })
    else none

/-- When a commitment may close (`LDG-32`, `OPS-33`). A create that may have been sent holds it
until the negative window has elapsed since the request. A machine it funds holds it until the
machine is recorded gone and its attachments released. -/
@[req "LDG-32"]
def releasable (s : SystemState) (tid : TenantId) (m : MachineId) (c : Commitment) : Prop :=
  (∀ r ∈ s.db.unresolved, r.order = c.order → r.sentAt + s.env.negativeWindowSecs ≤ s.env.now) ∧
  (∀ mr ∈ s.db.machines m, mr.tenant = tid → c.Funds mr →
    mr.gone = true ∧ mr.unreleasedAttachments = 0)

instance (s : SystemState) (tid : TenantId) (m : MachineId) (c : Commitment) :
    Decidable (releasable s tid m c) := by
  unfold releasable; infer_instance

/-- `LDG-32`'s close, and `OPS-33`'s early one while the order is still unresolved. -/
@[req "LDG-32"]
def cmdRelease (s : SystemState) (tid : TenantId) (m : MachineId) : Option Effect :=
  match s.db.books.commitment tid m with
  | none => none
  | some c => if releasable s tid m c then onBooks s (bookRelease s.db.books tid m) else none

/-- An operation fee the provider charges on a settled machine, posted under the operation it arose
from: the machine's own order, or a wind-down operation on it. The provider's charge stands whether
or not the posting lasts. -/
@[req "LDG-39"]
def cmdFee (g : Guards) (s : SystemState) (acked : Bool) (order : OperationId) (amount : Nat) :
    Option Effect :=
  match assocGet s.db.orders order with
  | none => none
  | some o =>
    match s.db.machines o.machine with
    | none => none
    | some mr =>
      if 0 < amount ∧ o.tenant = mr.tenant ∧ (order = mr.order ∨ o.purpose = .windDown) then
        (bookDebit g s.db.books ⟨o.tenant, o.machine, order, mr.key, .operationFee⟩ amount).map
          (fun b => { env := s.env.setRes mr.key ((s.env.res mr.key).charge amount acked)
                      db := { s.db with books := b } })
      else none

/-- One increment through `LDG-38`'s recurrence, while the machine's currency has a rate to post it
at. Metering runs whatever the commitment holds; the clamp decides who pays. It writes no runway
date: `05-persistence.md` names that column's writers and the meter is not one. -/
@[req "LDG-38"]
def cmdMeter (g : Guards) (s : SystemState) (acked : Bool) (m : MachineId) (dt : Nat) :
    Option Effect :=
  match s.db.machines m with
  | none => none
  | some mr =>
    if dt ≤ (s.env.res mr.key).billedSecs - mr.meteredSecs ∧ mr.currency ∈ s.env.rated then
      match bookDebit g s.db.books (mr.usage m)
          (Meter.postedDebit (mr.providerRate * (dt : Rat)) mr.roundingCredit) with
      | none => none
      | some b =>
        some {
          env := if acked then s.env.setRes mr.key ((s.env.res mr.key).consume dt) else s.env
          db := { s.db with
            books := b
            machineList := assocSet s.db.machineList m
              { mr with
                meteredSecs := mr.meteredSecs + dt
                roundingCredit :=
                  Meter.nextCredit (mr.providerRate * (dt : Rat)) mr.roundingCredit } } }
    else none

/-- Replace one machine row and nothing else. -/
def onRow (s : SystemState) (m : MachineId) (f : MachineRecord → Option MachineRecord) :
    Option Effect :=
  match s.db.machines m with
  | none => none
  | some mr =>
    (f mr).map (fun mr' =>
      { env := s.env, db := { s.db with machineList := assocSet s.db.machineList m mr' } })

/-- `PRV-13e`'s re-derivation: the date alone is written, in either direction, and never the
commitment. It halts while the currency has no rate (`LDG-40`). -/
@[req "PRV-13e"]
def cmdRederive (s : SystemState) (m : MachineId) : Option Effect :=
  onRow s m (fun mr =>
    if mr.currency ∈ s.env.rated then some (mr.rederived s.env.now s.db.books m) else none)

/-! ### Provider orders -/

/-- Whether the engine may send this account a request. The process's own stop is read by
credential, so it covers every account configured with it; so is the rule before the provider's
first acceptance, "at most one request outstanding on it". The recorded status is read by account.
`PRV-41` says it "MUST send none on the account while it reads `credentials_rejected`". Every
request in this module passes here. -/
@[req "PRV-41"]
def mayDispatch (g : Guards) (s : SystemState) (acc : AccountId) : Bool :=
  (match s.env.credentialOf acc with
   | none => false
   | some cred =>
     (!g.stopSharedCredential || !s.env.stoppedCredentials.contains cred) &&
     (!g.serializeUnprovenCredential || s.env.accepted.contains cred ||
       !s.env.outstandingOn cred)) &&
  (match s.db.status acc with
   | .healthy => true
   | .authHalted => !g.haltDispatchOnAuthFailure
   | .unreachable | .terminated => false)

def noRowFor (db : Db) (key : ResourceKey) : Bool :=
  db.machineList.all (fun p => decide (p.2.key ≠ key))

/-- No unresolved create is waiting for this resource. -/
def noneAwaits (db : Db) (key : ResourceKey) : Bool :=
  db.unresolved.all (fun r => decide (r.key ≠ key))

/-- The row a settled create leaves. Its rate and its first billed instant are the provider's, and
its date is derived in the same commit from the books the fees left. -/
def freshRow (now : Nat) (b : Books) (r : ParkedCreate) (res : Resource) (credit : Rat)
    (attachments : Nat) : MachineRecord :=
  MachineRecord.rederived
    { tenant := r.tenant, key := r.key, order := r.order, billableFrom := res.startedAt
      currency := r.currency, providerRate := res.rate, meteredSecs := 0, roundingCredit := credit
      gone := false, runwayUntil := 0, fencedBy := none, unreleasedAttachments := attachments }
    now b r.machine

/-- What every create needs before it is sent: an open create commitment for the machine on that
account, whose order has not been sent before, a rate for its currency (`LDG-40`: a create "MUST
halt" without one) and a resource nothing else stands for. An account the provider has ended takes
no order, whatever the store says of it. -/
def createReady (g : Guards) (s : SystemState) (m : MachineId) (key : ResourceKey) (cur : CurrencyId)
    (rate : Rat) (c : Commitment) : Prop :=
  0 < rate ∧ mayDispatch g s key.1 = true ∧ (s.env.res key).status = .absent ∧
    s.db.machines m = none ∧ noRowFor s.db key = true ∧ noneAwaits s.db key = true ∧
    c.account = key.1 ∧ c.purpose = .create ∧ c.order ∉ s.db.dispatched ∧ cur ∈ s.env.rated

instance (g : Guards) (s : SystemState) (m : MachineId) (key : ResourceKey) (cur : CurrencyId)
    (rate : Rat) (c : Commitment) : Decidable (createReady g s m key cur rate c) := by
  unfold createReady; infer_instance

/-- An order that settles: the provider starts billing, and the row and the fee debits land in the
same commit. The one step stands for the acknowledged commit that records the order, the order, and
its settlement, so with the guard its commit is acknowledged; an order whose settlement is lost is
`cmdAmbiguous` followed by an unacknowledged `cmdObserved`. The provider's answer is an acceptance
of the credential. -/
@[req "OPS-43"]
def cmdProvision (g : Guards) (s : SystemState) (acked : Bool) (tid : TenantId) (m : MachineId)
    (key : ResourceKey) (cur : CurrencyId) (rate credit : Rat)
    (attachments setupFee firstUnit : Nat) : Option Effect :=
  match s.db.books.commitment tid m with
  | none => none
  | some c =>
    if createReady g s m key cur rate c ∧ (0 ≤ credit ∧ credit < 1) ∧ key.1 ∉ s.env.terminated ∧
        (g.createAwaitsRecordAck = true → acked = true) then
      let r : ParkedCreate := ⟨c.order, tid, m, key, cur, s.env.now, setupFee, firstUnit⟩
      let res := Resource.start c.order rate s.env.now r.fees acked
      (bookCreateFees g s.db.books r).map (fun b =>
        { env := (s.env.setRes key res).accept key.1
          db := { s.db with
            books := b
            machineList := assocSet s.db.machineList m
              (freshRow s.env.now b r res credit attachments)
            dispatched := c.order :: s.db.dispatched }
          dispatched := [key.1] })
    else none

/-- An order whose reply was lost. "Step 9 MUST begin only after step 8's transaction is
acknowledged", so with the guard the commit that records it is acknowledged. `landed` is the
provider's fact, which the store does not see; the record is the same either way, and it parks the
fees the order would carry. No customer is debited until the create resolves, and a lost reply
accepts no credential. -/
@[req "OPS-27"]
def cmdAmbiguous (g : Guards) (s : SystemState) (acked : Bool) (tid : TenantId) (m : MachineId)
    (key : ResourceKey) (cur : CurrencyId) (rate : Rat) (setupFee firstUnit : Nat) (landed : Bool) :
    Option Effect :=
  match s.db.books.commitment tid m with
  | none => none
  | some c =>
    if createReady g s m key cur rate c ∧ (landed = true → key.1 ∉ s.env.terminated) ∧
        (g.createAwaitsRecordAck = true → acked = true) then
      let r : ParkedCreate := ⟨c.order, tid, m, key, cur, s.env.now, setupFee, firstUnit⟩
      some {
        env := if landed then
            s.env.setRes key (Resource.start c.order rate s.env.now r.fees false) else s.env
        db := { s.db with
          unresolved := if g.trackProviderOrders then r :: s.db.unresolved else s.db.unresolved
          dispatched := c.order :: s.db.dispatched }
        dispatched := [key.1] }
    else none

def parkedFor (db : Db) (order : OperationId) : Option ParkedCreate :=
  db.unresolved.find? (fun r => decide (r.order = order))

/-- `OPS-27` finds the order by its correlator, a direct read finds the machine, and `OPS-36`
attaches it. `LDG-67`'s parked obligations settle in the same commit: against the create's own
commitment where that is still open, and otherwise as the operator's. Where the create's commitment
is gone nothing here funds the machine: the same commit opens the cleanup cancellation's episode
under `cleanup`, and survival takes an extension before its fence. A machine that landed and is gone
is not attached: it resolves absent. -/
@[req "OPS-36"]
def cmdObserved (g : Guards) (s : SystemState) (acked : Bool) (order : OperationId)
    (credit : Rat) (attachments : Nat) (cleanup : EpisodeId) : Option Effect :=
  match parkedFor s.db order with
  | none => none
  | some r =>
    if s.db.machines r.machine = none ∧ (0 ≤ credit ∧ credit < 1) ∧
        (s.env.res r.key).status ≠ .absent ∧ (s.env.res r.key).order = some r.order ∧
        noRowFor s.db r.key = true ∧
        (g.observeConfirmsPresence = true → (s.env.res r.key).status = .billing) ∧
        assocGet s.db.episodeList cleanup = none then
      (bookCreateFees g s.db.books r).map (fun b =>
        let mr := freshRow s.env.now b r (s.env.res r.key) credit attachments
        { env := s.env.setRes r.key ((s.env.res r.key).settle r.fees acked)
          db := { s.db with
            books := b
            machineList := assocSet s.db.machineList r.machine mr
            episodeList :=
              if (b.commitment r.tenant r.machine).any (fun c => decide (c.Funds mr)) ||
                  !g.lateAttachEnqueuesCleanup then s.db.episodeList
              else assocSet s.db.episodeList cleanup { machine := r.machine, state := .attempting }
            unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } })
    else none

/-- Settles an unresolved create once the provider is known not to bill its resource, and closes the
create's own commitment with it (`LDG-32`). Two findings reach it. The order landed and the machine
is gone, read directly past the visibility window: its fees are the operator's. Or nothing landed,
and the search has come back empty until the negative window elapsed. Either way the order leaves
the unresolved list and its id stays in `dispatched`, so it never attaches or debits anything again.
-/
@[req "OPS-27"]
def cmdAbsent (s : SystemState) (acked : Bool) (order : OperationId) : Option Effect :=
  match parkedFor s.db order with
  | none => none
  | some r =>
    let rest := s.db.unresolved.filter (fun x => decide (x ≠ r))
    if (s.env.res r.key).status = .billing ∨
        (s.db.machines r.machine).any (fun mr => decide (mr.order = r.order)) = true then none
    else if (s.env.res r.key).status = .stopped ∧ (s.env.res r.key).order = some r.order then
      if r.sentAt + s.env.visibilitySecs ≤ s.env.now then
        some { env := s.env.setRes r.key ((s.env.res r.key).settle r.fees acked)
               db := { s.db with
                 books := bookAbsorbed (bookReleaseOwn s.db.books r) r, unresolved := rest } }
      else none
    else if r.sentAt + s.env.negativeWindowSecs ≤ s.env.now then
      some { env := s.env
             db := { s.db with books := bookReleaseOwn s.db.books r, unresolved := rest } }
    else none

/-- A pass's report closes once the provider no longer bills the resource. -/
def cmdDismiss (s : SystemState) (key : ResourceKey) : Option Effect :=
  if (s.env.res key).status ≠ .billing then
    some { env := s.env, db := { s.db with
      reports := s.db.reports.filter (fun k => decide (k ≠ key)) } }
  else none

/-! ### Cancellation episodes -/

/-- `STO-54`: the exhaustion sweep is frozen while an incident is open and its grace has not
ended. -/
@[req "STO-54"]
def sweepFrozen (s : SystemState) : Bool :=
  match s.db.incident with
  | none => false
  | some inc =>
    inc.closedAt.isNone &&
      (match inc.graceEndsAt with
       | none => true
       | some t => decide (s.env.now < t))

/-- The sweep opens an episode on a present machine whose stored date has passed and that has none
open (`OPS-48`). It routes nothing priced in a currency with no rate (`LDG-16`). It is a store write
and needs no dispatch. -/
@[req "OPS-48"]
def cmdSweep (g : Guards) (s : SystemState) (m : MachineId) (eid : EpisodeId) : Option Effect :=
  match s.db.machines m, assocGet s.db.episodeList eid with
  | some mr, none =>
    if mr.gone = false ∧ datePassed g s.env.now s.db.books m mr = true ∧
        mr.currency ∈ s.env.rated ∧ openEpisodeOn s.db m = false ∧ sweepFrozen s = false then
      some { env := s.env, db := { s.db with
        episodeList := assocSet s.db.episodeList eid { machine := m, state := .attempting } } }
    else none
  | _, _ => none

/-- One re-derivation interval of rate-present time has accumulated in this currency since step (3).
An outage pauses the measure (`OPS-41`). -/
@[req "OPS-41"]
def RateGraceSpent (s : SystemState) (inc : RecoveryIncident) (cur : CurrencyId) : Prop :=
  rateTimeOf inc.rateBaseline cur + s.env.rederivationSecs ≤ rateTimeOf s.env.rateTime cur

instance (s : SystemState) (inc : RecoveryIncident) (cur : CurrencyId) :
    Decidable (RateGraceSpent s inc cur) := by
  unfold RateGraceSpent; infer_instance

/-- `OPS-41`'s paused check: with an incident open, the machine's currency has no grace left. -/
@[req "OPS-41"]
def pausedGraceOver (s : SystemState) (cur : CurrencyId) : Bool :=
  match s.db.incident with
  | none => true
  | some inc => inc.closedAt.isSome || decide (RateGraceSpent s inc cur)

/-- `OPS-41`'s decision, in the one transaction that writes `OPS-42`'s fence. The claim defers while
the restore's grace has not ended, and while the currency has no rate. The date is then derived
again from now. Strictly in the future, it aborts: the date is written, the fence cleared and the
episode closed as `funded`. Otherwise the row is fenced, unless the currency's paused grace is
unspent, where the worker "writes no new fence". Nothing is sent to the provider here. A fence
another episode holds refuses it. -/
@[req "OPS-41"]
def cmdDecide (g : Guards) (s : SystemState) (eid : EpisodeId) : Option Effect :=
  match assocGet s.db.episodeList eid with
  | none => none
  | some ep =>
    match s.db.machines ep.machine with
    | none => none
    | some mr =>
      if ep.state = .attempting ∧ mr.gone = false ∧ (mr.fencedBy = none ∨ mr.fencedBy = some eid) ∧
          sweepFrozen s = false ∧ mr.currency ∈ s.env.rated then
        if s.env.now < workerDate g s.env.now s.db.books ep.machine mr then
          some { env := s.env, db := { s.db with
            episodeList := assocSet s.db.episodeList eid { ep with state := .closed .funded }
            machineList := assocSet s.db.machineList ep.machine
              { mr with
                runwayUntil := workerDate g s.env.now s.db.books ep.machine mr
                fencedBy := none } } }
        else if g.cancelWaitsForRateTime = true → pausedGraceOver s mr.currency = true then
          some { env := s.env, db := { s.db with
            machineList := assocSet s.db.machineList ep.machine
              { mr with fencedBy := some eid } } }
        else none
      else none

/-- This store holds the machine fenced under this open episode. -/
@[req "OPS-42"]
def fencedUnder (db : Db) (eid : EpisodeId) (m : MachineId) : Bool :=
  (match assocGet db.episodeList eid with
   | none => false
   | some ep => decide (ep.machine = m) && ep.state.isOpen) &&
  (match db.machines m with
   | none => false
   | some mr => decide (mr.fencedBy = some eid))

/-- The fence is durable as far as the worker can know: a commit whose store holds it was
acknowledged. That is the fence's own commit, a repeat of it after a lost reply, or a later one,
which the standby cannot hold without holding the fence. `05-persistence.md`: "PostgreSQL
acknowledges these commits only once the designated standby has flushed them to durable storage". -/
@[req "STO-7"]
def fenceAcknowledged (s : SystemState) (eid : EpisodeId) (m : MachineId) : Bool :=
  s.acks.any (fun ack => ack.received && fencedUnder (snapAt s.base s.wal (ack.index + 1)) eid m)

/-- The attempt's provider call, after its fence. It is no store write. The restore's grace is read
again: after a failover the attempt is claimed again, under the incident that opened. The request is
outstanding until it is answered. -/
@[req "OPS-42"]
def stepCancel (g : Guards) (s : SystemState) (eid : EpisodeId) : Option SystemState :=
  match assocGet s.db.episodeList eid with
  | none => none
  | some ep =>
    match s.db.machines ep.machine with
    | none => none
    | some mr =>
      if s.running = true ∧ ep.state = .attempting ∧ mr.gone = false ∧ mr.fencedBy = some eid ∧
          sweepFrozen s = false ∧
          (g.cancelWaitsForRateTime = true → pausedGraceOver s mr.currency = true) ∧
          (g.dispatchAwaitsFenceAck = true → fenceAcknowledged s eid ep.machine = true) ∧
          mayDispatch g s mr.key.1 = true then
        some { s with
          env := { s.env with
            pending := mr.key.1 :: s.env.pending
            cancelsSent := (eid, ep.machine) :: s.env.cancelsSent }
          lastDispatches := [mr.key.1] }
      else none

/-- The events that say the resource is gone. They are one close with the gone-write (`OPS-48`),
so `recordGone` carries them. -/
def saysGone : Tables.Event → Bool
  | .settled .gone | .resolved .applied false | .goneWrite => true
  | _ => false

/-- Every other row of `OPS-48`, taken from `Provisiond.Tables.episodeStep`: `abandoned` and `kept`
closes included, on a resource that may still be billing. An event the state has no row for is
refused, and so is `OPS-41`'s no-mutation settlement, which only `cmdDecide` reaches. A close clears
the fence its own episode holds, and a keep writes the re-derived date (`API-68`), where there is a
rate to derive it at. -/
@[req "OPS-48"]
def cmdEpisode (s : SystemState) (eid : EpisodeId) (ev : Tables.Event) : Option Effect :=
  match assocGet s.db.episodeList eid with
  | none => none
  | some ep =>
    match s.db.machines ep.machine with
    | none => none
    | some mr =>
      let next := Tables.episodeStep Tables.currentRows ep.state ev
      if saysGone ev = false ∧ next.1 ≠ ep.state ∧ ev ≠ .settled .noMutation then
        some { env := s.env, db := { s.db with
          episodeList := assocSet s.db.episodeList eid { ep with state := next.1 }
          machineList := assocSet s.db.machineList ep.machine
            { mr with
              runwayUntil :=
                if ev = .keep ∧ mr.currency ∈ s.env.rated then
                  mr.deriveRunway s.env.now (s.db.books.usable ep.machine mr)
                else mr.runwayUntil
              fencedBy := if next.2 = true ∧ mr.fencedBy = some eid then none else mr.fencedBy } } }
      else none

/-- The evidenced gone-write: the provider has stopped the resource. It clears the fence and closes
the machine's open episodes in the same commit. -/
def cmdGone (s : SystemState) (m : MachineId) : Option Effect :=
  match s.db.machines m with
  | none => none
  | some mr =>
    if (s.env.res mr.key).status = .stopped then
      some { env := s.env, db := { s.db with
        machineList := assocSet s.db.machineList m { mr with gone := true, fencedBy := none }
        episodeList := s.db.episodeList.map (fun p => (p.1,
          if p.2.machine = m then
            { p.2 with state := (Tables.episodeStep Tables.currentRows p.2.state .goneWrite).1 }
          else p.2)) } }
    else none

/-! ### Accounts and credentials -/

def setStatus (db : Db) (acc : AccountId) (st : AccountState) : Db :=
  { db with statusList := (acc, st) :: db.statusList }

/-- `SEC-46`'s `terminated` is the one status that establishes billing stopped, so recording it
comes with the provider having ended everything on the account. The gone-writes and releases
`API-63` puts in the same transaction are separate commands here, which only adds states in
between. -/
@[req "SEC-46"]
def cmdTerminated (s : SystemState) (acc : AccountId) : Option Effect :=
  if (s.env.credentialOf acc).isSome ∧ s.db.status acc ≠ .terminated then
    some {
      env := { s.env with
        terminated := acc :: s.env.terminated
        resources := s.env.resources.map (fun p => (p.1,
          if p.1.1 = acc ∧ p.2.status = .billing then { p.2 with status := .stopped } else p.2)) }
      db := setStatus s.db acc .terminated }
  else none

/-- The accounts one refusal records: every one configured with the credential, `terminated` rows
untouched. Without the guard, the refused account alone. -/
@[req "PRV-41"]
def refusedAccounts (g : Guards) (s : SystemState) (acc : AccountId) (cred : CredentialId) :
    List (AccountId × AccountState) :=
  if g.stopSharedCredential then
    (s.env.credentials.filter (fun p =>
      decide (p.2 = cred) && decide (s.db.status p.1 ≠ .terminated))).map (fun p => (p.1, .authHalted))
  else if s.db.status acc ≠ .terminated then [(acc, .authHalted)] else []

/-- The provider refuses a credential, in reply to a request the process sent on it. The process stops
using it at once, and one commit records the accounts it covers. -/
@[req "PRV-41"]
def cmdRefusal (g : Guards) (s : SystemState) (acc : AccountId) : Option Effect :=
  match s.env.credentialOf acc with
  | none => none
  | some cred =>
    if acc ∈ s.env.pending then
      some {
        env := { s.env with
          pending := s.env.pending.erase acc
          stoppedCredentials := cred :: s.env.stoppedCredentials }
        db := { s.db with statusList := refusedAccounts g s acc cred ++ s.db.statusList } }
    else none

/-- The operator replaces the credential, restarts the engine and records the account `healthy`.
Accounts still configured with the refused one keep their recorded stop. The new process has seen no
credential accepted. -/
def cmdReplace (s : SystemState) (acc : AccountId) (cred : CredentialId) : Option Effect :=
  if s.db.status acc = .authHalted ∧ (s.env.credentialOf acc).isSome ∧
      cred ∉ s.env.stoppedCredentials ∧ s.env.credentialOf acc ≠ some cred then
    some {
      env := { s.env with
        credentials := assocSet s.env.credentials acc cred, stoppedCredentials := []
        accepted := [], pending := [] }
      db := setStatus s.db acc .healthy }
  else none

def cmdStatus (s : SystemState) (acc : AccountId) (was now : AccountState) : Option Effect :=
  if s.db.status acc = was then some { env := s.env, db := setStatus s.db acc now } else none

/-! ### The recovery incident -/

/-- A command on the open incident. -/
def onIncident (s : SystemState) (f : RecoveryIncident → Option RecoveryIncident) :
    Option Effect :=
  match s.db.incident with
  | none => none
  | some inc =>
    if inc.closedAt = none then
      (f inc).map (fun inc' => { env := s.env, db := { s.db with incident := some inc' } })
    else none

/-- `STO-54`'s three steps in order. Step (2) parks every running parent for the operator; step (3)
writes the grace end once, with the rate clocks it is measured from. -/
@[req "STO-54"]
def cmdMarkStep (s : SystemState) : Option Effect :=
  match s.db.incident with
  | none => none
  | some inc =>
    if inc.closedAt = none ∧ inc.stepsCompleted < 3 then
      let marked := { inc with stepsCompleted := inc.stepsCompleted + 1 }
      if inc.stepsCompleted = 1 then
        some { env := s.env, db := { s.db with
          incident := some marked
          runningParents := []
          waitingParents := s.db.runningParents ++ s.db.waitingParents } }
      else if inc.stepsCompleted = 2 then
        some { env := s.env, db := { s.db with incident := some { marked with
          graceEndsAt := some (s.env.now + s.env.rederivationSecs)
          rateBaseline := s.env.rateTime } } }
      else some { env := s.env, db := { s.db with incident := some marked } }
    else none

/-- Resources the provider bills on this account that no row, create or report names. -/
def unrecordedOn (s : SystemState) (acc : AccountId) : List ResourceKey :=
  (s.env.resources.filter (fun p => decide (p.1.1 = acc) && noRowFor s.db p.1)).map (·.1)

/-- One complete pass over one account. The first records no absence; the second must follow it by
the visibility window, and it reports what it finds unrecorded (`STO-54`, `OPS-32`). A complete pass
was answered, so its credential was accepted. -/
@[req "STO-54"]
def cmdPass (g : Guards) (s : SystemState) (acc : AccountId) : Option Effect :=
  match s.db.incident with
  | none => none
  | some inc =>
    if inc.closedAt = none ∧ mayDispatch g s acc = true then
      match assocGet inc.firstPass acc with
      | none =>
        some { env := s.env.accept acc
               db := { s.db with
                 incident := some { inc with firstPass := (acc, s.env.now) :: inc.firstPass } }
               dispatched := [acc] }
      | some t =>
        if t + s.env.visibilitySecs ≤ s.env.now then
          some { env := s.env.accept acc
                 db := { s.db with
                   incident := some { inc with secondPass := acc :: inc.secondPass }
                   reports := unrecordedOn s acc ++ s.db.reports }
                 dispatched := [acc] }
        else none
    else none

/-- The commit an attestation names is in the restored history, before establishment, and its store
records the account `terminated`. -/
@[req "STO-56"]
def Attestation.Qualifies (s : SystemState) (inc : RecoveryIncident) (att : Attestation) : Prop :=
  ∃ i, i < inc.establishedAt ∧ ∃ db, s.wal[i]? = some (att.evidence, db) ∧
    db.status att.account = .terminated

def Attestation.qualifies (s : SystemState) (inc : RecoveryIncident) (att : Attestation) : Bool :=
  (List.range inc.establishedAt).any (fun i =>
    match s.wal[i]? with
    | none => false
    | some p => decide (p.1 = att.evidence) && decide (p.2.status att.account = .terminated))

/-- What establishes that an account's termination was already recorded: the establishment's own
read where there is one, and otherwise a qualifying attestation. An attestation "cannot supplement
an establishment snapshot that exists". -/
@[req "STO-56"]
def TerminationEvidence (s : SystemState) (inc : RecoveryIncident) (acc : AccountId) : Prop :=
  match inc.terminatedAtEstablishment with
  | some accs => acc ∈ accs
  | none => ∃ att ∈ inc.attestations, att.account = acc ∧ att.Qualifies s inc

def terminationEvidence (s : SystemState) (inc : RecoveryIncident) (acc : AccountId) : Bool :=
  match inc.terminatedAtEstablishment with
  | some accs => accs.contains acc
  | none => inc.attestations.any (fun att => decide (att.account = acc) && att.qualifies s inc)

/-- `STO-56`'s outstanding work on an account: a machine not recorded gone, an attachment not
recorded released, an open commitment, or a create that may have been dispatched. A commitment is
work here and never a reason to call the machine covered. -/
@[req "STO-56"]
def OutstandingWork (db : Db) (acc : AccountId) : Prop :=
  (∃ p ∈ db.machineList, p.2.key.1 = acc ∧ (p.2.gone = false ∨ p.2.unreleasedAttachments ≠ 0)) ∨
  (∃ t ∈ db.books.tenantList, ∃ c ∈ t.2.commitmentList, c.2.account = acc) ∨
  (∃ r ∈ db.unresolved, r.key.1 = acc)

instance (db : Db) (acc : AccountId) : Decidable (OutstandingWork db acc) := by
  unfold OutstandingWork; infer_instance

/-- `STO-56`'s account-pass condition for one account. -/
def accountDischarged (g : Guards) (s : SystemState) (inc : RecoveryIncident) (acc : AccountId) :
    Bool :=
  inc.secondPass.contains acc ||
  (decide (s.db.status acc = .terminated) &&
    (!g.requireTerminatedAttestation || terminationEvidence s inc acc) &&
    !decide (OutstandingWork s.db acc))

/-- `STO-56`'s per-currency condition: enough rate-present time since step (3), or every machine
priced in the currency recorded gone or fenced. -/
@[req "STO-56"]
def CurrencyDischarged (s : SystemState) (inc : RecoveryIncident) (cur : CurrencyId) : Prop :=
  RateGraceSpent s inc cur ∨
  ∀ p ∈ s.db.machineList, p.2.currency = cur → p.2.gone = true ∨ p.2.fenced = true

instance (s : SystemState) (inc : RecoveryIncident) (cur : CurrencyId) :
    Decidable (CurrencyDischarged s inc cur) := by
  unfold CurrencyDischarged; infer_instance

/-- The operator's close, evaluated on the live store and never latched (`STO-56`). -/
@[req "STO-56"]
def cmdClose (g : Guards) (s : SystemState) (incidentId : Nat) : Option Effect :=
  onIncident s (fun inc =>
    if inc.incidentId = incidentId ∧ inc.stepsCompleted = 3 ∧
        (∃ t ∈ inc.graceEndsAt, t ≤ s.env.now) ∧
        s.db.waitingParents = [] ∧
        (if g.everyAccountDischarged then
            s.env.credentials.all (fun p => accountDischarged g s inc p.1)
          else s.env.credentials.any (fun p => accountDischarged g s inc p.1)) = true ∧
        (∀ p ∈ s.db.machineList, CurrencyDischarged s inc p.2.currency) then
      some { inc with closedAt := some s.env.now }
    else none)

/-- One command under guard configuration `g`; `none` is a refusal. -/
def applyCommand (g : Guards) (s : SystemState) (acked : Bool) : Command → Option Effect
  | .enrolTenant tid => onBooks s (bookEnrol s.db.books tid)
  | .deposit tid amount => onBooks s (bookDeposit s.db.books tid amount)
  | .attributeDeposit src dst amount => onBooks s (bookAttribute s.db.books src dst amount)
  | .takeSnapshot tid => onBooks s (bookSnapshot s.db.books tid)
  | .openCommitment tid m order acc purpose amount => cmdOpen g s tid m order acc purpose amount
  | .extendCommitment tid m amount => cmdExtend s tid m amount
  | .openRunway tid m order amount => cmdOpenRunway g s tid m order amount
  | .releaseCommitment tid m => cmdRelease s tid m
  | .postFee order amount => cmdFee g s acked order amount
  | .meterMachine m dt => cmdMeter g s acked m dt
  | .resetMeterPeriod m => onRow s m (fun mr => some { mr with roundingCredit := 0 })
  | .rederiveRunway m => cmdRederive s m
  | .provisionMachine tid m key cur rate credit att setup unit =>
      cmdProvision g s acked tid m key cur rate credit att setup unit
  | .ambiguousCreate tid m key cur rate setup unit landed =>
      cmdAmbiguous g s acked tid m key cur rate setup unit landed
  | .resolveObserved order credit att cleanup => cmdObserved g s acked order credit att cleanup
  | .resolveAbsent order => cmdAbsent s acked order
  | .dismissReport key => cmdDismiss s key
  | .sweepExhausted m eid => cmdSweep g s m eid
  | .decideCancellation eid => cmdDecide g s eid
  | .episodeEvent eid ev => cmdEpisode s eid ev
  | .recordGone m => cmdGone s m
  | .releaseAttachment m => onRow s m (fun mr =>
      if mr.unreleasedAttachments = 0 then none
      else some { mr with unreleasedAttachments := mr.unreleasedAttachments - 1 })
  | .recordUnreachable acc => cmdStatus s acc .healthy .unreachable
  | .recordHealthy acc => cmdStatus s acc .unreachable .healthy
  | .recordTerminated acc => cmdTerminated s acc
  | .authRefusal acc => cmdRefusal g s acc
  | .replaceCredential acc cred => cmdReplace s acc cred
  | .startParent op =>
      some { env := s.env, db := { s.db with runningParents := op :: s.db.runningParents } }
  | .resolveParent op =>
      some { env := s.env, db := { s.db with
        runningParents := s.db.runningParents.filter (fun o => decide (o ≠ op))
        waitingParents := s.db.waitingParents.filter (fun o => decide (o ≠ op)) } }
  | .markStep => cmdMarkStep s
  | .accountPass acc => cmdPass g s acc
  | .recordAttestation att => onIncident s (fun inc =>
      if inc.terminatedAtEstablishment = none ∧ att.qualifies s inc = true ∧
          inc.attestations.all (fun a => decide (a.account ≠ att.account)) = true then
        some { inc with attestations := att :: inc.attestations }
      else none)
  | .closeIncident id => cmdClose g s id

/-! ## Failover -/

/-- What the operator brings to an establishment: the retained incident id, the predecessor it
supersedes and the restore instant, which a first attempt takes from its own transaction and a retry
repeats. `keepsSnapshot := false` is a record from before the terminated set was retained. -/
structure Establishment where
  incidentId     : Nat
  predecessor    : Option Nat
  restoreInstant : Nat
  keepsSnapshot  : Bool := true
  deriving DecidableEq, Repr

/-- The promoted replica holds a true prefix of the history, and, under the guard, everything the
component was told is durable. Both are `Provisiond.WalHistory`'s premises; no loss figure and no
outage length appears. -/
@[req "STO-7"]
def PromotionPremise (g : Guards) (s : SystemState) (replica : WalHistory.Replica) : Prop :=
  WalHistory.DurablePrefix s.history replica ∧
  (g.syncCommitFailover = true → ∀ ack ∈ s.acks,
    WalHistory.Acknowledged ack → WalHistory.SynchronousCommit s.history replica ack)

instance (g : Guards) (s : SystemState) (replica : WalHistory.Replica) :
    Decidable (PromotionPremise g s replica) := by
  unfold PromotionPremise; infer_instance

/-- The incident the promoted store still has open, if any. -/
def openIncident (db : Db) : Option RecoveryIncident :=
  db.incident.filter (fun inc => inc.closedAt.isNone)

/-- The establishing transaction's store: a fresh record on the promoted one, any open predecessor
closed by supersession and retained (`STO-56`). -/
@[req "STO-56"]
def establish (e : Env) (promoted : Db) (at_ : Nat) (req : Establishment) : Db :=
  { promoted with
    incident := some {
      incidentId := req.incidentId
      supersedes := req.predecessor
      restoreInstant := req.restoreInstant
      establishedAt := at_
      stepsCompleted := 0
      graceEndsAt := none
      rateBaseline := []
      firstPass := []
      secondPass := []
      terminatedAtEstablishment :=
        if req.keepsSnapshot then
          some ((e.credentials.map (·.1)).filter
            (fun acc => decide (promoted.status acc = .terminated)))
        else none
      attestations := []
      closedAt := none }
    pastIncidents :=
      match promoted.incident with
      | none => promoted.pastIncidents
      | some old =>
        { old with closedAt := some (old.closedAt.getD e.now) } :: promoted.pastIncidents }

/-- The history that survives promotion of a replica. -/
def truncate (s : SystemState) (e : Env) (n : Nat) : SystemState :=
  { s with
    env := e
    wal := s.wal.take n
    acks := s.acks.filter (fun ack => decide (ack.index < n)) }

/-- The provider keeps charging through the outage and the old process is gone. No rate is observed
while the engine is down, so none is in force until one is. -/
def outageEnv (e : Env) (outageSecs : Nat) : Env :=
  { e.elapse outageSecs true [] with stoppedCredentials := [], accepted := [], pending := [] }

/-- The committed records a retry may match: the store's latest incident. `STO-56`: "A mismatch in the
committed id's restore instant or predecessor MUST be refused with both components stopped", and a
superseded record is only history. Without the guard any record the store ever held will do. -/
@[req "STO-56"]
def retryCandidates (g : Guards) (db : Db) : List RecoveryIncident :=
  if g.retryNamesLatestIncident then db.incident.toList else db.incident.toList ++ db.pastIncidents

/-- A failover, or the retry of one whose reply was lost. The latest incident's own id is a retry: it
has to bring that record's predecessor and restore instant, no history is replaced, and the record is
left as it stands. A superseded id is refused. Any other id promotes the replica's prefix and
establishes a new incident on it at this transaction's instant. Neither branch reads the outage
length. -/
@[req "STO-56"]
def stepFailover (g : Guards) (s : SystemState) (req : Establishment) (outageSecs : Nat)
    (replica : WalHistory.Replica) (acked : Bool) : Option SystemState :=
  let e := outageEnv s.env outageSecs
  match (retryCandidates g s.db).find? (fun inc => decide (inc.incidentId = req.incidentId)) with
  | some held =>
    if held.supersedes = req.predecessor ∧ held.restoreInstant = req.restoreInstant then
      if g.matchingEstablishmentIsNoOp then
        some { commit s { env := e, db := s.db } acked with running := s.running || acked }
      else
        some { commit s { env := e, db := establish e s.db s.wal.length req } acked with
          running := s.running || acked }
    else none
  | none =>
    let promoted := snapAt s.base s.wal replica.reportedEnd
    if (PromotionPremise g s replica ∧
        (openIncident promoted).map (·.incidentId) = req.predecessor) ∧
        req.restoreInstant = e.now ∧
        s.db.pastIncidents.all (fun inc => decide (inc.incidentId ≠ req.incidentId)) = true then
      some { commit (truncate s e replica.reportedEnd)
          { env := e, db := establish e promoted replica.reportedEnd req } acked with
        running := acked }
    else none

/-! ## Transitions -/

inductive Event
  /-- A command and whether its commit was acknowledged. Refused while the components are held
  stopped. -/
  | exec (cmd : Command) (acked : Bool)
  /-- Time passes with the engine running, with a rate present in the `priced` currencies. -/
  | elapse (dt : Nat) (priced : List CurrencyId)
  /-- The process sends a request on an account and waits for the reply. -/
  | request (acc : AccountId)
  /-- An outstanding request ends without a refusal: the provider answered it, or its reply was
  lost, which proves nothing about the credential. A refusal is `authRefusal`. -/
  | reply (acc : AccountId) (answered : Bool)
  /-- The cancellation worker calls the provider for a fenced machine. -/
  | dispatchCancellation (eid : EpisodeId)
  /-- The provider stops billing a resource it was billing. -/
  | providerStop (key : ResourceKey)
  /-- The engine process ends and a successor starts on the same history. -/
  | processRestart
  | crashAndFailover (req : Establishment) (outageSecs : Nat) (replica : WalHistory.Replica)
      (acked : Bool)
  deriving DecidableEq, Repr

/-- Single transition under guard configuration `g`. -/
def step? (g : Guards) (s : SystemState) : Event → Option SystemState
  | .exec cmd acked =>
    if s.running then (applyCommand g s acked cmd).map (fun eff => commit s eff acked) else none
  | .elapse dt priced => some { s with env := s.env.elapse dt false priced, lastDispatches := [] }
  | .request acc =>
    if s.running = true ∧ mayDispatch g s acc = true then
      some { s with
        env := { s.env with pending := acc :: s.env.pending }, lastDispatches := [acc] }
    else none
  | .reply acc answered =>
    if acc ∈ s.env.pending then
      let e := { s.env with pending := s.env.pending.erase acc }
      some { s with env := if answered then e.accept acc else e, lastDispatches := [] }
    else none
  | .dispatchCancellation eid => stepCancel g s eid
  | .providerStop key =>
    if (s.env.res key).status = .billing then
      some { s with
        env := s.env.setRes key { s.env.res key with status := .stopped }, lastDispatches := [] }
    else none
  | .processRestart =>
    some { s with
      env := { s.env with stoppedCredentials := [], accepted := [], pending := [] }
      lastDispatches := [] }
  | .crashAndFailover req outageSecs replica acked => stepFailover g s req outageSecs replica acked

/-- Relational view of one admissible transition. -/
def Step (g : Guards) (s : SystemState) (ev : Event) (s' : SystemState) : Prop :=
  step? g s ev = some s'

/-- Execute a finite sequence of events, stopping at the first refusal. -/
def run? (g : Guards) (s : SystemState) : List Event → Option SystemState
  | [] => some s
  | ev :: evs => (step? g s ev).bind (fun s' => run? g s' evs)

/-- Reachability from any configured start under guard configuration `g`. -/
inductive Reach (g : Guards) : SystemState → Prop
  | init (credentials : List (AccountId × CredentialId))
      (rederivationSecs visibilitySecs negativeWindowSecs : Nat) :
      Reach g (SystemState.init credentials rederivationSecs visibilitySecs negativeWindowSecs)
  | step {s s' : SystemState} {ev : Event} :
      Reach g s → Step g s ev s' → Reach g s'

theorem reach_of_run? {g : Guards} {s s' : SystemState} {evs : List Event}
    (hr : Reach g s) (hrun : run? g s evs = some s') : Reach g s' := by
  induction evs generalizing s with
  | nil =>
    simp only [run?, Option.some.injEq] at hrun
    subst hrun
    exact hr
  | cons ev evs ih =>
    simp only [run?] at hrun
    cases hst : step? g s ev with
    | none => simp [hst] at hrun
    | some sm =>
      simp [hst] at hrun
      exact ih (Reach.step hr hst) hrun

private theorem rat_natCast_eq_intCast (n : Nat) : (n : Rat) = ((n : Int) : Rat) := rfl

private theorem rat_natCast_add (a b : Nat) :
    ((a + b : Nat) : Rat) = (a : Rat) + (b : Rat) := by
  rw [rat_natCast_eq_intCast, rat_natCast_eq_intCast, rat_natCast_eq_intCast]
  have h : ((a + b : Nat) : Int) = (a : Int) + (b : Int) := Int.natCast_add a b
  rw [h]
  exact Rat.intCast_add (a : Int) (b : Int)

private theorem rat_natCast_nonneg (n : Nat) : (0 : Rat) ≤ (n : Rat) := by
  induction n with
  | zero => decide
  | succ k ih =>
    rw [rat_natCast_add]
    have h1 : ((1 : Nat) : Rat) = 1 := rfl
    rw [h1]
    grind

private theorem rat_intCast_nonneg {z : Int} (h : 0 ≤ z) : (0 : Rat) ≤ (z : Rat) := by
  have := rat_natCast_nonneg z.toNat
  rwa [rat_natCast_eq_intCast, Int.toNat_of_nonneg h] at this

private theorem rat_natCast_mono {a b : Nat} (h : a ≤ b) : (a : Rat) ≤ (b : Rat) := by
  have hd : b = a + (b - a) := by omega
  rw [hd, rat_natCast_add]
  have hnn := rat_natCast_nonneg (b - a)
  grind

private theorem rat_mul_le_mul_of_nonneg_left {r x y : Rat} (hr : 0 ≤ r) (hxy : x ≤ y) :
    r * x ≤ r * y := by
  have hdiff : 0 ≤ y - x := by grind
  have hprod : 0 ≤ r * (y - x) := Rat.mul_nonneg hr hdiff
  grind

/-! ## Invariants -/

structure TenantWf (t : TenantState) : Prop where
  noDupCommitments : NoDupKeys t.commitmentList
  reservedNonneg   : ∀ m c, t.commitments m = some c → 0 ≤ c.reserved
  availableEq      : t.available = t.ledgerSum - sumReserved t.commitmentList
  availableNonneg  : 0 ≤ t.available

structure BooksWf (b : Books) : Prop where
  noDupTenants : NoDupKeys b.tenantList
  tenantsWf    : ∀ tid t, assocGet b.tenantList tid = some t → TenantWf t
  balance      : b.totalDeposits - b.customerDebits = b.tenantBalances
  postingsWf   : ∀ p ∈ b.postings, 0 ≤ p.customer ∧ p.customer ≤ p.computed

/-- What posting `usage` and `fees` on one resource does to the books, whoever paid. -/
structure Posted (b b' : Books) (key : ResourceKey) (usage fees : Int) : Prop where
  wf    : BooksWf b'
  usage : ∀ k, b'.usageComputed k = b.usageComputed k + if k = key then usage else 0
  fees  : ∀ k, b'.feeComputed k = b.feeComputed k + if k = key then fees else 0
  paid  : ∀ k, k ≠ key → b'.customerDebited k = b.customerDebited k

/-- Every unresolved create has been sent, and no two carry the same order. -/
def CreatesOk (db : Db) : Prop :=
  (∀ r ∈ db.unresolved, r.order ∈ db.dispatched) ∧
  ∀ r ∈ db.unresolved, ∀ r' ∈ db.unresolved, r.order = r'.order → r = r'

/-- The runway side of one store at instant `now`. No row is metered past the clock; a present row
whose date is still ahead has the commitment that funds it open; and a fenced row's commitment buys
not one more second, so its worker never aborts after the fence. -/
structure RunwayOk (now : Nat) (db : Db) : Prop where
  marked  : ∀ m mr, db.machines m = some mr → mr.mark ≤ now
  backed  : ∀ m mr, db.machines m = some mr → mr.gone = false → now < mr.runwayUntil →
    Funding db.books m mr
  spent   : ∀ m mr, db.machines m = some mr → mr.fencedBy ≠ none →
    mr.secondsBought (db.books.usable m mr) = 0
  creates : CreatesOk db

/-- One store against the world outside it: its books, its rows, the meter's running identity, and the
provider's unmetered and unposted counters covering whatever this store has not posted. -/
structure SnapOk (e : Env) (db : Db) : Prop where
  books         : BooksWf db.books
  noDupMachines : NoDupKeys db.machineList
  uniqueKey     : ∀ m₁ m₂ r₁ r₂, db.machines m₁ = some r₁ → db.machines m₂ = some r₂ →
    r₁.key = r₂.key → m₁ = m₂
  row           : ∀ m mr, db.machines m = some mr → (e.res mr.key).status ≠ .absent ∧
    mr.providerRate = (e.res mr.key).rate ∧ mr.billableFrom = (e.res mr.key).startedAt
  meter         : ∀ m mr, db.machines m = some mr →
    0 ≤ mr.providerRate ∧ 0 ≤ mr.roundingCredit ∧ mr.roundingCredit < 1 ∧
    mr.providerRate * (mr.meteredSecs : Rat) + mr.roundingCredit ≤
      (db.books.usageComputed mr.key : Rat) + 1
  gap           : ∀ m mr, db.machines m = some mr →
    (e.res mr.key).billedSecs ≤
      mr.meteredSecs + (e.res mr.key).runUnmetered + (e.res mr.key).outageUnmetered
  gapNoRow      : ∀ key, Unrecorded db key →
    (e.res key).billedSecs ≤ (e.res key).runUnmetered + (e.res key).outageUnmetered
  fees          : ∀ key, ((e.res key).feesCharged : Int) ≤
    db.books.feeComputed key + (e.res key).feesUnposted
  unpaid        : ∀ key, Unrecorded db key → db.books.customerDebited key = 0
  gone          : ∀ m mr, db.machines m = some mr → mr.gone = true →
    (e.res mr.key).status = .stopped
  terminated    : ∀ acc, db.status acc = .terminated → acc ∈ e.terminated
  orders        : ∀ p ∈ db.orders, p.1 ∈ e.issued
  runway        : RunwayOk e.now db

/-- The world outside, by itself: an ended account bills nothing, whatever bills is on a configured
account, an absent resource is blank, an ordered one has a rate and was never charged past the
clock, and a billing one has been charged for exactly the time since it started. -/
structure EnvOk (e : Env) : Prop where
  ended      : ∀ key, key.1 ∈ e.terminated → (e.res key).status ≠ .billing
  configured : ∀ key, (e.res key).status = .billing → (e.credentialOf key.1).isSome = true
  idle       : ∀ key, (e.res key).status = .absent → e.res key = {}
  rated      : ∀ key, (e.res key).status ≠ .absent → 0 < (e.res key).rate
  clock      : ∀ key, (e.res key).status = .billing →
    (e.res key).startedAt + (e.res key).billedSecs = e.now
  past       : ∀ key, (e.res key).status ≠ .absent →
    (e.res key).startedAt + (e.res key).billedSecs ≤ e.now

/-- The resource has something behind it in this store: a row, an unresolved create, or a report. -/
def Covered (db : Db) (key : ResourceKey) : Prop :=
  (∃ m mr, db.machines m = some mr ∧ mr.key = key) ∨ db.Awaits key ∨ key ∈ db.reports

/-- The cancellation stands against this machine: its episode is open with the row fenced under it,
or closed for a reason other than fresh funding. -/
def Held (db : Db) (eid : EpisodeId) (m : MachineId) : Prop :=
  ∃ ep, assocGet db.episodeList eid = some ep ∧ ep.machine = m ∧
    ((∃ r, ep.state = .closed r ∧ r ≠ .funded) ∨
      (ep.state.isOpen = true ∧ ∃ mr, db.machines m = some mr ∧ mr.fencedBy = some eid))

/-- The create was sent and nothing awaits it any more. -/
def Resolved (db : Db) (order : OperationId) : Prop :=
  order ∈ db.dispatched ∧ ∀ r ∈ db.unresolved, r.order ≠ order

/-- What no later commit takes back: every row is still there, for the same resource; a cancellation
that stood still stands; and a resolved create stays resolved. -/
structure Keeps (db db' : Db) : Prop where
  rows     : ∀ m mr, db.machines m = some mr → ∃ mr', db'.machines m = some mr' ∧ mr'.key = mr.key
  held     : ∀ eid m, Held db eid m → Held db' eid m
  resolved : ∀ o, Resolved db o → Resolved db' o

/-- A prefix length a promotion may keep: nothing acknowledged lies beyond it. -/
def Retains (s : SystemState) (n : Nat) : Prop :=
  n ≤ s.wal.length ∧ ∀ ack ∈ s.acks, WalHistory.Acknowledged ack → ack.index < n

/-- `snaps` is over every prefix a promotion may keep, not only the live store: that is what lets
an unacknowledged tail be lost without losing the invariant. -/
structure StateWf (s : SystemState) : Prop where
  snaps       : ∀ n, Retains s n → SnapOk s.env (snapAt s.base s.wal n)
  acksRecord  : ∀ ack ∈ s.acks, WalHistory.CommitAt s.history ack.index ack.commit
  world       : EnvOk s.env
  rows        : ∀ i j, i ≤ j → j ≤ s.wal.length →
    Keeps (snapAt s.base s.wal i) (snapAt s.base s.wal j)
  sent        : ∀ p ∈ s.env.cancelsSent, ∀ n, Retains s n → Held (snapAt s.base s.wal n) p.1 p.2
  covered     : ∀ key, (s.env.res key).status = .billing →
    Covered s.db key ∨ IncidentAlarmActive s.db
  passed      : ∀ inc, s.db.incident = some inc → inc.closedAt = none →
    ∀ key, key.1 ∈ inc.secondPass → (s.env.res key).status = .billing → Covered s.db key
  heldStopped : s.running = false → IncidentAlarmActive s.db

/-! ## The books -/

theorem sumPostings_split (ps : List Posting) (key : ResourceKey) :
    sumPostings (fun p => if p.owed.resource = key ∧ p.owed.kind = .usage then p.computed else 0) ps +
      sumPostings (fun p => if p.owed.resource = key ∧ p.owed.kind ≠ .usage then p.computed else 0) ps =
    sumPostings (fun p => if p.owed.resource = key then p.customer else 0) ps +
      sumPostings (fun p => if p.owed.resource = key then p.absorbed else 0) ps := by
  induction ps with
  | nil => rfl
  | cons p ps ih =>
    simp only [sumPostings, Posting.absorbed, ne_eq] at ih ⊢
    by_cases hm : p.owed.resource = key <;> by_cases hk : p.owed.kind = .usage <;>
      simp [hm, hk] <;> omega

theorem sumPostings_nonneg {f : Posting → Int} {ps : List Posting} (h : ∀ p ∈ ps, 0 ≤ f p) :
    0 ≤ sumPostings f ps := by
  induction ps with
  | nil => exact Int.le_refl 0
  | cons p ps ih =>
    have h1 := h p List.mem_cons_self
    have h2 := ih (fun q hq => h q (List.mem_cons_of_mem _ hq))
    simp only [sumPostings]; omega

private theorem booksWf_empty : BooksWf .empty :=
  ⟨trivial, fun _ _ h => by simp [Books.empty, assocGet] at h, rfl,
   fun _ h => by simp [Books.empty] at h⟩

/-- Replacing one tenant's state, with the postings and deposits that go with it. -/
private theorem booksWf_setTenant {b : Books} {tid : TenantId} {t t' : TenantState}
    {deps : Int} {ps : List Posting} (hwf : BooksWf b)
    (ht : assocGet b.tenantList tid = some t) (ht' : TenantWf t')
    (hbal : deps - sumPostings (·.customer) ps =
      b.totalDeposits - b.customerDebits - t.ledgerSum + t'.ledgerSum)
    (hps : ∀ p ∈ ps, 0 ≤ p.customer ∧ p.customer ≤ p.computed) :
    BooksWf { tenantList := assocSet b.tenantList tid t', totalDeposits := deps, postings := ps } := by
  refine ⟨noDupKeys_set _ _ _ hwf.noDupTenants, ?_, ?_, hps⟩
  · intro tid' t'' hget
    by_cases heq : tid' = tid
    · subst heq
      simp only [assocGet_set_self, Option.some.injEq] at hget
      exact hget ▸ ht'
    · simp only [assocGet_set_other _ _ _ _ heq] at hget
      exact hwf.tenantsWf tid' t'' hget
  · have hb := hwf.balance
    simp only [Books.customerDebits, Books.tenantBalances] at hb hbal ⊢
    rw [assocSum_set_some _ _ _ _ _ hwf.noDupTenants ht]
    omega

private theorem bookEnrol_wf {b b' : Books} {tid : TenantId} (hwf : BooksWf b)
    (h : bookEnrol b tid = some b') : BooksWf b' ∧ b'.postings = b.postings := by
  unfold bookEnrol at h
  split at h
  · cases h
  · rename_i ht
    cases h
    refine ⟨⟨noDupKeys_set _ _ _ hwf.noDupTenants, ?_, ?_, hwf.postingsWf⟩, rfl⟩
    · intro tid' t' hget
      by_cases heq : tid' = tid
      · subst heq
        simp only [assocGet_set_self, Option.some.injEq] at hget
        subst hget
        exact ⟨trivial, fun m c hc => by simp [TenantState.commitments, assocGet] at hc,
          by simp [sumReserved, assocSum], Int.le_refl 0⟩
      · simp only [assocGet_set_other _ _ _ _ heq] at hget
        exact hwf.tenantsWf tid' t' hget
    · have hb := hwf.balance
      simp only [Books.customerDebits, Books.tenantBalances] at hb ⊢
      rw [assocSum_set_none _ _ _ _ ht]
      dsimp only
      omega

private theorem bookDeposit_wf {b b' : Books} {tid : TenantId} {amount : Int} (hwf : BooksWf b)
    (h : bookDeposit b tid amount = some b') : BooksWf b' ∧ b'.postings = b.postings := by
  unfold bookDeposit at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h
      have hw := hwf.tenantsWf tid t ht
      refine ⟨booksWf_setTenant hwf ht ⟨hw.noDupCommitments, hw.reservedNonneg, ?_, ?_⟩ ?_
        hwf.postingsWf, rfl⟩
      · have := hw.availableEq; dsimp only; omega
      · have := hw.availableNonneg; dsimp only; omega
      · dsimp only [Books.customerDebits]; omega
    · cases h

private theorem bookAttribute_wf {b b' : Books} {src dst : TenantId} {amount : Int}
    (hwf : BooksWf b) (h : bookAttribute b src dst amount = some b') :
    BooksWf b' ∧ b'.postings = b.postings := by
  unfold bookAttribute at h
  split at h
  · rename_i tSrc tDst hs hd
    split at h
    · rename_i hc
      cases h
      rcases hc with ⟨hne, h0, hle⟩
      have hws := hwf.tenantsWf src tSrc hs
      have hwd := hwf.tenantsWf dst tDst hd
      refine ⟨⟨noDupKeys_set _ _ _ (noDupKeys_set _ _ _ hwf.noDupTenants), ?_, ?_,
        hwf.postingsWf⟩, rfl⟩
      · intro tid' t' hget
        by_cases h1 : tid' = dst
        · subst h1
          simp only [assocGet_set_self, Option.some.injEq] at hget
          subst hget
          refine ⟨hwd.noDupCommitments, hwd.reservedNonneg, ?_, ?_⟩
          · have := hwd.availableEq; dsimp only; omega
          · have := hwd.availableNonneg; dsimp only; omega
        · simp only [assocGet_set_other _ _ _ _ h1] at hget
          by_cases h2 : tid' = src
          · subst h2
            simp only [assocGet_set_self, Option.some.injEq] at hget
            subst hget
            refine ⟨hws.noDupCommitments, hws.reservedNonneg, ?_, ?_⟩
            · have := hws.availableEq; dsimp only; omega
            · dsimp only; omega
          · rw [assocGet_set_other _ _ _ _ h2] at hget
            exact hwf.tenantsWf tid' t' hget
      · have hb := hwf.balance
        simp only [Books.customerDebits, Books.tenantBalances] at hb ⊢
        rw [assocSum_set_some _ _ _ _ _ (noDupKeys_set _ _ _ hwf.noDupTenants)
              ((assocGet_set_other _ _ _ _ (Ne.symm hne)).trans hd),
            assocSum_set_some _ _ _ _ _ hwf.noDupTenants hs]
        dsimp only
        omega
    · cases h
  · cases h

private theorem bookSnapshot_wf {b b' : Books} {tid : TenantId} (hwf : BooksWf b)
    (h : bookSnapshot b tid = some b') : BooksWf b' ∧ b'.postings = b.postings := by
  unfold bookSnapshot at h
  split at h
  · cases h
  · rename_i t ht
    cases h
    have hw := hwf.tenantsWf tid t ht
    exact ⟨booksWf_setTenant hwf ht
      ⟨hw.noDupCommitments, hw.reservedNonneg, hw.availableEq, hw.availableNonneg⟩
      (by dsimp only [Books.customerDebits]; omega) hwf.postingsWf, rfl⟩

private theorem bookOpen_wf {b b' : Books} {tid : TenantId} {m : MachineId}
    {order : OperationId} {acc : AccountId} {purpose : CommitmentPurpose} {amount : Int}
    (hwf : BooksWf b) (h : bookOpen current b tid m order acc purpose amount = some b') :
    BooksWf b' ∧ b'.postings = b.postings := by
  unfold bookOpen at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h
    · rename_i hc
      simp only [current, ite_true] at h
      split at h
      · rename_i ha
        cases h
        have hw := hwf.tenantsWf tid t ht
        refine ⟨booksWf_setTenant hwf ht ⟨noDupKeys_set _ _ _ hw.noDupCommitments, ?_, ?_, ?_⟩
          (by dsimp only [Books.customerDebits]; omega) hwf.postingsWf, rfl⟩
        · intro m' c' hm'
          by_cases hm : m' = m
          · subst hm
            simp only [TenantState.commitments, assocGet_set_self, Option.some.injEq] at hm'
            subst hm'
            exact ha.1
          · simp only [TenantState.commitments, assocGet_set_other _ _ _ _ hm] at hm'
            exact hw.reservedNonneg m' c' hm'
        · have := hw.availableEq
          simp only [sumReserved] at this ⊢
          rw [assocSum_set_none _ _ _ _ hc]
          dsimp only; omega
        · dsimp only; omega
      · cases h

private theorem bookRelease_wf {b b' : Books} {tid : TenantId} {m : MachineId} (hwf : BooksWf b)
    (h : bookRelease b tid m = some b') : BooksWf b' ∧ b'.postings = b.postings := by
  unfold bookRelease at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h
    · rename_i c hc
      cases h
      have hw := hwf.tenantsWf tid t ht
      have hc0 := hw.reservedNonneg m c hc
      refine ⟨booksWf_setTenant hwf ht ⟨noDupKeys_erase _ _ hw.noDupCommitments, ?_, ?_, ?_⟩
        (by dsimp only [Books.customerDebits]; omega) hwf.postingsWf, rfl⟩
      · intro m' c' hm'
        by_cases hm : m' = m
        · subst hm
          simp only [TenantState.commitments, assocGet_erase_self _ _ hw.noDupCommitments] at hm'
          cases hm'
        · simp only [TenantState.commitments, assocGet_erase_other _ _ _ hm] at hm'
          exact hw.reservedNonneg m' c' hm'
      · have := hw.availableEq
        simp only [sumReserved] at this ⊢
        rw [assocSum_erase_some _ _ _ _ hw.noDupCommitments hc]
        omega
      · have := hw.availableNonneg; dsimp only; omega

private theorem bookExtend_wf {b b' : Books} {tid : TenantId} {m : MachineId} {amount : Int}
    (hwf : BooksWf b) (h : bookExtend b tid m amount = some b') :
    BooksWf b' ∧ b'.postings = b.postings := by
  unfold bookExtend at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h
    · rename_i c hc
      split at h
      · rename_i ha
        cases h
        have hw := hwf.tenantsWf tid t ht
        have hc0 := hw.reservedNonneg m c hc
        refine ⟨booksWf_setTenant hwf ht ⟨noDupKeys_set _ _ _ hw.noDupCommitments, ?_, ?_, ?_⟩
          (by dsimp only [Books.customerDebits]; omega) hwf.postingsWf, rfl⟩
        · intro m' c' hm'
          by_cases hm : m' = m
          · subst hm
            simp only [TenantState.commitments, assocGet_set_self, Option.some.injEq] at hm'
            subst hm'
            dsimp only; omega
          · simp only [TenantState.commitments, assocGet_set_other _ _ _ _ hm] at hm'
            exact hw.reservedNonneg m' c' hm'
        · have := hw.availableEq
          simp only [sumReserved] at this ⊢
          rw [assocSum_set_some _ _ _ _ _ hw.noDupCommitments hc]
          dsimp only; omega
        · dsimp only; omega
      · cases h

private theorem bookUnpaired_wf {b : Books} {t : TenantState} {o : Obligation} {computed : Int}
    (hwf : BooksWf b) (ht : assocGet b.tenantList o.tenant = some t) (hx : 0 ≤ computed) :
    BooksWf (bookUnpaired current b t o computed) := by
  have hw := hwf.tenantsWf _ t ht
  simp only [bookUnpaired, current, ite_true]
  refine booksWf_setTenant hwf ht ⟨hw.noDupCommitments, hw.reservedNonneg, ?_, ?_⟩ ?_ ?_
  · have := hw.availableEq; dsimp only; omega
  · have := hw.availableNonneg; dsimp only; omega
  · simp only [sumPostings, Books.customerDebits]; omega
  · intro p hp
    rcases List.mem_cons.mp hp with rfl | hp
    · exact ⟨Int.le_refl 0, hx⟩
    · exact hwf.postingsWf p hp

/-- What a debit posts: one posting of the computed amount, for the obligation named. -/
private theorem bookDebit_wf {b b' : Books} {o : Obligation} {computed : Int} (hwf : BooksWf b)
    (hx : 0 ≤ computed) (h : bookDebit current b o computed = some b') :
    BooksWf b' ∧ ∃ customer paired,
      b'.postings = ⟨o, computed, customer, paired⟩ :: b.postings := by
  unfold bookDebit at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h
      exact ⟨bookUnpaired_wf hwf ht hx, _, _, rfl⟩
    · rename_i c hc
      split at h
      · cases h
        have hw := hwf.tenantsWf _ t ht
        have hc0 := hw.reservedNonneg _ c hc
        simp only [current, ite_true, Ledger.clamp]
        refine ⟨booksWf_setTenant hwf ht
          ⟨noDupKeys_set _ _ _ hw.noDupCommitments, ?_, ?_, hw.availableNonneg⟩ ?_ ?_, _, _, rfl⟩
        · intro m' c' hm'
          by_cases hm : m' = o.machine
          · subst hm
            simp only [TenantState.commitments, assocGet_set_self, Option.some.injEq] at hm'
            subst hm'
            dsimp only; omega
          · simp only [TenantState.commitments, assocGet_set_other _ _ _ _ hm] at hm'
            exact hw.reservedNonneg m' c' hm'
        · have := hw.availableEq
          simp only [sumReserved] at this ⊢
          rw [assocSum_set_some _ _ _ _ _ hw.noDupCommitments hc]
          dsimp only; omega
        · simp only [sumPostings, Books.customerDebits]; omega
        · intro p hp
          rcases List.mem_cons.mp hp with rfl | hp
          · dsimp only; omega
          · exact hwf.postingsWf p hp
      · cases h
        exact ⟨bookUnpaired_wf hwf ht hx, _, _, rfl⟩

private theorem Posted.of_cons {b b' : Books} {o : Obligation} {x c : Int} {p : Bool}
    (hw : BooksWf b') (h : b'.postings = ⟨o, x, c, p⟩ :: b.postings) :
    Posted b b' o.resource (if o.kind = .usage then x else 0) (if o.kind = .usage then 0 else x) := by
  refine ⟨hw, fun k => ?_, fun k => ?_, fun k hk => ?_⟩
  · simp only [Books.usageComputed, h, sumPostings, eq_comm (a := k)]
    by_cases h1 : o.resource = k <;> by_cases h2 : o.kind = .usage <;> simp [h1, h2] <;> omega
  · simp only [Books.feeComputed, h, sumPostings, eq_comm (a := k)]
    by_cases h1 : o.resource = k <;> by_cases h2 : o.kind = .usage <;> simp [h1, h2] <;> omega
  · simp [Books.customerDebited, h, sumPostings, Ne.symm hk]

/-- One posted fee. -/
private theorem Posted.fee {b b' : Books} {o : Obligation} {key : ResourceKey} {x c : Int} {p : Bool}
    (hw : BooksWf b') (h : b'.postings = ⟨o, x, c, p⟩ :: b.postings) (hk : o.resource = key)
    (hn : o.kind ≠ .usage) : Posted b b' key 0 x := by
  simpa [hk, hn] using Posted.of_cons hw h

private theorem Posted.trans {b b₁ b₂ : Books} {key : ResourceKey} {u₁ u₂ f₁ f₂ : Int}
    (h₁ : Posted b b₁ key u₁ f₁) (h₂ : Posted b₁ b₂ key u₂ f₂) :
    Posted b b₂ key (u₁ + u₂) (f₁ + f₂) :=
  ⟨h₂.wf, fun k => by rw [h₂.usage, h₁.usage]; split <;> omega,
    fun k => by rw [h₂.fees, h₁.fees]; split <;> omega,
    fun k hk => (h₂.paid k hk).trans (h₁.paid k hk)⟩

private theorem Posted.of_same {b b' : Books} (hw : BooksWf b') (h : b'.postings = b.postings)
    (key : ResourceKey) : Posted b b' key 0 0 :=
  ⟨hw, fun k => by simp [Books.usageComputed, h], fun k => by simp [Books.feeComputed, h],
    fun k _ => by simp [Books.customerDebited, h]⟩

private theorem bookCreateFees_posted {b b' : Books} {r : ParkedCreate} (hwf : BooksWf b)
    (h : bookCreateFees current b r = some b') : Posted b b' r.key 0 r.fees := by
  unfold bookCreateFees at h
  obtain ⟨b₁, h₁, h₂⟩ := Option.bind_eq_some_iff.mp h
  obtain ⟨w₁, _, _, p₁⟩ := bookDebit_wf hwf (Int.natCast_nonneg _) h₁
  obtain ⟨w₂, _, _, p₂⟩ := bookDebit_wf w₁ (Int.natCast_nonneg _) h₂
  have h1 : Posted b b₁ r.key 0 r.setupFee := .fee w₁ p₁ rfl (by simp [ParkedCreate.owes])
  have h2 : Posted b₁ b' r.key 0 r.firstUnit := .fee w₂ p₂ rfl (by simp [ParkedCreate.owes])
  simpa [ParkedCreate.fees] using h1.trans h2

private theorem bookAbsorbed_posted {b : Books} (r : ParkedCreate) (hwf : BooksWf b) :
    Posted b (bookAbsorbed b r) r.key 0 r.fees := by
  have hw : ∀ {b : Books} (o : Obligation) (n : Nat), BooksWf b →
      BooksWf { b with postings := ⟨o, n, 0, false⟩ :: b.postings } := fun o n h => by
    refine ⟨h.noDupTenants, h.tenantsWf, ?_, fun p hp => ?_⟩
    · have := h.balance
      simp only [Books.customerDebits, Books.tenantBalances, sumPostings] at this ⊢; omega
    · rcases List.mem_cons.mp hp with rfl | hp
      · exact ⟨Int.le_refl 0, Int.natCast_nonneg _⟩
      · exact h.postingsWf p hp
  have h₁ := hw (r.owes .setupFee) r.setupFee hwf
  have p₁ : Posted b _ r.key 0 r.setupFee := .fee h₁ rfl rfl (by simp [ParkedCreate.owes])
  have p₂ : Posted { b with postings := ⟨r.owes .setupFee, r.setupFee, 0, false⟩ :: b.postings }
      (bookAbsorbed b r) r.key 0 r.firstUnit :=
    .fee (o := r.owes .firstUnit) (hw (r.owes .firstUnit) r.firstUnit h₁) rfl rfl
      (by simp [ParkedCreate.owes])
  simpa [ParkedCreate.fees] using p₁.trans p₂

private theorem feeComputed_nonneg {b : Books} (h : BooksWf b) (key : ResourceKey) :
    0 ≤ b.feeComputed key :=
  sumPostings_nonneg (fun p hp => by have := h.postingsWf p hp; split <;> omega)

private theorem usageComputed_nonneg {b : Books} (h : BooksWf b) (key : ResourceKey) :
    0 ≤ b.usageComputed key :=
  sumPostings_nonneg (fun p hp => by have := h.postingsWf p hp; split <;> omega)

/-! ## Commitments through the books -/

private theorem commitment_set {b b' : Books} {tid : TenantId} {t' : TenantState}
    (h : b'.tenantList = assocSet b.tenantList tid t') (tid' : TenantId) (m : MachineId) :
    b'.commitment tid' m = if tid' = tid then t'.commitments m else b.commitment tid' m := by
  simp only [Books.commitment, h]
  split
  · rename_i he; subst he; simp [assocGet_set_self]
  · rename_i he; rw [assocGet_set_other _ _ _ _ he]

private theorem commitment_of {b : Books} {tid : TenantId} {t : TenantState} (m : MachineId)
    (h : assocGet b.tenantList tid = some t) : b.commitment tid m = t.commitments m := by
  simp [Books.commitment, h]

/-- No commitment opened, closed or grew; one may have been drawn on. -/
def Shrinks (b b' : Books) : Prop := ∀ tid m,
  b'.commitment tid m = b.commitment tid m ∨
  ∃ c x, b.commitment tid m = some c ∧ x ≤ c.reserved ∧
    b'.commitment tid m = some { c with reserved := x }

private theorem Shrinks.of_eq {b b' : Books} (h : b'.tenantList = b.tenantList) : Shrinks b b' :=
  fun _ _ => .inl (by simp [Books.commitment, h])

private theorem Shrinks.trans {b₁ b₂ b₃ : Books} (h₁ : Shrinks b₁ b₂) (h₂ : Shrinks b₂ b₃) :
    Shrinks b₁ b₃ := fun tid m => by
  rcases h₁ tid m with h | ⟨c, x, e₁, hx, e₂⟩ <;> rcases h₂ tid m with h' | ⟨c', x', e₁', hx', e₂'⟩
  · exact .inl (h'.trans h)
  · exact .inr ⟨c', x', h ▸ e₁', hx', e₂'⟩
  · exact .inr ⟨c, x, e₁, hx, h'.trans e₂⟩
  · rw [e₂] at e₁'; cases e₁'
    exact .inr ⟨c, x', e₁, Int.le_trans hx' hx, e₂'⟩

/-- A tenant's state replaced by one with the same commitments. -/
private theorem Shrinks.tenant {b b' : Books} {tid : TenantId} {t t' : TenantState}
    (ht : assocGet b.tenantList tid = some t) (h : b'.tenantList = assocSet b.tenantList tid t')
    (hc : t'.commitmentList = t.commitmentList) : Shrinks b b' := fun tid' m => by
  left; rw [commitment_set h]; split
  · rename_i he; rw [he, commitment_of m ht]; simp [TenantState.commitments, hc]
  · rfl

private theorem bookEnrol_shrinks {b b' : Books} {tid : TenantId}
    (h : bookEnrol b tid = some b') : Shrinks b b' := by
  unfold bookEnrol at h
  split at h
  · cases h
  · rename_i ht
    cases h
    intro tid' m
    left; rw [commitment_set rfl]; split
    · rename_i he; simp [he, Books.commitment, ht, TenantState.commitments, assocGet]
    · rfl

private theorem bookDeposit_shrinks {b b' : Books} {tid : TenantId} {amount : Int}
    (h : bookDeposit b tid amount = some b') : Shrinks b b' := by
  unfold bookDeposit at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h; exact .tenant ht rfl rfl
    · cases h

private theorem bookAttribute_shrinks {b b' : Books} {src dst : TenantId} {amount : Int}
    (h : bookAttribute b src dst amount = some b') : Shrinks b b' := by
  unfold bookAttribute at h
  split at h
  · rename_i tSrc tDst hs hd
    split at h
    · rename_i hc
      cases h
      have h1 : Shrinks b { b with tenantList := assocSet b.tenantList src { tSrc with
          ledgerSum := tSrc.ledgerSum - amount, available := tSrc.available - amount } } :=
        .tenant hs rfl rfl
      refine h1.trans (.tenant (tid := dst) (t := tDst) ?_ rfl rfl)
      dsimp only; rw [assocGet_set_other _ _ _ _ (Ne.symm hc.1)]; exact hd
    · cases h
  · cases h

private theorem bookSnapshot_shrinks {b b' : Books} {tid : TenantId}
    (h : bookSnapshot b tid = some b') : Shrinks b b' := by
  unfold bookSnapshot at h
  split at h
  · cases h
  · rename_i t ht; cases h; exact .tenant ht rfl rfl

private theorem bookDebit_shrinks {b b' : Books} {o : Obligation} {computed : Int}
    (hwf : BooksWf b) (hx : 0 ≤ computed) (h : bookDebit current b o computed = some b') :
    Shrinks b b' := by
  unfold bookDebit at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h; exact .tenant ht rfl rfl
    · rename_i c hc
      split at h
      · cases h
        have hc0 := (hwf.tenantsWf _ t ht).reservedNonneg _ c hc
        intro tid m
        rw [commitment_set rfl]; split
        · rename_i he
          rw [he, commitment_of m ht]
          by_cases hm : m = o.machine
          · right
            subst hm
            refine ⟨c, _, hc, ?_, assocGet_set_self _ _ _⟩
            simp only [current, ite_true, Ledger.clamp]; omega
          · left; simp only [TenantState.commitments, assocGet_set_other _ _ _ _ hm]
        · exact .inl rfl
      · cases h; exact .tenant ht rfl rfl

private theorem bookCreateFees_shrinks {b b' : Books} {r : ParkedCreate} (hwf : BooksWf b)
    (h : bookCreateFees current b r = some b') : Shrinks b b' := by
  unfold bookCreateFees at h
  obtain ⟨b₁, h₁, h₂⟩ := Option.bind_eq_some_iff.mp h
  have w₁ := (bookDebit_wf hwf (Int.natCast_nonneg _) h₁).1
  exact (bookDebit_shrinks hwf (Int.natCast_nonneg _) h₁).trans
    (bookDebit_shrinks w₁ (Int.natCast_nonneg _) h₂)

/-- An open adds one commitment where the machine had none. -/
private theorem bookOpen_commitment {g : Guards} {b b' : Books} {tid : TenantId} {m : MachineId}
    {order : OperationId} {acc : AccountId} {purpose : CommitmentPurpose} {amount : Int}
    (h : bookOpen g b tid m order acc purpose amount = some b') :
    b.commitment tid m = none ∧
    b'.commitment tid m = some ⟨acc, order, purpose, amount⟩ ∧
    ∀ tid' m', m' ≠ m ∨ tid' ≠ tid → b'.commitment tid' m' = b.commitment tid' m' := by
  unfold bookOpen at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h
    · rename_i hc
      generalize (if g.serializedAuth = true then t.available else t.snapshotAvailable) = lim at h
      split at h
      · cases h
        refine ⟨(commitment_of m ht).trans hc, ?_, fun tid' m' hne => ?_⟩
        · rw [commitment_set rfl, if_pos rfl]
          simp only [TenantState.commitments, assocGet_set_self]
        · rw [commitment_set rfl]; split
          · rename_i he
            subst he
            rw [commitment_of m' ht]
            simp only [TenantState.commitments]
            exact assocGet_set_other _ _ _ _ (hne.resolve_right (fun h => h rfl))
          · rfl
      · cases h

private theorem bookExtend_commitment {b b' : Books} {tid : TenantId} {m : MachineId} {amount : Int}
    (h : bookExtend b tid m amount = some b') :
    0 < amount ∧ (∃ c, b.commitment tid m = some c ∧
      b'.commitment tid m = some { c with reserved := c.reserved + amount }) ∧
    ∀ tid' m', m' ≠ m ∨ tid' ≠ tid → b'.commitment tid' m' = b.commitment tid' m' := by
  unfold bookExtend at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h
    · rename_i c hc
      split at h
      · rename_i ha
        cases h
        refine ⟨ha.1, ⟨c, (commitment_of m ht).trans hc, ?_⟩, fun tid' m' hne => ?_⟩
        · rw [commitment_set rfl, if_pos rfl]
          simp only [TenantState.commitments, assocGet_set_self]
        · rw [commitment_set rfl]; split
          · rename_i he
            subst he
            rw [commitment_of m' ht]
            simp only [TenantState.commitments]
            exact assocGet_set_other _ _ _ _ (hne.resolve_right (fun h => h rfl))
          · rfl
      · cases h

private theorem bookRelease_commitment {b b' : Books} {tid : TenantId} {m : MachineId}
    (hwf : BooksWf b) (h : bookRelease b tid m = some b') :
    b'.commitment tid m = none ∧
    ∀ tid' m', m' ≠ m ∨ tid' ≠ tid → b'.commitment tid' m' = b.commitment tid' m' := by
  unfold bookRelease at h
  split at h
  · cases h
  · rename_i t ht
    split at h
    · cases h
    · cases h
      refine ⟨?_, fun tid' m' hne => ?_⟩
      · rw [commitment_set rfl, if_pos rfl]
        simp only [TenantState.commitments,
          assocGet_erase_self _ _ (hwf.tenantsWf _ t ht).noDupCommitments]
      · rw [commitment_set rfl]; split
        · rename_i he
          subst he
          rw [commitment_of m' ht]
          simp only [TenantState.commitments]
          exact assocGet_erase_other _ _ _ (hne.resolve_right (fun h => h rfl))
        · rfl

/-! ## Runway through the books -/

private theorem rat_div_mono {r x y : Rat} (hr : 0 ≤ r) (h : x ≤ y) : x / r ≤ y / r := by
  by_cases h0 : r = 0
  · subst h0; simp [Rat.div_def]
  · have hpos : 0 < r := by grind
    rw [← Rat.not_lt, Rat.div_lt_iff hpos, Rat.div_mul_cancel h0, Rat.not_lt]
    exact h

private theorem secondsBought_mono {mr : MachineRecord} {u u' : Int} (hr : 0 ≤ mr.providerRate)
    (h : u' ≤ u) : mr.secondsBought u' ≤ mr.secondsBought u := by
  have h1 := rat_div_mono hr (Rat.intCast_le_intCast.mpr h)
  have h2 : ((u' : Rat) / mr.providerRate).floor ≤ ((u : Rat) / mr.providerRate).floor :=
    Rat.le_floor_iff.mpr (Rat.le_trans (Rat.floor_le _) h1)
  simp only [MachineRecord.secondsBought]; omega

private theorem secondsBought_zero (mr : MachineRecord) : mr.secondsBought 0 = 0 := by
  have h : ((0 : Int) : Rat) / mr.providerRate = 0 := by
    rw [Rat.div_def, show ((0 : Int) : Rat) = 0 from rfl, Rat.zero_mul]
  simp only [MachineRecord.secondsBought, h]; rfl

private theorem usable_unfunded {b : Books} {m : MachineId} {mr : MachineRecord}
    (h : ¬Funding b m mr) : b.usable m mr = 0 := by
  unfold Books.usable
  cases hc : b.commitment mr.tenant m with
  | none => rfl
  | some c => exact if_neg (fun hf => h ⟨c, hc, hf⟩)

private theorem commitment_nonneg {b : Books} (hwf : BooksWf b) {tid : TenantId} {m : MachineId}
    {c : Commitment} (h : b.commitment tid m = some c) : 0 ≤ c.reserved := by
  obtain ⟨t, ht, hc⟩ := Option.bind_eq_some_iff.mp h
  exact (hwf.tenantsWf _ t ht).reservedNonneg _ c hc

private theorem usable_nonneg {b : Books} (hwf : BooksWf b) (m : MachineId) (mr : MachineRecord) :
    0 ≤ b.usable m mr := by
  unfold Books.usable
  split
  · exact Int.le_refl 0
  · rename_i c hc
    split
    · exact commitment_nonneg hwf hc
    · exact Int.le_refl 0

/-- A date derived now lies ahead only where a commitment that funds the machine is open. -/
private theorem funding_of_derived {b : Books} {m : MachineId} {mr : MachineRecord} {now : Nat}
    (hk : mr.mark ≤ now) (h : now < mr.deriveRunway now (b.usable m mr)) : Funding b m mr := by
  apply Classical.byContradiction
  intro hn
  rw [usable_unfunded hn] at h
  simp only [MachineRecord.deriveRunway, secondsBought_zero] at h
  omega

/-- What a change of the books owes one row: its funding commitment did not close while the machine
is present, and did not grow. -/
def RowBooks (b b' : Books) (m : MachineId) (mr : MachineRecord) : Prop :=
  (mr.gone = false → Funding b m mr → Funding b' m mr) ∧ b'.usable m mr ≤ b.usable m mr

private theorem RowBooks.of_eq {b b' : Books} {m : MachineId} {mr : MachineRecord}
    (h : b'.commitment mr.tenant m = b.commitment mr.tenant m) : RowBooks b b' m mr := by
  refine ⟨fun _ hf => ?_, ?_⟩
  · simpa only [Funding, h] using hf
  · simp only [Books.usable, h]; exact Int.le_refl _

private theorem Shrinks.row {b b' : Books} (h : Shrinks b b') (m : MachineId) (mr : MachineRecord) :
    RowBooks b b' m mr := by
  rcases h mr.tenant m with h | ⟨c, x, h1, hx, h2⟩
  · exact .of_eq h
  · refine ⟨fun _ ⟨c', hc', hf⟩ => ?_, ?_⟩
    · rw [h1] at hc'; cases hc'
      exact ⟨_, h2, hf⟩
    · simp only [Books.usable, h1, h2]
      by_cases hf : c.Funds mr
      · have hf' : Commitment.Funds { c with reserved := x } mr := hf
        rw [if_pos hf, if_pos hf']; exact hx
      · have hf' : ¬Commitment.Funds { c with reserved := x } mr := hf
        rw [if_neg hf, if_neg hf']; exact Int.le_refl 0

private theorem RunwayOk.mono {now now' : Nat} {db : Db} (h : RunwayOk now db) (hn : now ≤ now') :
    RunwayOk now' db :=
  ⟨fun m mr hm => Nat.le_trans (h.marked m mr hm) hn,
    fun m mr hm hg hd => h.backed m mr hm hg (Nat.lt_of_le_of_lt hn hd), h.spent, h.creates⟩

/-- The rows stand and the books moved within `RowBooks`. -/
private theorem RunwayOk.frame {now : Nat} {db db' : Db} (h : RunwayOk now db)
    (hrate : ∀ m mr, db.machines m = some mr → 0 ≤ mr.providerRate)
    (hl : db'.machineList = db.machineList)
    (hb : ∀ m mr, db.machines m = some mr → RowBooks db.books db'.books m mr)
    (hc : CreatesOk db') : RunwayOk now db' := by
  have hm' : ∀ m, db'.machines m = db.machines m := fun m => by simp only [Db.machines, hl]
  refine ⟨fun m mr hm => ?_, fun m mr hm hg hd => ?_, fun m mr hm hf => ?_, hc⟩ <;>
    rw [hm'] at hm
  · exact h.marked m mr hm
  · exact (hb m mr hm).1 hg (h.backed m mr hm hg hd)
  · have := secondsBought_mono (hrate m mr hm) (hb m mr hm).2
    have := h.spent m mr hm hf
    omega

/-- Nothing it reads changed. -/
private theorem RunwayOk.same {now : Nat} {db db' : Db} (h : RunwayOk now db)
    (hb : db'.books = db.books) (hl : db'.machineList = db.machineList)
    (hu : db'.unresolved = db.unresolved) (hd : db'.dispatched = db.dispatched) :
    RunwayOk now db' := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  refine ⟨?_, ?_, ?_, ?_⟩ <;>
    simpa only [Db.machines, CreatesOk, hb, hl, hu, hd] using by assumption

/-! ## The history -/

theorem snapAt_append {base : Db} {wal : List (WalHistory.CommitId × Db)}
    {x : WalHistory.CommitId × Db} {n : Nat} (h : n ≤ wal.length) :
    snapAt base (wal ++ [x]) n = snapAt base wal n := by
  cases n with
  | zero => rfl
  | succ n => simp [snapAt, List.getElem?_append_left (show n < wal.length by omega)]

theorem snapAt_last {base : Db} {wal : List (WalHistory.CommitId × Db)}
    {x : WalHistory.CommitId × Db} : snapAt base (wal ++ [x]) (wal.length + 1) = x.2 := by
  simp [snapAt]

theorem snapAt_take {base : Db} {wal : List (WalHistory.CommitId × Db)} {n k : Nat} (h : n ≤ k) :
    snapAt base (wal.take k) n = snapAt base wal n := by
  cases n with
  | zero => rfl
  | succ n => simp [snapAt, List.getElem?_take_of_lt (show n < k by omega)]

@[simp] theorem db_commit (s : SystemState) (eff : Effect) (acked : Bool) :
    (commit s eff acked).db = eff.db := by
  simp only [SystemState.db, commit, List.length_append, List.length_cons, List.length_nil]
  exact snapAt_last

@[simp] theorem db_commit_running (s : SystemState) (eff : Effect) (acked running : Bool) :
    SystemState.db { commit s eff acked with running := running } = eff.db :=
  db_commit s eff acked

private theorem retains_live {s : SystemState}
    (h : ∀ ack ∈ s.acks, WalHistory.CommitAt s.history ack.index ack.commit) :
    Retains s s.wal.length := by
  refine ⟨Nat.le_refl _, fun ack hack _ => ?_⟩
  have hc := h ack hack
  have := (List.getElem?_eq_some_iff.mp hc).1
  simpa [SystemState.history] using this

theorem StateWf.live {s : SystemState} (hwf : StateWf s) : SnapOk s.env s.db :=
  hwf.snaps _ (retains_live hwf.acksRecord)

/-! ## One store as the world moves on -/

/-- The world moved so that no store's invariant is hurt: what the provider charged, the unmetered
and unposted counters grew by at least as much, an ordered resource kept its rate and its start,
nothing stopped came back, and no ended account or spent id returned. -/
structure EnvMono (e e' : Env) : Prop where
  now        : e.now ≤ e'.now
  charged    : ∀ key, (e'.res key).billedSecs + (e.res key).runUnmetered +
      (e.res key).outageUnmetered ≤
    (e.res key).billedSecs + (e'.res key).runUnmetered + (e'.res key).outageUnmetered
  fees       : ∀ key, (e'.res key).feesCharged + (e.res key).feesUnposted ≤
    (e.res key).feesCharged + (e'.res key).feesUnposted
  kept       : ∀ key, (e.res key).status ≠ .absent → (e'.res key).status ≠ .absent ∧
    (e'.res key).rate = (e.res key).rate ∧ (e'.res key).startedAt = (e.res key).startedAt
  stopped    : ∀ key, (e.res key).status = .stopped → (e'.res key).status = .stopped
  terminated : ∀ acc, acc ∈ e.terminated → acc ∈ e'.terminated
  issued     : ∀ o, o ∈ e.issued → o ∈ e'.issued

private theorem EnvMono.of_res {e e' : Env} (hn : e.now ≤ e'.now)
    (hr : ∀ key, e'.res key = e.res key)
    (ht : ∀ acc, acc ∈ e.terminated → acc ∈ e'.terminated)
    (hi : ∀ o, o ∈ e.issued → o ∈ e'.issued) : EnvMono e e' :=
  ⟨hn, fun key => by rw [hr key]; omega, fun key => by rw [hr key]; omega,
    fun key h => by rw [hr key]; exact ⟨h, rfl, rfl⟩, fun key h => by rw [hr key]; exact h, ht, hi⟩

private theorem EnvMono.refl (e : Env) : EnvMono e e :=
  .of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => h)

private theorem SnapOk.mono {e e' : Env} {db : Db} (h : SnapOk e db) (he : EnvMono e e') :
    SnapOk e' db where
  books := h.books
  noDupMachines := h.noDupMachines
  uniqueKey := h.uniqueKey
  row := fun m mr hm => by
    obtain ⟨h1, h2, h3⟩ := h.row m mr hm
    obtain ⟨k1, k2, k3⟩ := he.kept _ h1
    exact ⟨k1, h2.trans k2.symm, h3.trans k3.symm⟩
  meter := h.meter
  gap := fun m mr hm => by have := h.gap m mr hm; have := he.charged mr.key; omega
  gapNoRow := fun key hk => by have := h.gapNoRow key hk; have := he.charged key; omega
  fees := fun key => by have := h.fees key; have := he.fees key; omega
  unpaid := h.unpaid
  gone := fun m mr hm hg => he.stopped _ (h.gone m mr hm hg)
  terminated := fun acc ha => he.terminated acc (h.terminated acc ha)
  orders := fun p hp => he.issued _ (h.orders p hp)
  runway := h.runway.mono he.now

private theorem SnapOk.rate {e : Env} {db : Db} (h : SnapOk e db) (m : MachineId)
    (mr : MachineRecord) (hm : db.machines m = some mr) : 0 ≤ mr.providerRate :=
  (h.meter m mr hm).1

/-- A store that differs in none of what `SnapOk` reads, except books that posted more fees. -/
private theorem SnapOk.frame {e : Env} {db db' : Db} {key : ResourceKey} {f : Int}
    (h : SnapOk e db) (hp : Posted db.books db'.books key 0 f) (hf : 0 ≤ f)
    (hk : Unrecorded db key → db'.books.customerDebited key = 0)
    (hm : db'.machineList = db.machineList) (ho : db'.orders = db.orders)
    (hs : ∀ acc, db'.status acc = .terminated → db.status acc = .terminated)
    (hrun : RunwayOk e.now db') : SnapOk e db' where
  runway := hrun
  books := hp.wf
  noDupMachines := hm ▸ h.noDupMachines
  uniqueKey := by simpa only [Db.machines, hm] using h.uniqueKey
  row := by simpa only [Db.machines, hm] using h.row
  meter := by
    have : ∀ k, db'.books.usageComputed k = db.books.usageComputed k := fun k => by
      rw [hp.usage]; split <;> omega
    simpa only [Db.machines, hm, this] using h.meter
  gap := by simpa only [Db.machines, hm] using h.gap
  gapNoRow := by simpa only [Unrecorded, Db.machines, hm] using h.gapNoRow
  fees := fun k => by have := h.fees k; rw [hp.fees]; split <;> omega
  unpaid := fun k hu => by
    have hu' : Unrecorded db k := by simpa only [Unrecorded, Db.machines, hm] using hu
    by_cases he : k = key
    · subst he; exact hk hu'
    · rw [hp.paid k he]; exact h.unpaid k hu'
  gone := by simpa only [Db.machines, hm] using h.gone
  terminated := fun acc ha => h.terminated acc (hs acc ha)
  orders := ho ▸ h.orders

/-- The same with no posting at all. -/
private theorem SnapOk.frame₀ {e : Env} {db db' : Db} (h : SnapOk e db) (hb : BooksWf db'.books)
    (hp : db'.books.postings = db.books.postings) (hm : db'.machineList = db.machineList)
    (ho : db'.orders = db.orders)
    (hs : ∀ acc, db'.status acc = .terminated → db.status acc = .terminated)
    (hrun : RunwayOk e.now db') : SnapOk e db' :=
  h.frame (key := (⟨0⟩, ⟨0⟩)) (.of_same hb hp _) (Int.le_refl 0)
    (fun hu => by simpa only [Books.customerDebited, hp] using h.unpaid _ hu) hm ho hs hrun

theorem res_setRes (e : Env) (key key' : ResourceKey) (r : Resource) :
    (e.setRes key r).res key' = if key' = key then r else e.res key' := by
  simp only [Env.res, Env.setRes]
  by_cases h : key' = key
  · subst h; simp [assocGet_set_self]
  · simp [h, assocGet_set_other _ _ _ _ h]

/-- The counters of one resource are rewritten so that they still cover what this store has not
posted; nothing else about it changes. -/
private theorem SnapOk.recount {e e' : Env} {db : Db} {key : ResourceKey} {r : Resource}
    (h : SnapOk e db) (hr : ∀ k, e'.res k = if k = key then r else e.res k)
    (ht : e'.terminated = e.terminated) (hi : e'.issued = e.issued) (hnow : e'.now = e.now)
    (hsame : r.status = (e.res key).status ∧ r.rate = (e.res key).rate ∧
      r.startedAt = (e.res key).startedAt)
    (hgap : ∀ m mr, db.machines m = some mr → mr.key = key →
      r.billedSecs ≤ mr.meteredSecs + r.runUnmetered + r.outageUnmetered)
    (hno : Unrecorded db key → r.billedSecs ≤ r.runUnmetered + r.outageUnmetered)
    (hfee : (r.feesCharged : Int) ≤ db.books.feeComputed key + r.feesUnposted) : SnapOk e' db where
  books := h.books
  noDupMachines := h.noDupMachines
  uniqueKey := h.uniqueKey
  row := fun m mr hm => by
    have := h.row m mr hm
    rw [hr]; split
    · rename_i he; rw [he] at this; rw [hsame.1, hsame.2.1, hsame.2.2]; exact this
    · exact this
  meter := h.meter
  gap := fun m mr hm => by
    rw [hr]; split
    · rename_i he; exact hgap m mr hm he
    · exact h.gap m mr hm
  gapNoRow := fun k hk => by
    rw [hr]; split
    · rename_i he; exact hno (he ▸ hk)
    · exact h.gapNoRow k hk
  fees := fun k => by
    rw [hr]; split
    · rename_i he; rw [he]; exact hfee
    · exact h.fees k
  unpaid := h.unpaid
  gone := fun m mr hm hg => by
    have := h.gone m mr hm hg
    rw [hr]; split
    · rename_i he; rw [hsame.1, ← he]; exact this
    · exact this
  terminated := fun acc ha => ht ▸ h.terminated acc ha
  orders := fun p hp => hi ▸ h.orders p hp
  runway := hnow ▸ h.runway

/-- Replacing one row by another for the same resource. -/
private theorem machines_set {db db' : Db} {m : MachineId} {mr' : MachineRecord}
    (hl : db'.machineList = assocSet db.machineList m mr') (m' : MachineId) :
    db'.machines m' = if m' = m then some mr' else db.machines m' := by
  simp only [Db.machines, hl]
  by_cases h : m' = m
  · subst h; simp [assocGet_set_self]
  · simp [h, assocGet_set_other _ _ _ _ h]

/-- One row is written, new or replaced; every other row keeps its commitment. -/
private theorem RunwayOk.put {now : Nat} {db db' : Db} {m : MachineId} {mr' : MachineRecord}
    (h : RunwayOk now db) (hrate : ∀ m mr, db.machines m = some mr → 0 ≤ mr.providerRate)
    (hl : db'.machineList = assocSet db.machineList m mr')
    (hb : ∀ m₁ r₁, m₁ ≠ m → db.machines m₁ = some r₁ → RowBooks db.books db'.books m₁ r₁)
    (hmark : mr'.mark ≤ now)
    (hback : mr'.gone = false → now < mr'.runwayUntil → Funding db'.books m mr')
    (hspent : mr'.fencedBy ≠ none → mr'.secondsBought (db'.books.usable m mr') = 0)
    (hc : CreatesOk db') : RunwayOk now db' := by
  refine ⟨fun m₁ r₁ hm => ?_, fun m₁ r₁ hm hg hd => ?_, fun m₁ r₁ hm hf => ?_, hc⟩ <;>
    rw [machines_set hl] at hm <;> split at hm
  · cases hm; exact hmark
  · exact h.marked m₁ r₁ hm
  · rename_i he; cases hm; subst he; exact hback hg hd
  · rename_i he; exact (hb m₁ r₁ he hm).1 hg (h.backed m₁ r₁ hm hg hd)
  · rename_i he; cases hm; subst he; exact hspent hf
  · rename_i he
    have := secondsBought_mono (hrate m₁ r₁ hm) (hb m₁ r₁ he hm).2
    have := h.spent m₁ r₁ hm hf
    omega

private theorem unrecorded_of_set {db db' : Db} {m : MachineId} {mr mr' : MachineRecord}
    (hm : db.machines m = some mr) (hkey : mr'.key = mr.key)
    (hl : db'.machineList = assocSet db.machineList m mr') {key : ResourceKey}
    (hk : Unrecorded db' key) : Unrecorded db key := by
  intro m' r hr heq
  by_cases e' : m' = m
  · subst e'
    rw [hm] at hr; cases hr
    exact hk m' mr' (by rw [machines_set hl]; simp) (hkey.trans heq)
  · exact hk m' r (by rw [machines_set hl]; simp [e', hr]) heq

private theorem SnapOk.setRow {e : Env} {db db' : Db} {m : MachineId} {mr mr' : MachineRecord}
    (h : SnapOk e db) (hm : db.machines m = some mr) (hkey : mr'.key = mr.key)
    (hsame : mr'.providerRate = mr.providerRate ∧ mr'.billableFrom = mr.billableFrom)
    (hl : db'.machineList = assocSet db.machineList m mr') {u : Int}
    (hb : Posted db.books db'.books mr.key u 0)
    (hrow : 0 ≤ mr'.providerRate ∧ 0 ≤ mr'.roundingCredit ∧ mr'.roundingCredit < 1 ∧
      mr'.providerRate * (mr'.meteredSecs : Rat) + mr'.roundingCredit ≤
        (db'.books.usageComputed mr.key : Rat) + 1)
    (hmet : mr.meteredSecs ≤ mr'.meteredSecs)
    (hgone : mr'.gone = true → (e.res mr.key).status = .stopped)
    (hs : db'.statusList = db.statusList) (ho : db'.orders = db.orders)
    (hrun : RunwayOk e.now db') : SnapOk e db' where
  runway := hrun
  books := hb.wf
  noDupMachines := hl ▸ noDupKeys_set _ _ _ h.noDupMachines
  uniqueKey := by
    intro m₁ m₂ r₁ r₂ h₁ h₂ hk
    rw [machines_set hl] at h₁ h₂
    by_cases e₁ : m₁ = m <;> by_cases e₂ : m₂ = m <;> simp only [e₁, e₂, ite_true, ite_false] at h₁ h₂
    · exact e₁.trans e₂.symm
    · cases h₁
      exact e₁.trans (h.uniqueKey m m₂ mr r₂ hm h₂ (hkey ▸ hk))
    · cases h₂
      exact (h.uniqueKey m₁ m r₁ mr h₁ hm (hk.trans hkey)).trans e₂.symm
    · exact h.uniqueKey m₁ m₂ r₁ r₂ h₁ h₂ hk
  row := by
    intro m' r hr
    rw [machines_set hl] at hr
    by_cases e' : m' = m
    · simp only [e', ite_true, Option.some.injEq] at hr
      subst hr; rw [hkey, hsame.1, hsame.2]; exact h.row m mr hm
    · simp only [e', ite_false] at hr
      exact h.row m' r hr
  meter := by
    intro m' r hr
    rw [machines_set hl] at hr
    by_cases e' : m' = m
    · simp only [e', ite_true, Option.some.injEq] at hr
      subst hr; rw [hkey]; exact hrow
    · simp only [e', ite_false] at hr
      rw [hb.usage, if_neg (fun hk => e' (h.uniqueKey m' m r mr hr hm hk)), Int.add_zero]
      exact h.meter m' r hr
  gap := by
    intro m' r hr
    rw [machines_set hl] at hr
    by_cases e' : m' = m
    · simp only [e', ite_true, Option.some.injEq] at hr
      subst hr; rw [hkey]; have := h.gap m mr hm; omega
    · simp only [e', ite_false] at hr
      exact h.gap m' r hr
  gapNoRow := fun key hk => h.gapNoRow key (unrecorded_of_set hm hkey hl hk)
  fees := fun k => by have := h.fees k; rw [hb.fees]; split <;> omega
  unpaid := fun key hk => by
    have hk' := unrecorded_of_set hm hkey hl hk
    rw [hb.paid key (fun he => hk' m mr hm he.symm)]; exact h.unpaid key hk'
  gone := by
    intro m' r hr hg
    rw [machines_set hl] at hr
    by_cases e' : m' = m
    · simp only [e', ite_true, Option.some.injEq] at hr
      subst hr; rw [hkey]; exact hgone hg
    · simp only [e', ite_false] at hr
      exact h.gone m' r hr hg
  terminated := by
    intro acc ha
    exact h.terminated acc (by simpa only [Db.status, hs] using ha)
  orders := ho ▸ h.orders

private theorem noRowFor_iff {db : Db} {key : ResourceKey} (h : noRowFor db key = true)
    {m : MachineId} {mr : MachineRecord} (hm : db.machines m = some mr) : mr.key ≠ key := by
  simp only [noRowFor, List.all_eq_true, decide_eq_true_eq] at h
  exact h (m, mr) (assocGet_mem hm)

/-- A new row for a resource that had none. -/
private theorem SnapOk.addRow {e : Env} {db db' : Db} {m : MachineId} {mr : MachineRecord}
    (h : SnapOk e db) (hm : db.machines m = none) (hno : noRowFor db mr.key = true)
    (hl : db'.machineList = assocSet db.machineList m mr) {f : Int} (hf : 0 ≤ f)
    (hb : Posted db.books db'.books mr.key 0 f) (ho : db'.orders = db.orders)
    (hrow : (e.res mr.key).status ≠ .absent ∧ mr.providerRate = (e.res mr.key).rate ∧
      mr.billableFrom = (e.res mr.key).startedAt)
    (hs : db'.statusList = db.statusList) (hz : mr.meteredSecs = 0) (hg : mr.gone = false)
    (hr : 0 ≤ mr.providerRate ∧ 0 ≤ mr.roundingCredit ∧ mr.roundingCredit < 1)
    (hrun : RunwayOk e.now db') : SnapOk e db' where
  runway := hrun
  books := hb.wf
  noDupMachines := hl ▸ noDupKeys_set _ _ _ h.noDupMachines
  uniqueKey := by
    intro m₁ m₂ r₁ r₂ h₁ h₂ hk
    rw [machines_set hl] at h₁ h₂
    by_cases e₁ : m₁ = m <;> by_cases e₂ : m₂ = m <;> simp only [e₁, e₂, ite_true, ite_false] at h₁ h₂
    · exact e₁.trans e₂.symm
    · cases h₁; exact absurd hk.symm (noRowFor_iff hno h₂)
    · cases h₂; exact absurd hk (noRowFor_iff hno h₁)
    · exact h.uniqueKey m₁ m₂ r₁ r₂ h₁ h₂ hk
  row := by
    intro m' r hr'
    rw [machines_set hl] at hr'
    by_cases e' : m' = m
    · simp only [e', ite_true, Option.some.injEq] at hr'
      subst hr'; exact hrow
    · simp only [e', ite_false] at hr'
      exact h.row m' r hr'
  meter := by
    intro m' r hr'
    rw [machines_set hl] at hr'
    by_cases e' : m' = m
    · simp only [e', ite_true, Option.some.injEq] at hr'
      subst hr'
      refine ⟨hr.1, hr.2.1, hr.2.2, ?_⟩
      have hu := rat_intCast_nonneg (usageComputed_nonneg hb.wf mr.key)
      have h0 : ((0 : Nat) : Rat) = 0 := rfl
      have := hr.2.2
      rw [hz, h0]
      grind
    · simp only [e', ite_false] at hr'
      rw [hb.usage]; split <;> (rw [Int.add_zero]; exact h.meter m' r hr')
  gap := by
    intro m' r hr'
    rw [machines_set hl] at hr'
    by_cases e' : m' = m
    · simp only [e', ite_true, Option.some.injEq] at hr'
      subst hr'
      have := h.gapNoRow mr.key (fun _ _ hx => noRowFor_iff hno hx)
      omega
    · simp only [e', ite_false] at hr'
      exact h.gap m' r hr'
  gapNoRow := by
    intro key hk
    refine h.gapNoRow key (fun m' r hr' => ?_)
    have hne : m' ≠ m := by intro e'; subst e'; rw [hm] at hr'; cases hr'
    exact hk m' r (by rw [machines_set hl]; simp [hne, hr'])
  fees := fun k => by have := h.fees k; rw [hb.fees]; split <;> omega
  unpaid := by
    intro key hk
    have hne : key ≠ mr.key := fun he => hk m mr (by rw [machines_set hl]; simp) he.symm
    rw [hb.paid key hne]
    refine h.unpaid key (fun m' r hr' => ?_)
    have hne : m' ≠ m := by intro e'; subst e'; rw [hm] at hr'; cases hr'
    exact hk m' r (by rw [machines_set hl]; simp [hne, hr'])
  gone := by
    intro m' r hr' hg'
    rw [machines_set hl] at hr'
    by_cases e' : m' = m
    · simp only [e', ite_true, Option.some.injEq] at hr'
      subst hr'; rw [hg] at hg'; cases hg'
    · simp only [e', ite_false] at hr'
      exact h.gone m' r hr' hg'
  terminated := by
    intro acc ha
    exact h.terminated acc (by simpa only [Db.status, hs] using ha)
  orders := ho ▸ h.orders

/-! ## Commits -/

/-- What an effect owes the invariant. `old` covers the prefixes an unacknowledged commit leaves
promotable; an acknowledged one leaves only its own. -/
structure EffectOk (s : SystemState) (eff : Effect) (acked : Bool) : Prop where
  snap       : SnapOk eff.env eff.db
  old        : acked = false → EnvMono s.env eff.env
  world      : EnvOk eff.env
  rows       : Keeps s.db eff.db
  sends      : eff.env.cancelsSent = s.env.cancelsSent
  covered    : ∀ key, (eff.env.res key).status = .billing →
    Covered eff.db key ∨ IncidentAlarmActive eff.db
  passed     : ∀ inc, eff.db.incident = some inc → inc.closedAt = none →
    ∀ key, key.1 ∈ inc.secondPass → (eff.env.res key).status = .billing → Covered eff.db key

private theorem Keeps.refl (db : Db) : Keeps db db :=
  ⟨fun _ mr h => ⟨mr, h, rfl⟩, fun _ _ h => h, fun _ h => h⟩

private theorem Resolved.keep {db db' : Db} (hd : db'.dispatched = db.dispatched)
    (hu : ∀ r ∈ db'.unresolved, r ∈ db.unresolved) (o : OperationId) (h : Resolved db o) :
    Resolved db' o := ⟨hd ▸ h.1, fun r hr => h.2 r (hu r hr)⟩

/-- Neither rows nor episodes moved. -/
private theorem Keeps.same {db db' : Db} (h : db'.machineList = db.machineList)
    (he : db'.episodeList = db.episodeList) (hr : ∀ o, Resolved db o → Resolved db' o) :
    Keeps db db' :=
  ⟨fun _ mr hm => ⟨mr, by simpa only [Db.machines, h] using hm, rfl⟩,
    fun _ _ hh => by simpa only [Held, Db.machines, h, he] using hh, hr⟩

private theorem Keeps.trans {a b c : Db} (h₁ : Keeps a b) (h₂ : Keeps b c) : Keeps a c :=
  ⟨fun m mr hm => by
    obtain ⟨r₁, k₁, e₁⟩ := h₁.rows m mr hm
    obtain ⟨r₂, k₂, e₂⟩ := h₂.rows m r₁ k₁
    exact ⟨r₂, k₂, e₂.trans e₁⟩,
    fun e m h => h₂.held e m (h₁.held e m h), fun o h => h₂.resolved o (h₁.resolved o h)⟩

/-- One row was replaced; what became of the cancellations is the caller's to say. -/
private theorem Keeps.setWith {db db' : Db} {m : MachineId} {mr mr' : MachineRecord}
    (hm : db.machines m = some mr) (hkey : mr'.key = mr.key)
    (hl : db'.machineList = assocSet db.machineList m mr')
    (hh : ∀ eid m, Held db eid m → Held db' eid m) (hr : ∀ o, Resolved db o → Resolved db' o) :
    Keeps db db' := by
  refine ⟨fun m' r hr => ?_, hh, hr⟩
  by_cases e' : m' = m
  · subst e'
    rw [hm] at hr; cases hr
    exact ⟨mr', by rw [machines_set hl]; simp, hkey⟩
  · exact ⟨r, by rw [machines_set hl]; simp [e', hr], rfl⟩

/-- One row was replaced with its fence as it was. -/
private theorem Keeps.set {db db' : Db} {m : MachineId} {mr mr' : MachineRecord}
    (hm : db.machines m = some mr) (hkey : mr'.key = mr.key) (hf : mr'.fencedBy = mr.fencedBy)
    (hl : db'.machineList = assocSet db.machineList m mr') (he : db'.episodeList = db.episodeList)
    (hr : ∀ o, Resolved db o → Resolved db' o) : Keeps db db' := by
  refine .setWith hm hkey hl (fun eid m' ⟨ep, h1, h2, h3⟩ => ⟨ep, he ▸ h1, h2, ?_⟩) hr
  refine h3.imp_right (fun ⟨ho, r, hr, hfr⟩ => ⟨ho, ?_⟩)
  by_cases e' : m' = m
  · subst e'
    rw [hm] at hr; cases hr
    exact ⟨mr', by rw [machines_set hl]; simp, hf.trans hfr⟩
  · exact ⟨r, by rw [machines_set hl]; simp [e', hr], hfr⟩

/-- A row was added, and perhaps an episode under an unused id. -/
private theorem Keeps.add {db db' : Db} {m : MachineId} {mr : MachineRecord}
    (hm : db.machines m = none) (hl : db'.machineList = assocSet db.machineList m mr)
    (he : ∀ eid ep, assocGet db.episodeList eid = some ep →
      assocGet db'.episodeList eid = some ep)
    (hr : ∀ o, Resolved db o → Resolved db' o) : Keeps db db' := by
  have hrow : ∀ m' r, db.machines m' = some r → db'.machines m' = some r := fun m' r hr => by
    have hne : m' ≠ m := by intro e'; subst e'; rw [hm] at hr; cases hr
    rw [machines_set hl]; simp [hne, hr]
  exact ⟨fun m' r hr => ⟨r, hrow m' r hr, rfl⟩, fun eid m' ⟨ep, h1, h2, h3⟩ =>
    ⟨ep, he eid ep h1, h2, h3.imp_right (fun ⟨ho, r, hr, hfr⟩ => ⟨ho, r, hrow m' r hr, hfr⟩)⟩, hr⟩

private theorem commit_wf {s : SystemState} {eff : Effect} {acked : Bool} {running : Bool}
    (hold : acked = false → ∀ n, Retains s n → SnapOk eff.env (snapAt s.base s.wal n))
    (hacks : ∀ ack ∈ s.acks, WalHistory.CommitAt s.history ack.index ack.commit)
    (hrows : ∀ i j, i ≤ j → j ≤ s.wal.length →
      Keeps (snapAt s.base s.wal i) (snapAt s.base s.wal j))
    (hsent : ∀ p ∈ s.env.cancelsSent, ∀ n, Retains s n → Held (snapAt s.base s.wal n) p.1 p.2)
    (h : EffectOk s eff acked) (hrun : running = false → IncidentAlarmActive eff.db) :
    StateWf { commit s eff acked with running := running } := by
  have hdb : SystemState.db { commit s eff acked with running := running } = eff.db :=
    db_commit s eff acked
  refine ⟨?_, ?_, h.world, ?_, ?_, ?_, ?_, ?_⟩
  · intro n hn
    obtain ⟨hle, hret⟩ := hn
    simp only [commit, List.length_append, List.length_cons, List.length_nil] at hle hret ⊢
    by_cases hlast : n = s.wal.length + 1
    · subst hlast
      rw [snapAt_last]; exact h.snap
    · have hn' : n ≤ s.wal.length := by omega
      rw [snapAt_append hn']
      cases hack : acked with
      | true =>
        have := hret ⟨⟨s.nextToken⟩, s.wal.length, acked⟩ (by simp) hack
        dsimp only at this
        omega
      | false =>
        exact hold hack n ⟨hn', fun ack ha hr => hret ack (List.mem_append_left _ ha) hr⟩
  · intro ack ha
    simp only [commit, SystemState.history, List.map_append, List.map_cons, List.map_nil,
      List.mem_append, List.mem_singleton] at ha ⊢
    rcases ha with ha | rfl
    · have := hacks ack ha
      unfold WalHistory.CommitAt at this ⊢
      rw [List.getElem?_append_left]
      · exact this
      · exact (List.getElem?_eq_some_iff.mp this).1
    · simp [WalHistory.CommitAt]
  · intro i j hij hj
    simp only [commit, List.length_append, List.length_cons, List.length_nil] at hj ⊢
    by_cases hlast : j = s.wal.length + 1
    · subst hlast
      rw [snapAt_last]
      by_cases hi : i = s.wal.length + 1
      · subst hi; rw [snapAt_last]; exact .refl _
      · rw [snapAt_append (by omega)]
        exact (hrows i s.wal.length (by omega) (Nat.le_refl _)).trans h.rows
    · rw [snapAt_append (by omega), snapAt_append (by omega)]
      exact hrows i j hij (by omega)
  · intro p hp n hn
    have hp : p ∈ s.env.cancelsSent := h.sends ▸ hp
    obtain ⟨hle, hret⟩ := hn
    simp only [commit, List.length_append, List.length_cons, List.length_nil] at hle hret ⊢
    by_cases hlast : n = s.wal.length + 1
    · subst hlast
      rw [snapAt_last]; exact h.rows.held _ _ (hsent p hp _ (retains_live hacks))
    · rw [snapAt_append (by omega)]
      exact hsent p hp n ⟨by omega, fun ack ha hr => hret ack (List.mem_append_left _ ha) hr⟩
  · rw [hdb]; exact h.covered
  · rw [hdb]; exact h.passed
  · rw [hdb]; exact hrun

/-- An effect that starts no billing, loses no record and does not close the incident. -/
private theorem EffectOk.of {s : SystemState} {eff : Effect} {acked : Bool} (hwf : StateWf s)
    (hsnap : SnapOk eff.env eff.db) (hold : acked = false → EnvMono s.env eff.env)
    (hworld : EnvOk eff.env)
    (hbill : ∀ key, (eff.env.res key).status = .billing → (s.env.res key).status = .billing)
    (hrows : Keeps s.db eff.db) (hsends : eff.env.cancelsSent = s.env.cancelsSent)
    (hcov : ∀ key, (eff.env.res key).status = .billing → Covered s.db key → Covered eff.db key)
    (halarm : IncidentAlarmActive s.db → IncidentAlarmActive eff.db)
    (hinc : ∀ inc', eff.db.incident = some inc' → inc'.closedAt = none →
      ∃ inc, s.db.incident = some inc ∧ inc.closedAt = none ∧ inc'.secondPass = inc.secondPass) :
    EffectOk s eff acked where
  snap := hsnap
  old := hold
  world := hworld
  rows := hrows
  sends := hsends
  covered := fun key hb => (hwf.covered key (hbill key hb)).imp (hcov key hb) halarm
  passed := fun inc' hi hc key hk hb => by
    obtain ⟨inc, h1, h2, h3⟩ := hinc inc' hi hc
    exact hcov key hb (hwf.passed inc h1 h2 key (h3 ▸ hk) (hbill key hb))

/-- The same with the world untouched and the incident row untouched. -/
private theorem EffectOk.store {s : SystemState} {db : Db} {acked : Bool} {d : List AccountId}
    (hwf : StateWf s) (hsnap : SnapOk s.env db) (hrows : Keeps s.db db)
    (hcov : ∀ key, (s.env.res key).status = .billing → Covered s.db key → Covered db key)
    (hinc : db.incident = s.db.incident) :
    EffectOk s { env := s.env, db := db, dispatched := d } acked :=
  .of hwf hsnap (fun _ => .refl _) hwf.world (fun _ h => h) hrows rfl hcov
    (fun h => by simpa only [IncidentAlarmActive, hinc] using h)
    (fun inc' hi hc => ⟨inc', hinc ▸ hi, hc, rfl⟩)

/-- The world changed outside every resource. -/
private theorem EnvOk.aside {e e' : Env} (h : EnvOk e) (hr : ∀ key, e'.res key = e.res key)
    (ht : e'.terminated = e.terminated) (hn : e'.now = e.now)
    (hc : ∀ acc, (e.credentialOf acc).isSome = true → (e'.credentialOf acc).isSome = true) :
    EnvOk e' where
  ended := fun key hk => by rw [hr]; exact h.ended key (ht ▸ hk)
  configured := fun key hb => hc _ (h.configured key (hr key ▸ hb))
  idle := fun key hk => by rw [hr] at hk ⊢; exact h.idle key hk
  rated := fun key hk => by rw [hr] at hk ⊢; exact h.rated key hk
  clock := fun key hk => by rw [hr] at hk ⊢; rw [hn]; exact h.clock key hk
  past := fun key hk => by rw [hr] at hk ⊢; rw [hn]; exact h.past key hk

/-- Accepting a credential touches nothing the invariant reads. -/
private theorem accept_eq (e : Env) (acc : AccountId) : ∃ l, e.accept acc = { e with accepted := l } := by
  unfold Env.accept
  split
  · exact ⟨e.accepted, rfl⟩
  · exact ⟨_, rfl⟩

private theorem EffectOk.accept {s : SystemState} {eff : Effect} {acked : Bool} (acc : AccountId)
    (h : EffectOk s eff acked) : EffectOk s { eff with env := eff.env.accept acc } acked := by
  obtain ⟨l, hl⟩ := accept_eq eff.env acc
  rw [hl]
  exact {
    snap := h.snap.mono (.of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => h))
    old := fun ha => by
      have := h.old ha
      exact ⟨this.now, this.charged, this.fees, this.kept, this.stopped, this.terminated, this.issued⟩
    world := h.world.aside (fun _ => rfl) rfl rfl (fun _ h => h)
    rows := h.rows
    sends := h.sends
    covered := h.covered
    passed := h.passed }

/-- Counters of one ordered resource were rewritten; its status, rate, start and billed time stand. -/
private theorem EnvOk.recount {e : Env} {key : ResourceKey} {r : Resource} (h : EnvOk e)
    (hs : (e.res key).status ≠ .absent)
    (hsame : r.status = (e.res key).status ∧ r.rate = (e.res key).rate ∧
      r.startedAt = (e.res key).startedAt ∧ r.billedSecs = (e.res key).billedSecs) :
    EnvOk (e.setRes key r) := by
  obtain ⟨h1, h2, h3, h4⟩ := hsame
  refine ⟨fun k hk => ?_, fun k => ?_, fun k => ?_, fun k => ?_, fun k => ?_, fun k => ?_⟩ <;>
    rw [res_setRes] <;> split
  · rename_i he; subst he; rw [h1]; exact h.ended k hk
  · exact h.ended k hk
  · rename_i he; subst he; rw [h1]; exact h.configured k
  · exact h.configured k
  · rw [h1]; exact fun hk => absurd hk hs
  · exact h.idle k
  · rename_i he; subst he; rw [h1, h2]; exact h.rated k
  · exact h.rated k
  · rename_i he; subst he; rw [h1, h3, h4]; exact h.clock k
  · exact h.clock k
  · rename_i he; subst he; rw [h1, h3, h4]; exact h.past k
  · exact h.past k

private theorem covered_setRow {db db' : Db} {m : MachineId} {mr mr' : MachineRecord}
    (hm : db.machines m = some mr) (hkey : mr'.key = mr.key)
    (hl : db'.machineList = assocSet db.machineList m mr') (hu : db'.unresolved = db.unresolved)
    (hr : db'.reports = db.reports) {key : ResourceKey} (h : Covered db key) : Covered db' key := by
  rcases h with ⟨m', r, h1, h2⟩ | h | h
  · by_cases e' : m' = m
    · subst e'
      rw [hm] at h1; cases h1
      exact .inl ⟨m', mr', by rw [machines_set hl]; simp, hkey.trans h2⟩
    · exact .inl ⟨m', r, by rw [machines_set hl]; simp [e', h1], h2⟩
  · exact .inr (.inl (by simpa only [Db.Awaits, hu] using h))
  · exact .inr (.inr (hr ▸ h))

/-! ## Each command keeps the invariant -/

private theorem onBooks_ok {s : SystemState} {eff : Effect} {acked : Bool} {ob : Option Books}
    (hwf : StateWf s) (h : onBooks s ob = some eff)
    (hb : ∀ b, ob = some b → (BooksWf b ∧ b.postings = s.db.books.postings) ∧
      ∀ m mr, s.db.machines m = some mr → RowBooks s.db.books b m mr) :
    EffectOk s eff acked := by
  cases ob with
  | none => simp [onBooks] at h
  | some b =>
    simp only [onBooks, Option.map_some, Option.some.injEq] at h
    subst h
    obtain ⟨⟨h1, h2⟩, h3⟩ := hb b rfl
    exact .store hwf (hwf.live.frame₀ h1 h2 rfl rfl (fun _ h => h)
      (hwf.live.runway.frame hwf.live.rate rfl h3 hwf.live.runway.creates))
      (.same rfl rfl (fun _ h => h)) (fun _ _ h => h) rfl

private theorem cmdOpen_ok {s : SystemState} {eff : Effect} {acked : Bool} {tid : TenantId}
    {m : MachineId} {order : OperationId} {acc : AccountId} {purpose : CommitmentPurpose}
    {amount : Int} (hwf : StateWf s)
    (h : cmdOpen current s tid m order acc purpose amount = some eff) : EffectOk s eff acked := by
  unfold cmdOpen at h
  split at h
  · cases h
  · rename_i hno
    cases hb : bookOpen current s.db.books tid m order acc purpose amount with
    | none => simp [hb] at h
    | some b =>
      simp only [hb, Option.map_some, Option.some.injEq] at h
      subst h
      obtain ⟨h1, h2⟩ := bookOpen_wf hwf.live.books hb
      obtain ⟨c0, c1, c2⟩ := bookOpen_commitment hb
      have hmono : EnvMono s.env { s.env with issued := order :: s.env.issued } :=
        .of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => List.mem_cons_of_mem _ h)
      have hrow : ∀ m' mr, s.db.machines m' = some mr → RowBooks s.db.books b m' mr := by
        intro m' mr hm'
        by_cases he : m' = m ∧ mr.tenant = tid
        · obtain ⟨rfl, rfl⟩ := he
          have hnf : ¬Funding s.db.books m' mr := fun ⟨c, hc, _⟩ => by rw [c0] at hc; cases hc
          have hnf' : ¬Funding b m' mr := fun ⟨c, hc, hf⟩ => by
            rw [c1] at hc; cases hc
            rcases hf.2 with hf | hf
            · exact hno (.inr (.inr ⟨hf.1, by rw [hm']; simp⟩))
            · exact hno (.inr (.inl hf))
          exact ⟨fun _ h => absurd h hnf, by
            rw [usable_unfunded hnf, usable_unfunded hnf']; exact Int.le_refl 0⟩
        · refine .of_eq (c2 _ _ ?_)
          by_cases hm : m' = m
          · exact .inr (fun ht => he ⟨hm, ht⟩)
          · exact .inl hm
      have hl := hwf.live.mono hmono
      have hs := hl.frame₀ (db' := { s.db with books := b }) h1 h2 rfl rfl
        (fun _ h => h) (hl.runway.frame hl.rate rfl hrow hl.runway.creates)
      refine .of hwf { hs with orders := fun p hp => ?_, runway := hs.runway.same rfl rfl rfl rfl }
        (fun _ => hmono)
        (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h)) (fun _ h => h)
        (.same rfl rfl (fun _ h => h)) rfl
        (fun _ _ h => h) (fun h => h) (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
      rcases List.mem_cons.mp hp with rfl | hp
      · exact List.mem_cons_self
      · exact hs.orders p hp

/-- A row whose date was derived again from the books the same commit leaves. -/
private theorem snap_rederived {e : Env} {db db' : Db} {m : MachineId} {mr : MachineRecord}
    (h : SnapOk e db) (hm : db.machines m = some mr) (hw : BooksWf db'.books)
    (hp : db'.books.postings = db.books.postings)
    (hl : db'.machineList = assocSet db.machineList m (mr.rederived e.now db'.books m))
    (hb : ∀ m₁ r₁, m₁ ≠ m → db.machines m₁ = some r₁ → RowBooks db.books db'.books m₁ r₁)
    (hf : mr.fencedBy ≠ none → db'.books = db.books)
    (hs : db'.statusList = db.statusList) (ho : db'.orders = db.orders) (hc : CreatesOk db') :
    SnapOk e db' := by
  obtain ⟨h1, h2, h3, h4⟩ := h.meter m mr hm
  refine h.setRow (mr' := mr.rederived e.now db'.books m) hm rfl ⟨rfl, rfl⟩ hl
    (.of_same hw hp _) ⟨h1, h2, h3, ?_⟩ (Nat.le_refl _) (h.gone m mr hm) hs ho
    (h.runway.put h.rate hl hb (h.runway.marked m mr hm)
      (fun _ hd => funding_of_derived (mr := mr) (h.runway.marked m mr hm) hd)
      (fun hfe => ?_) hc)
  · have : db'.books.usageComputed mr.key = db.books.usageComputed mr.key := by
      simp only [Books.usageComputed, hp]
    rw [this]; exact h4
  · have := h.runway.spent m mr hm hfe
    rw [hf hfe]; exact this

private theorem cmdExtend_ok {s : SystemState} {eff : Effect} {acked : Bool} {tid : TenantId}
    {m : MachineId} {amount : Int} (hwf : StateWf s) (h : cmdExtend s tid m amount = some eff) :
    EffectOk s eff acked := by
  unfold cmdExtend at h
  split at h
  · cases h
  · rename_i mr hm
    split at h
    · rename_i hc
      obtain ⟨b, hb, rfl⟩ := Option.map_eq_some_iff.mp h
      obtain ⟨h1, h2⟩ := bookExtend_wf hwf.live.books hb
      obtain ⟨_, _, c2⟩ := bookExtend_commitment hb
      have hcov : ∀ k, Covered s.db k → Covered { s.db with
          books := b
          machineList := assocSet s.db.machineList m (mr.rederived s.env.now b m) } k := fun k h =>
        covered_setRow (db' := { s.db with
          books := b
          machineList := assocSet s.db.machineList m (mr.rederived s.env.now b m) })
          (mr' := mr.rederived s.env.now b m) hm rfl rfl rfl rfl h
      refine .store hwf (snap_rederived hwf.live hm h1 h2 rfl
          (fun m₁ r₁ hne _ => .of_eq (c2 _ _ (.inl hne)))
          (fun hf => absurd hc.1.2.2.1 hf) rfl rfl hwf.live.runway.creates)
        (.set (mr' := mr.rederived s.env.now b m) hm rfl rfl rfl rfl (fun _ h => h))
        (fun k _ => hcov k) rfl
    · cases h

private theorem cmdOpenRunway_ok {s : SystemState} {eff : Effect} {acked : Bool} {tid : TenantId}
    {m : MachineId} {order : OperationId} {amount : Int} (hwf : StateWf s)
    (h : cmdOpenRunway current s tid m order amount = some eff) : EffectOk s eff acked := by
  unfold cmdOpenRunway at h
  split at h
  · cases h
  · rename_i mr hm
    split at h
    · rename_i hc
      obtain ⟨b, hb, rfl⟩ := Option.map_eq_some_iff.mp h
      obtain ⟨h1, h2⟩ := bookOpen_wf hwf.live.books hb
      obtain ⟨_, _, c2⟩ := bookOpen_commitment hb
      have hmono : EnvMono s.env { s.env with issued := order :: s.env.issued } :=
        .of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => List.mem_cons_of_mem _ h)
      have hs := snap_rederived (hwf.live.mono hmono) (db' := { s.db with
          books := b
          machineList := assocSet s.db.machineList m (mr.rederived s.env.now b m) }) hm h1 h2 rfl
        (fun m₁ r₁ hne _ => .of_eq (c2 _ _ (.inl hne)))
        (fun hf => absurd hc.1.2.2.1 hf) rfl rfl hwf.live.runway.creates
      refine .of hwf { hs with orders := fun p hp => ?_, runway := hs.runway.same rfl rfl rfl rfl }
        (fun _ => hmono) (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h)) (fun _ h => h)
        (.set (mr' := mr.rederived s.env.now b m) hm rfl rfl rfl rfl (fun _ h => h)) rfl
        (fun k _ h => covered_setRow (db' := { s.db with
            books := b
            orders := (order, ⟨tid, m, mr.key.1, .extension⟩) :: s.db.orders
            machineList := assocSet s.db.machineList m (mr.rederived s.env.now b m) })
          (mr' := mr.rederived s.env.now b m) hm rfl rfl rfl rfl h)
        (fun h => h) (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
      rcases List.mem_cons.mp hp with rfl | hp
      · exact List.mem_cons_self
      · exact hs.orders p hp
    · cases h

private theorem release_rows {b b' : Books} {tid : TenantId} {m : MachineId} {c : Commitment}
    (hwf : BooksWf b) (hc : b.commitment tid m = some c) (h : bookRelease b tid m = some b')
    {m' : MachineId} {mr : MachineRecord}
    (hf : m' = m → mr.tenant = tid → c.Funds mr → mr.gone = true) : RowBooks b b' m' mr := by
  obtain ⟨c1, c2⟩ := bookRelease_commitment hwf h
  by_cases he : m' = m ∧ mr.tenant = tid
  · obtain ⟨rfl, rfl⟩ := he
    refine ⟨fun hg ⟨c', hc', hf'⟩ => ?_, ?_⟩
    · rw [hc] at hc'; cases hc'
      rw [hf rfl rfl hf'] at hg; cases hg
    · rw [usable_unfunded (b := b') (fun ⟨c', hc', _⟩ => by rw [c1] at hc'; cases hc')]
      exact usable_nonneg hwf _ _
  · refine .of_eq (c2 _ _ ?_)
    by_cases hm : m' = m
    · exact .inr (fun ht => he ⟨hm, ht⟩)
    · exact .inl hm

private theorem cmdRelease_ok {s : SystemState} {eff : Effect} {acked : Bool} {tid : TenantId}
    {m : MachineId} (hwf : StateWf s) (h : cmdRelease s tid m = some eff) :
    EffectOk s eff acked := by
  unfold cmdRelease at h
  split at h
  · cases h
  · rename_i c hc
    split at h
    · rename_i hr
      refine onBooks_ok hwf h (fun b hb => ⟨bookRelease_wf hwf.live.books hb, fun m' mr hm' => ?_⟩)
      exact release_rows hwf.live.books hc hb
        (fun he ht hf => (hr.2 mr (he ▸ hm') ht hf).1)
    · cases h

private theorem cmdFee_ok {s : SystemState} {eff : Effect} {acked : Bool} {order : OperationId}
    {amount : Nat} (hwf : StateWf s) (h : cmdFee current s acked order amount = some eff) :
    EffectOk s eff acked := by
  unfold cmdFee at h
  split at h
  · cases h
  · rename_i o _
    split at h
    · cases h
    · rename_i mr hm
      split at h
      · cases hb : bookDebit current s.db.books ⟨o.tenant, o.machine, order, mr.key, .operationFee⟩
            amount with
        | none => simp [hb] at h
        | some b =>
          simp only [hb, Option.map_some, Option.some.injEq] at h
          subst h
          have hl := hwf.live
          obtain ⟨hw, _, _, hps⟩ := bookDebit_wf hl.books (Int.natCast_nonneg _) hb
          have hp : Posted s.db.books b mr.key 0 amount := .fee hw hps rfl (by simp)
          have habs := (hl.row _ mr hm).1
          have hs : SnapOk s.env { s.db with books := b } :=
            hl.frame hp (Int.natCast_nonneg _) (fun hu => absurd rfl (hu _ mr hm)) rfl rfl
              (fun _ h => h) (hl.runway.frame hl.rate rfl
                (fun m mr _ => (bookDebit_shrinks hl.books (Int.natCast_nonneg _) hb).row m mr)
                hl.runway.creates)
          have hbill : ∀ k, ((s.env.setRes mr.key ((s.env.res mr.key).charge amount acked)).res
              k).status = (s.env.res k).status := by
            intro k; rw [res_setRes]; split
            · rename_i he; rw [he]; rfl
            · rfl
          refine .of hwf (hs.recount (fun k => res_setRes _ _ _ _) rfl rfl rfl ⟨rfl, rfl, rfl⟩
              (fun m' r hr hk => ?_) (fun hu => absurd rfl (hu _ mr hm)) ?_) (fun ha => ?_)
            (hwf.world.recount habs ⟨rfl, rfl, rfl, rfl⟩) (fun k hk => hbill k ▸ hk)
            (.same rfl rfl (fun _ h => h)) rfl (fun _ _ h => h) (fun h => h) (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
          · have := hl.gap m' r hr; rw [hk] at this; exact this
          · have := hl.fees mr.key
            have := hp.fees mr.key
            simp only [Resource.charge, if_true] at this ⊢
            cases acked <;> simp <;> omega
          · subst ha
            refine ⟨Nat.le_refl _, fun k => ?_, fun k => ?_, fun k hk => ?_, fun k hk => ?_,
              fun _ h => h, fun _ h => h⟩ <;> dsimp only <;> rw [res_setRes] <;> split
            · rename_i he; rw [he]; simp only [Resource.charge]; omega
            · omega
            · rename_i he; rw [he]; simp [Resource.charge]; omega
            · omega
            · rename_i he; rw [he] at hk ⊢; exact ⟨hk, rfl, rfl⟩
            · exact ⟨hk, rfl, rfl⟩
            · rename_i he; rw [he] at hk; exact hk
            · exact hk
      · cases h

private theorem cmdMeter_ok {s : SystemState} {eff : Effect} {acked : Bool} {m : MachineId}
    {dt : Nat} (hwf : StateWf s) (h : cmdMeter current s acked m dt = some eff) :
    EffectOk s eff acked := by
  unfold cmdMeter at h
  split at h
  · cases h
  · rename_i mr hm
    split at h
    · rename_i hdt
      split at h
      · cases h
      · rename_i b hb
        cases h
        have hl := hwf.live
        obtain ⟨hr0, hc0, hc1, hbound⟩ := hl.meter m mr hm
        have hx : 0 ≤ mr.providerRate * (dt : Rat) := Rat.mul_nonneg hr0 (rat_natCast_nonneg dt)
        obtain ⟨hbw, customer, paired, hps⟩ :=
          bookDebit_wf hl.books (Meter.postedDebit_nonneg _ _ hx hc1) hb
        have hsh := bookDebit_shrinks hl.books (Meter.postedDebit_nonneg _ _ hx hc1) hb
        have hcred : Meter.nextCredit (mr.providerRate * (dt : Rat)) mr.roundingCredit =
            mr.roundingCredit +
              ((Meter.postedDebit (mr.providerRate * (dt : Rat)) mr.roundingCredit : Int) : Rat) -
              mr.providerRate * (dt : Rat) := rfl
        have hp : Posted s.db.books b mr.key
            (Meter.postedDebit (mr.providerRate * (dt : Rat)) mr.roundingCredit) 0 := by
          simpa [MachineRecord.usage] using Posted.of_cons hbw hps
        have husage : b.usageComputed mr.key = s.db.books.usageComputed mr.key +
            Meter.postedDebit (mr.providerRate * (dt : Rat)) mr.roundingCredit := by
          simpa using hp.usage mr.key
        let mr' : MachineRecord := { mr with
          meteredSecs := mr.meteredSecs + dt
          roundingCredit := Meter.nextCredit (mr.providerRate * (dt : Rat)) mr.roundingCredit }
        have hset : SnapOk s.env { s.db with
            books := b, machineList := assocSet s.db.machineList m mr' } := by
          refine hl.setRow (mr' := mr') hm rfl ⟨rfl, rfl⟩ rfl hp ⟨hr0, Meter.nextCredit_nonneg _ _,
            Meter.nextCredit_lt_one _ _, ?_⟩ (Nat.le_add_right _ _) (hl.gone m mr hm) rfl rfl
            (hl.runway.put (mr' := mr') hl.rate rfl (fun m₁ r₁ _ _ => hsh.row m₁ r₁) ?_
              (fun hg hd => (hsh.row m mr).1 hg (hl.runway.backed m mr hm hg hd)) (fun hf => ?_)
              hl.runway.creates)
          · dsimp only [mr']
            rw [husage, Rat.intCast_add, rat_natCast_add, hcred]
            grind
          · have h1 := hl.runway.marked m mr hm
            obtain ⟨h2, _, h3⟩ := hl.row m mr hm
            have h4 := hwf.world.past _ h2
            have h5 := hdt.1
            simp only [MachineRecord.mark, mr'] at h1 ⊢
            omega
          · have h1 := secondsBought_mono (mr := mr) hr0 (hsh.row m mr).2
            have h2 := hl.runway.spent m mr hm hf
            have h3 : mr.secondsBought (b.usable m mr) = 0 := by omega
            exact h3
        have hrows : Keeps s.db { s.db with
            books := b, machineList := assocSet s.db.machineList m mr' } :=
          .set (mr' := mr') hm rfl rfl rfl rfl (fun _ h => h)
        have hkeep : ∀ key, Covered s.db key → Covered { s.db with
            books := b, machineList := assocSet s.db.machineList m mr' } key :=
          fun _ hcov => covered_setRow (mr' := mr') hm rfl (by rfl) (by rfl) (by rfl) hcov
        cases acked with
        | false => exact .store hwf hset hrows (fun key _ => hkeep key) rfl
        | true =>
          refine .of hwf (hset.recount (key := mr.key) (r := (s.env.res mr.key).consume dt)
              (fun k => ?_) rfl rfl rfl ⟨rfl, rfl, rfl⟩ (fun m' r hr hk => ?_) (fun hu => ?_) ?_)
            (fun h => Bool.noConfusion h) ?_ (fun key hb => ?_) hrows rfl (fun key _ => hkeep key)
            (fun h => h) (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
          · simp only [if_true]; exact res_setRes _ _ _ _
          · have hmm : m' = m := hset.uniqueKey m' m r mr' hr
              (by rw [machines_set rfl]; exact if_pos rfl) hk
            subst hmm
            rw [machines_set rfl, if_pos rfl] at hr
            cases hr
            have := hl.gap m' mr hm
            simp only [Resource.consume]
            omega
          · exact absurd rfl (hu m mr' (by rw [machines_set rfl]; exact if_pos rfl))
          · exact hset.fees mr.key
          · simp only [if_true]
            exact hwf.world.recount (hl.row m mr hm).1 ⟨rfl, rfl, rfl, rfl⟩
          · simp only [if_true, res_setRes] at hb
            split at hb
            · rename_i he; rw [he]; exact hb
            · exact hb
    · cases h

/-- A command that changes one row without touching its resource, rate or metered time. -/
private theorem row_ok {s : SystemState} {acked : Bool} {m : MachineId} {mr mr' : MachineRecord}
    {db : Db} {d : List AccountId} (hwf : StateWf s) (hm : s.db.machines m = some mr)
    (hkey : mr'.key = mr.key) (hrate : mr'.providerRate = mr.providerRate)
    (hfrom : mr'.billableFrom = mr.billableFrom)
    (hmet : mr'.meteredSecs = mr.meteredSecs)
    (hc0 : 0 ≤ mr'.roundingCredit) (hc1 : mr'.roundingCredit ≤ mr.roundingCredit)
    (hgone : mr'.gone = true → (s.env.res mr.key).status = .stopped)
    (hl : db.machineList = assocSet s.db.machineList m mr') (hb : db.books = s.db.books)
    (hs : db.statusList = s.db.statusList) (hu : db.unresolved = s.db.unresolved)
    (hr : db.reports = s.db.reports) (hi : db.incident = s.db.incident)
    (ho : db.orders = s.db.orders) (hd : db.dispatched = s.db.dispatched)
    (hback : mr'.gone = false → s.env.now < mr'.runwayUntil → Funding s.db.books m mr')
    (hspent : mr'.fencedBy ≠ none → mr'.secondsBought (s.db.books.usable m mr') = 0)
    (hheld : ∀ eid m, Held s.db eid m → Held db eid m) :
    EffectOk s { env := s.env, db := db, dispatched := d } acked := by
  obtain ⟨h1, h2, h3, h4⟩ := hwf.live.meter m mr hm
  refine .store hwf (hwf.live.setRow hm hkey ⟨hrate, hfrom⟩ hl
    (.of_same (hb ▸ hwf.live.books) (by rw [hb]) _)
    ⟨hrate ▸ h1, hc0, ?_, ?_⟩ (by omega) hgone hs ho
    (hwf.live.runway.put hwf.live.rate hl (fun _ _ _ _ => by rw [hb]; exact .of_eq rfl) ?_
      (by rw [hb]; exact hback) (by rw [hb]; exact hspent)
      (by simpa only [CreatesOk, hu, hd] using hwf.live.runway.creates)))
    (.setWith hm hkey hl hheld (.keep hd (fun _ h => hu ▸ h)))
    (fun _ _ h => covered_setRow hm hkey hl hu hr h) hi
  · grind
  · rw [hrate, hmet, hb]; grind
  · have := hwf.live.runway.marked m mr hm
    simp only [MachineRecord.mark, hfrom, hmet] at this ⊢; exact this

private theorem onRow_ok {s : SystemState} {eff : Effect} {acked : Bool} {m : MachineId}
    {f : MachineRecord → Option MachineRecord} (hwf : StateWf s) (h : onRow s m f = some eff)
    (hf : ∀ mr mr', f mr = some mr' → mr'.key = mr.key ∧ mr'.providerRate = mr.providerRate ∧
      mr'.billableFrom = mr.billableFrom ∧ mr'.meteredSecs = mr.meteredSecs ∧ mr'.gone = mr.gone ∧
      (mr'.roundingCredit = mr.roundingCredit ∨ mr'.roundingCredit = 0) ∧
      (mr'.tenant = mr.tenant ∧ mr'.order = mr.order ∧ mr'.fencedBy = mr.fencedBy) ∧
      (mr'.runwayUntil = mr.runwayUntil ∨
        mr'.runwayUntil = mr.deriveRunway s.env.now (s.db.books.usable m mr))) :
    EffectOk s eff acked := by
  unfold onRow at h
  split at h
  · cases h
  · rename_i mr hm
    cases hfm : f mr with
    | none => simp [hfm] at h
    | some mr' =>
      simp only [hfm, Option.map_some, Option.some.injEq] at h
      subst h
      obtain ⟨hk, hr, hfrom, hmet, hg, hc, ⟨ht, ho, hfe⟩, hd⟩ := hf mr mr' hfm
      have ⟨_, hc0, _, _⟩ := hwf.live.meter m mr hm
      have hrun := hwf.live.runway
      have hfun : ∀ c : Commitment, c.Funds mr' ↔ c.Funds mr := fun c => by
        simp only [Commitment.Funds, hk, ho]
      have hus : s.db.books.usable m mr' = s.db.books.usable m mr := by
        simp only [Books.usable, ht, hfun]
      refine row_ok hwf hm hk hr hfrom hmet ?_ ?_ (fun h => hwf.live.gone m mr hm (hg ▸ h))
        rfl rfl rfl rfl rfl rfl rfl rfl (fun h1 h2 => ?_) (fun h1 => ?_)
        (by exact (Keeps.set (db' := { s.db with
            machineList := assocSet s.db.machineList m mr' }) hm hk hfe rfl rfl (fun _ h => h)).held)
      · rcases hc with hc | hc <;> rw [hc]
        · exact hc0
        · decide
      · rcases hc with hc | hc <;> rw [hc]
        · exact Rat.le_refl
        · exact hc0
      · have : Funding s.db.books m mr := by
          rcases hd with hd | hd <;> rw [hd] at h2
          · exact hrun.backed m mr hm (hg ▸ h1) h2
          · exact funding_of_derived (hrun.marked m mr hm) h2
        simpa only [Funding, ht, hfun] using this
      · rw [hus]
        simp only [MachineRecord.secondsBought, hr]
        exact hrun.spent m mr hm (hfe ▸ h1)

private theorem covered_addRow {db db' : Db} {m : MachineId} {mr : MachineRecord}
    (hm : db.machines m = none) (hl : db'.machineList = assocSet db.machineList m mr)
    (hu : ∀ r ∈ db.unresolved, r.key = mr.key ∨ r ∈ db'.unresolved)
    (hr : db'.reports = db.reports) {key : ResourceKey} (h : Covered db key) :
    Covered db' key := by
  rcases h with ⟨m', r, h1, h2⟩ | h | h
  · have hne : m' ≠ m := by intro e'; subst e'; rw [hm] at h1; cases h1
    exact .inl ⟨m', r, by rw [machines_set hl]; simp [hne, h1], h2⟩
  · obtain ⟨p, hp, rfl⟩ := h
    rcases hu p hp with he | h
    · exact .inl ⟨m, mr, by rw [machines_set hl]; simp, he.symm⟩
    · exact .inr (.inl ⟨p, h, rfl⟩)
  · exact .inr (.inr (hr ▸ h))

theorem mayDispatch_configured {g : Guards} {s : SystemState} {acc : AccountId}
    (h : mayDispatch g s acc = true) : (s.env.credentialOf acc).isSome = true := by
  unfold mayDispatch at h
  cases hc : s.env.credentialOf acc with
  | none => simp [hc] at h
  | some _ => rfl

theorem mayDispatch_current {s : SystemState} {acc : AccountId}
    (h : mayDispatch current s acc = true) :
    s.db.status acc = .healthy ∧
      ∀ cred, s.env.credentialOf acc = some cred → cred ∉ s.env.stoppedCredentials ∧
        (cred ∈ s.env.accepted ∨ s.env.outstandingOn cred = false) := by
  unfold mayDispatch at h
  cases hc : s.env.credentialOf acc with
  | none => simp [hc] at h
  | some cred =>
    simp only [hc, current, Bool.not_true, Bool.false_or, Bool.and_eq_true, Bool.or_eq_true,
      Bool.not_eq_true', List.contains_eq_mem, decide_eq_false_iff_not, decide_eq_true_eq] at h
    refine ⟨?_, fun c hcc => by cases hcc; exact h.1⟩
    cases hs : s.db.status acc <;> simp [hs] at h ⊢

/-- The provider starts billing a resource that was absent, with no posting for its fees yet. -/
private theorem envMono_start {e : Env} {key : ResourceKey} (he : EnvOk e) (order : OperationId)
    (rate : Rat) (fees : Nat) (h : (e.res key).status = .absent) :
    EnvMono e (e.setRes key (.start order rate e.now fees false)) := by
  have hz := he.idle key h
  refine ⟨Nat.le_refl _, fun k => ?_, fun k => ?_, fun k hk => ?_, fun k hk => ?_, fun _ h => h,
      fun _ h => h⟩ <;>
    rw [res_setRes] <;> split
  · rename_i hk; rw [hk, hz]; simp [Resource.start]
  · omega
  · rename_i hk; rw [hk, hz]; simp [Resource.start]
  · omega
  · rename_i he; rw [he] at hk; exact absurd h hk
  · exact ⟨hk, rfl, rfl⟩
  · rename_i he; rw [he, h] at hk; cases hk
  · exact hk

private theorem EnvOk.start {e : Env} {key : ResourceKey} (h : EnvOk e) {order : OperationId}
    {rate : Rat} {fees : Nat} {posted : Bool} (hr : 0 < rate) (hne : key.1 ∉ e.terminated)
    (hc : (e.credentialOf key.1).isSome = true) :
    EnvOk (e.setRes key (.start order rate e.now fees posted)) := by
  refine ⟨fun k hk => ?_, fun k => ?_, fun k => ?_, fun k => ?_, fun k => ?_, fun k => ?_⟩ <;>
    rw [res_setRes] <;> split
  · rename_i he; subst he; exact absurd hk hne
  · exact h.ended k hk
  · rename_i he; subst he; exact fun _ => hc
  · exact h.configured k
  · intro hk; cases hk
  · exact h.idle k
  · exact fun _ => hr
  · exact h.rated k
  · exact fun _ => rfl
  · exact h.clock k
  · exact fun _ => Nat.le_refl _
  · exact h.past k

/-- What starting to bill owes the records: the store that follows covers the resource. -/
private theorem EffectOk.start {s : SystemState} {db : Db} {acked : Bool} {key : ResourceKey}
    {d : List AccountId} {order : OperationId} {rate : Rat} {fees : Nat} {posted : Bool}
    (hwf : StateWf s) (hd : mayDispatch current s key.1 = true) (hr : 0 < rate)
    (ha : (s.env.res key).status = .absent)
    (hsnap : SnapOk (s.env.setRes key (.start order rate s.env.now fees posted)) db)
    (hposted : acked = false → posted = false) (hrows : Keeps s.db db)
    (hnew : Covered db key) (hcov : ∀ k, Covered s.db k → Covered db k)
    (hinc : db.incident = s.db.incident) (hne : key.1 ∉ s.env.terminated) :
    EffectOk s { env := s.env.setRes key (.start order rate s.env.now fees posted)
                 db := db, dispatched := d } acked where
  snap := hsnap
  old := fun h => by rw [hposted h]; exact envMono_start hwf.world _ _ _ ha
  world := hwf.world.start hr hne (mayDispatch_configured hd)
  rows := hrows
  sends := rfl
  covered := fun k hb => by
    dsimp only at hb ⊢
    rw [res_setRes] at hb; split at hb
    · rename_i he; subst he; exact .inl hnew
    · exact (hwf.covered k hb).imp (hcov k)
        (fun h => by simpa only [IncidentAlarmActive, hinc] using h)
  passed := fun inc hi hc k hk hb => by
    dsimp only at hb hi ⊢
    rw [res_setRes] at hb; split at hb
    · rename_i he; subst he; exact hnew
    · exact hcov k (hwf.passed inc (hinc ▸ hi) hc k hk hb)

/-- The runway side of a new row, derived in the commit that writes it. -/
private theorem runway_fresh {now : Nat} {db db' : Db} {r : ParkedCreate} {res : Resource}
    {credit : Rat} {att : Nat} (h : RunwayOk now db)
    (hrate : ∀ m mr, db.machines m = some mr → 0 ≤ mr.providerRate)
    (hl : db'.machineList = assocSet db.machineList r.machine
      (freshRow now db'.books r res credit att))
    (hb : Shrinks db.books db'.books) (hs : res.startedAt ≤ now) (hc : CreatesOk db') :
    RunwayOk now db' := by
  have hk : (freshRow now db'.books r res credit att).mark ≤ now := by
    simpa [MachineRecord.mark, freshRow, MachineRecord.rederived] using hs
  exact h.put hrate hl (fun m₁ r₁ _ _ => hb.row m₁ r₁) hk
    (fun _ hd => funding_of_derived (b := db'.books) (m := r.machine)
      (mr := freshRow now db'.books r res credit att) hk hd)
    (fun hf => absurd rfl hf) hc

/-- A new create is one no other unresolved create shares an order with. -/
private theorem CreatesOk.cons {db db' : Db} {r : ParkedCreate} (h : CreatesOk db)
    (hn : r.order ∉ db.dispatched) (hu : db'.unresolved = r :: db.unresolved)
    (hd : db'.dispatched = r.order :: db.dispatched) : CreatesOk db' := by
  refine ⟨fun x hx => ?_, fun x hx y hy he => ?_⟩
  · rw [hu] at hx; rw [hd]
    rcases List.mem_cons.mp hx with rfl | hx
    · exact List.mem_cons_self
    · exact List.mem_cons_of_mem _ (h.1 x hx)
  · rw [hu] at hx hy
    rcases List.mem_cons.mp hx with e₁ | hx' <;> rcases List.mem_cons.mp hy with e₂ | hy'
    · rw [e₁, e₂]
    · rw [e₁] at he; exact absurd (he ▸ h.1 y hy') hn
    · rw [e₂] at he; exact absurd (he ▸ h.1 x hx') hn
    · exact h.2 x hx' y hy' he

private theorem cmdProvision_ok {s : SystemState} {eff : Effect} {acked : Bool} {tid : TenantId}
    {m : MachineId} {key : ResourceKey} {cur : CurrencyId} {rate credit : Rat}
    {att setup unit : Nat} (hwf : StateWf s)
    (h : cmdProvision current s acked tid m key cur rate credit att setup unit = some eff) :
    EffectOk s eff acked := by
  unfold cmdProvision at h
  split at h
  · cases h
  · rename_i c _
    split at h
    · rename_i hc
      obtain ⟨⟨hr, hd, ha, hm, hno, _⟩, hcr, hne, _⟩ := hc
      dsimp only at h
      cases hb : bookCreateFees current s.db.books ⟨c.order, tid, m, key, cur, s.env.now, setup,
          unit⟩ with
      | none => simp [hb] at h
      | some b =>
        simp only [hb, Option.map_some, Option.some.injEq] at h
        subst h
        generalize hrec : (⟨c.order, tid, m, key, cur, s.env.now, setup, unit⟩ : ParkedCreate) = r
          at hb ⊢
        have hkey : r.key = key := by rw [← hrec]
        have hmach : r.machine = m := by rw [← hrec]
        have hp := bookCreateFees_posted hwf.live.books hb
        rw [hkey] at hp
        generalize hdb : ({ s.db with
            books := b
            machineList := assocSet s.db.machineList m
              (freshRow s.env.now b r (.start c.order rate s.env.now r.fees acked) credit att)
            dispatched := c.order :: s.db.dispatched } : Db) = db
        have hbk : db.books = b := by rw [← hdb]
        have hl : db.machineList = assocSet s.db.machineList m
            (freshRow s.env.now b r (.start c.order rate s.env.now r.fees acked) credit att) := by
          rw [← hdb]
        have hlive := hwf.live
        have hs0 := hlive.mono (envMono_start hwf.world c.order rate r.fees ha)
        have hcre : CreatesOk db := by
          subst hdb
          exact ⟨fun x hx => List.mem_cons_of_mem _ (hlive.runway.creates.1 x hx),
            hlive.runway.creates.2⟩
        have hs1 : SnapOk (s.env.setRes key (.start c.order rate s.env.now r.fees false)) db := by
          refine hs0.addRow hm (by simpa only [freshRow, MachineRecord.rederived, hkey] using hno) hl
            (Int.natCast_nonneg r.fees)
            (by subst hdb; simpa only [freshRow, MachineRecord.rederived, hkey] using hp)
            (by subst hdb; rfl) ?_ (by subst hdb; rfl) rfl rfl ⟨Rat.le_of_lt hr, hcr⟩
            (runway_fresh (res := .start c.order rate s.env.now r.fees acked) (credit := credit)
              (att := att) hlive.runway hlive.rate (by rw [hbk, hmach]; exact hl)
              (hbk ▸ bookCreateFees_shrinks hlive.books hb) (Nat.le_refl _) hcre)
          simp [freshRow, MachineRecord.rederived, hkey, res_setRes, Resource.start]
        have hnew : db.machines m = some
            (freshRow s.env.now b r (.start c.order rate s.env.now r.fees acked) credit att) := by
          rw [machines_set hl]; simp
        refine .accept (eff := { env := s.env.setRes key (.start c.order rate s.env.now r.fees acked)
                                 db := db, dispatched := [key.1] }) key.1
          (.start hwf hd hr ha (hs1.recount (key := key)
            (r := .start c.order rate s.env.now r.fees acked) (fun k => ?_) rfl rfl rfl ?_
            (fun _ _ _ _ => Nat.zero_le _) (fun _ => Nat.zero_le _) ?_) (fun h => h)
          (.add hm hl (fun _ _ h => by subst hdb; exact h) (fun o ho => by
            subst hdb; exact ⟨List.mem_cons_of_mem _ ho.1, ho.2⟩))
          (.inl ⟨m, _, hnew, hkey⟩) (fun k hk => covered_addRow hm hl
            (fun x hx => .inr (by subst hdb; exact hx)) (by subst hdb; rfl) hk)
          (by subst hdb; rfl) hne)
        · simp only [res_setRes]; split <;> rfl
        · simp [res_setRes, Resource.start]
        · have h1 := feeComputed_nonneg hwf.live.books key
          have h2 := hp.fees key
          rw [hbk]
          simp only [if_true] at h2
          simp only [Resource.start]
          split <;> omega
    · cases h

private theorem cmdAmbiguous_ok {s : SystemState} {eff : Effect} {acked : Bool} {tid : TenantId}
    {m : MachineId} {key : ResourceKey} {cur : CurrencyId} {rate : Rat} {setup unit : Nat}
    {landed : Bool} (hwf : StateWf s)
    (h : cmdAmbiguous current s acked tid m key cur rate setup unit landed = some eff) :
    EffectOk s eff acked := by
  unfold cmdAmbiguous at h
  split at h
  · cases h
  · rename_i c _
    split at h
    · rename_i hc
      obtain ⟨⟨hr, hd, ha, _, _, _, _, _, hnd, _⟩, hne, _⟩ := hc
      simp only [current, ite_true, Option.some.injEq] at h
      subst h
      generalize hrec : (⟨c.order, tid, m, key, cur, s.env.now, setup, unit⟩ : ParkedCreate) = r
      have hkey : r.key = key := by rw [← hrec]
      have hord : r.order = c.order := by rw [← hrec]
      have hlive := hwf.live
      have hsnap : SnapOk s.env { s.db with
          unresolved := r :: s.db.unresolved, dispatched := c.order :: s.db.dispatched } :=
        hlive.frame₀ hlive.books rfl rfl rfl (fun _ h => h)
          (hlive.runway.frame hlive.rate rfl (fun _ _ _ => .of_eq rfl)
            (hlive.runway.creates.cons (hord ▸ hnd) rfl (by rw [hord])))
      have hrows : Keeps s.db { s.db with
          unresolved := r :: s.db.unresolved, dispatched := c.order :: s.db.dispatched } :=
        .same rfl rfl (fun o ho => ⟨List.mem_cons_of_mem _ ho.1, fun x hx => by
          rcases List.mem_cons.mp hx with rfl | hx
          · rintro rfl; exact hnd (hord ▸ ho.1)
          · exact ho.2 x hx⟩)
      have hcov : ∀ k, Covered s.db k → Covered { s.db with
          unresolved := r :: s.db.unresolved, dispatched := c.order :: s.db.dispatched } k :=
        fun k h => h.imp_right (fun h => h.imp_left
          (fun ⟨x, hx, hk⟩ => ⟨x, List.mem_cons_of_mem _ hx, hk⟩))
      cases landed with
      | true =>
        exact .start hwf hd hr ha (hsnap.mono (envMono_start hwf.world _ _ _ ha)) (fun _ => rfl)
          hrows (.inr (.inl ⟨r, List.mem_cons_self, hkey⟩)) hcov rfl (hne rfl)
      | false => exact .store hwf hsnap hrows (fun k _ => hcov k) rfl
    · cases h

private theorem parkedFor_some {db : Db} {order : OperationId} {r : ParkedCreate}
    (h : parkedFor db order = some r) : r ∈ db.unresolved ∧ r.order = order :=
  ⟨List.mem_of_find?_eq_some h, by simpa using List.find?_some h⟩

/-- An acknowledged posting settles fees; status, clocks and rate stand. -/
private theorem envMono_settle (e : Env) (key : ResourceKey) (n : Nat) :
    EnvMono e (e.setRes key ((e.res key).settle n false)) :=
  .of_res (Nat.le_refl _) (fun k => by rw [res_setRes]; split <;> simp_all [Resource.settle])
    (fun _ h => h) (fun _ h => h)

private theorem settle_bill (e : Env) (key k : ResourceKey) (n : Nat) (p : Bool) :
    ((e.setRes key ((e.res key).settle n p)).res k).status = (e.res k).status := by
  rw [res_setRes]; split
  · rename_i he; rw [he]; rfl
  · rfl

private theorem CreatesOk.drop {db db' : Db} (h : CreatesOk db)
    (hu : ∀ r ∈ db'.unresolved, r ∈ db.unresolved) (hd : db'.dispatched = db.dispatched) :
    CreatesOk db' :=
  ⟨fun x hx => hd ▸ h.1 x (hu x hx), fun x hx y hy => h.2 x (hu x hx) y (hu y hy)⟩

private theorem mem_of_dropped {l : List ParkedCreate} {r x : ParkedCreate}
    (h : x ∈ l.filter (fun y => decide (y ≠ r))) : x ∈ l := (List.mem_filter.mp h).1

private theorem cmdObserved_ok {s : SystemState} {eff : Effect} {acked : Bool} {order : OperationId}
    {credit : Rat} {att : Nat} {cleanup : EpisodeId} (hwf : StateWf s)
    (h : cmdObserved current s acked order credit att cleanup = some eff) :
    EffectOk s eff acked := by
  unfold cmdObserved at h
  split at h
  · cases h
  · rename_i r hr
    split at h
    · rename_i hc
      obtain ⟨hm, hcr, hst, _, hno, _, hfresh⟩ := hc
      cases hb : bookCreateFees current s.db.books r with
      | none => simp [hb] at h
      | some b =>
        simp only [hb, Option.map_some, Option.some.injEq] at h
        subst h
        have hp := bookCreateFees_posted hwf.live.books hb
        have hl := hwf.live
        have heps : ∀ (p : Bool) eid ep, assocGet s.db.episodeList eid = some ep →
            assocGet (if p then s.db.episodeList else assocSet s.db.episodeList cleanup
              { machine := r.machine, state := .attempting }) eid = some ep := by
          intro p eid ep he
          cases p with
          | true => exact he
          | false =>
            have hne : eid ≠ cleanup := by rintro rfl; rw [hfresh] at he; cases he
            simp only [Bool.false_eq_true, if_false]
            rw [assocGet_set_other _ _ _ _ hne]; exact he
        generalize ((b.commitment r.tenant r.machine).any (fun c => decide (c.Funds
          (freshRow s.env.now b r (s.env.res r.key) credit att))) ||
            !current.lateAttachEnqueuesCleanup) = late at heps ⊢
        generalize hdb : ({ s.db with
            books := b
            machineList := assocSet s.db.machineList r.machine
              (freshRow s.env.now b r (s.env.res r.key) credit att)
            episodeList := if late then s.db.episodeList else assocSet s.db.episodeList cleanup
              { machine := r.machine, state := .attempting }
            unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } : Db) = db
        have hbk : db.books = b := by rw [← hdb]
        have hml : db.machineList = assocSet s.db.machineList r.machine
            (freshRow s.env.now b r (s.env.res r.key) credit att) := by rw [← hdb]
        have hpast := hwf.world.past _ hst
        have hs1 : SnapOk s.env db :=
          hl.addRow hm hno hml (Int.natCast_nonneg r.fees) (by subst hdb; exact hp)
            (by subst hdb; rfl) ⟨hst, rfl, rfl⟩ (by subst hdb; rfl) rfl rfl
            ⟨Rat.le_of_lt (hwf.world.rated _ hst), hcr⟩
            (runway_fresh hl.runway hl.rate (by rw [hml, hbk])
              (hbk ▸ bookCreateFees_shrinks hl.books hb) (by omega)
              (hl.runway.creates.drop (fun x hx => by subst hdb; exact mem_of_dropped hx)
                (by subst hdb; rfl)))
        have hfee : db.books.feeComputed r.key = s.db.books.feeComputed r.key + r.fees := by
          rw [hbk]; simpa using hp.fees r.key
        refine .of hwf (hs1.recount (key := r.key) (r := (s.env.res r.key).settle r.fees acked)
            (fun k => res_setRes _ _ _ _) rfl rfl rfl ⟨rfl, rfl, rfl⟩ (fun m' x hx hk => ?_)
            (fun hu => ?_) ?_)
          (fun ha => by subst ha; exact envMono_settle _ _ _)
          (hwf.world.recount hst ⟨rfl, rfl, rfl, rfl⟩) (fun k hk => settle_bill _ _ _ _ _ ▸ hk)
          (.add hm hml (fun eid ep he => by subst hdb; exact heps late eid ep he)
            (.keep (by subst hdb; rfl) (fun x hx => by subst hdb; exact mem_of_dropped hx)))
          rfl (fun k _ hk => covered_addRow hm hml (fun x hx => ?_)
            (by subst hdb; rfl) hk)
          (fun h => by subst hdb; exact h) (fun inc' hi hc => ⟨inc', by subst hdb; exact hi, hc, rfl⟩)
        · have := hs1.gap m' x hx; rw [hk] at this; exact this
        · exact hs1.gapNoRow r.key hu
        · have := hl.fees r.key
          rw [hfee]
          simp only [Resource.settle]
          split <;> omega
        · by_cases he : x = r
          · exact .inl (by rw [he]; rfl)
          · exact .inr (by subst hdb; exact List.mem_filter.mpr ⟨hx, by simpa using he⟩)
    · cases h

private theorem bookReleaseOwn_cases (b : Books) (r : ParkedCreate) :
    bookReleaseOwn b r = b ∨ ∃ c b', b.commitment r.tenant r.machine = some c ∧
      c.order = r.order ∧ c.purpose = .create ∧ bookRelease b r.tenant r.machine = some b' ∧
      bookReleaseOwn b r = b' := by
  unfold bookReleaseOwn
  split
  · exact .inl rfl
  · rename_i c hc
    split
    · rename_i ho
      cases hb : bookRelease b r.tenant r.machine with
      | none => exact .inl rfl
      | some b' => exact .inr ⟨c, b', hc, ho.1, ho.2, rfl, rfl⟩
    · exact .inl rfl

private theorem cmdAbsent_ok {s : SystemState} {eff : Effect} {acked : Bool} {order : OperationId}
    (hwf : StateWf s) (h : cmdAbsent s acked order = some eff) : EffectOk s eff acked := by
  unfold cmdAbsent at h
  split at h
  · cases h
  · rename_i r hr
    dsimp only at h
    split at h
    · cases h
    · rename_i hno
      have hnb : (s.env.res r.key).status ≠ .billing := fun h => hno (.inl h)
      have hl := hwf.live
      have hrel : (BooksWf (bookReleaseOwn s.db.books r) ∧
          (bookReleaseOwn s.db.books r).postings = s.db.books.postings) ∧
          ∀ m mr, s.db.machines m = some mr →
            RowBooks s.db.books (bookReleaseOwn s.db.books r) m mr := by
        rcases bookReleaseOwn_cases s.db.books r with he | ⟨c, b', hc, ho, hpu, hb, he⟩ <;> rw [he]
        · exact ⟨⟨hl.books, rfl⟩, fun _ _ _ => .of_eq rfl⟩
        · refine ⟨bookRelease_wf hl.books hb, fun m mr hm => release_rows hl.books hc hb ?_⟩
          rintro rfl _ hf
          exfalso
          rcases hf.2 with hf | hf
          · refine hno (.inr ?_)
            rw [hm]; simp [← hf.2, ho]
          · rw [hpu] at hf; cases hf
      obtain ⟨⟨hrw, hrp⟩, hrb⟩ := hrel
      generalize bookReleaseOwn s.db.books r = b₀ at h hrw hrp hrb
      have hcre : ∀ {b : Books}, CreatesOk { s.db with
          books := b, unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } :=
        hl.runway.creates.drop (fun x hx => mem_of_dropped hx) rfl
      have hkeep : ∀ {b : Books}, Keeps s.db { s.db with
          books := b, unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } :=
        .same rfl rfl (.keep rfl (fun x hx => mem_of_dropped hx))
      have hcov : ∀ {b : Books} (k : ResourceKey), (s.env.res k).status = .billing →
          Covered s.db k → Covered { s.db with
            books := b
            unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } k := by
        intro b k hb hk
        refine hk.imp_right (Or.imp_left (fun ⟨x, hx, he⟩ => ⟨x, List.mem_filter.mpr ⟨hx, ?_⟩, he⟩))
        simp only [decide_eq_true_eq]
        rintro rfl
        exact hnb (he ▸ hb)
      have hs0 : SnapOk s.env { s.db with
          books := b₀, unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } :=
        hl.frame₀ hrw hrp rfl rfl (fun _ h => h) (hl.runway.frame hl.rate rfl hrb hcre)
      split at h
      · rename_i hst
        split at h
        · cases h
          have hp := bookAbsorbed_posted r hrw
          have hpaid : (bookAbsorbed b₀ r).customerDebited r.key = b₀.customerDebited r.key := by
            simp [Books.customerDebited, bookAbsorbed, sumPostings]
          have hs1 : SnapOk s.env { s.db with
              books := bookAbsorbed b₀ r
              unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } :=
            hs0.frame hp (Int.natCast_nonneg _) (fun hu => hpaid.trans (hs0.unpaid _ hu)) rfl rfl
              (fun _ h => h) (hs0.runway.frame hs0.rate rfl (fun _ _ _ => .of_eq rfl) hcre)
          have habs : (s.env.res r.key).status ≠ .absent := by rw [hst.1]; decide
          refine .of hwf (hs1.recount (key := r.key) (r := (s.env.res r.key).settle r.fees acked)
              (fun k => res_setRes _ _ _ _) rfl rfl rfl ⟨rfl, rfl, rfl⟩ (fun m' x hx hk => ?_)
              (fun hu => hs1.gapNoRow r.key hu) ?_)
            (fun ha => by subst ha; exact envMono_settle _ _ _)
            (hwf.world.recount habs ⟨rfl, rfl, rfl, rfl⟩) (fun k hk => settle_bill _ _ _ _ _ ▸ hk)
            hkeep rfl (fun k hk => hcov k (settle_bill _ _ _ _ _ ▸ hk)) (fun h => h)
            (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
          · have := hs1.gap m' x hx; rw [hk] at this; exact this
          · have := hs0.fees r.key
            have := hp.fees r.key
            simp only [if_true] at this
            simp only [Resource.settle]
            dsimp only at *
            split <;> omega
        · cases h
      · split at h
        · cases h
          exact .store hwf hs0 hkeep (fun k => hcov k) rfl
        · cases h

private theorem cmdDismiss_ok {s : SystemState} {eff : Effect} {acked : Bool} {key : ResourceKey}
    (hwf : StateWf s) (h : cmdDismiss s key = some eff) : EffectOk s eff acked := by
  unfold cmdDismiss at h
  split at h
  · rename_i hnb
    cases h
    refine .store hwf (hwf.live.frame₀ hwf.live.books rfl rfl rfl (fun _ h => h)
      (hwf.live.runway.same rfl rfl rfl rfl)) (.same rfl rfl (fun _ h => h))
      (fun k hb hk => ?_) rfl
    have hne : k ≠ key := fun he => hnb (he ▸ hb)
    exact hk.imp_right (Or.imp_right (fun h => List.mem_filter.mpr ⟨h, by simpa using hne⟩))
  · cases h

/-- A command that touches neither rows, books, records, statuses nor the incident, and takes no
episode away. -/
private theorem aside_ok {s : SystemState} {acked : Bool} {db : Db} {d : List AccountId}
    (hwf : StateWf s) (hb : db.books = s.db.books) (hl : db.machineList = s.db.machineList)
    (hs : db.statusList = s.db.statusList) (hu : db.unresolved = s.db.unresolved)
    (hr : db.reports = s.db.reports) (hi : db.incident = s.db.incident)
    (ho : db.orders = s.db.orders) (hd : db.dispatched = s.db.dispatched)
    (hheld : ∀ eid m, Held s.db eid m → Held db eid m) :
    EffectOk s { env := s.env, db := db, dispatched := d } acked :=
  .store hwf (hwf.live.frame₀ (hb ▸ hwf.live.books) (by rw [hb]) hl ho
      (fun _ h => by simpa only [Db.status, hs] using h) (hwf.live.runway.same hb hl hu hd))
    ⟨fun _ mr hm => ⟨mr, by simpa only [Db.machines, hl] using hm, rfl⟩, hheld,
      .keep hd (fun _ h => hu ▸ h)⟩
    (fun _ _ h => by simpa only [Covered, Db.Awaits, Db.machines, hl, hu, hr] using h) hi

private theorem cmdSweep_ok {s : SystemState} {eff : Effect} {acked : Bool} {m : MachineId}
    {eid : EpisodeId} (hwf : StateWf s) (h : cmdSweep current s m eid = some eff) :
    EffectOk s eff acked := by
  unfold cmdSweep at h
  split at h
  · rename_i hfresh
    split at h
    · cases h
      refine aside_ok hwf rfl rfl rfl rfl rfl rfl rfl rfl (fun e m' ⟨ep, h1, h2⟩ => ⟨ep, ?_, h2⟩)
      have hne : e ≠ eid := by rintro rfl; rw [hfresh] at h1; cases h1
      dsimp only; rw [assocGet_set_other _ _ _ _ hne]; exact h1
    · cases h
  · cases h

/-- What a change of one episode and of its machine's row owes a cancellation: that episode, if it
stood, still does; and the row keeps a fence that is not this episode's. -/
private theorem held_set {db db' : Db} {eid : EpisodeId} {ep ep' : EpisodeRecord}
    {mr mr' : MachineRecord} (hep : assocGet db.episodeList eid = some ep)
    (hmach : ep'.machine = ep.machine) (hm : db.machines ep.machine = some mr)
    (he : db'.episodeList = assocSet db.episodeList eid ep')
    (hl : db'.machineList = assocSet db.machineList ep.machine mr')
    (hself : (∃ r, ep.state = .closed r ∧ r ≠ .funded) ∨
        (ep.state.isOpen = true ∧ mr.fencedBy = some eid) →
      (∃ r, ep'.state = .closed r ∧ r ≠ .funded) ∨
        (ep'.state.isOpen = true ∧ mr'.fencedBy = some eid))
    (hother : ∀ e, e ≠ eid → mr.fencedBy = some e → mr'.fencedBy = some e) :
    ∀ e m, Held db e m → Held db' e m := by
  rintro e m ⟨x, h1, h2, h3⟩
  by_cases hee : e = eid
  · subst hee
    rw [hep] at h1; cases h1
    subst h2
    refine ⟨ep', by rw [he, assocGet_set_self], hmach, ?_⟩
    refine (hself (h3.imp_right (fun ⟨ho, r, hr, hf⟩ => ⟨ho, ?_⟩))).imp_right
      (fun ⟨ho, hf⟩ => ⟨ho, mr', by rw [machines_set hl]; simp, hf⟩)
    rw [hm] at hr; cases hr; exact hf
  · refine ⟨x, by rw [he, assocGet_set_other _ _ _ _ hee]; exact h1, h2,
      h3.imp_right (fun ⟨ho, r, hr, hf⟩ => ⟨ho, ?_⟩)⟩
    by_cases hmm : m = ep.machine
    · subst hmm
      rw [hm] at hr; cases hr
      exact ⟨mr', by rw [machines_set hl]; simp, hother e hee hf⟩
    · exact ⟨r, by rw [machines_set hl]; simp [hmm, hr], hf⟩

private theorem cmdDecide_ok {s : SystemState} {eff : Effect} {acked : Bool} {eid : EpisodeId}
    (hwf : StateWf s) (h : cmdDecide current s eid = some eff) : EffectOk s eff acked := by
  unfold cmdDecide at h
  split at h
  · cases h
  · rename_i ep hep
    split at h
    · cases h
    · rename_i mr hm
      have hrun := hwf.live.runway
      have hw : workerDate current s.env.now s.db.books ep.machine mr =
          mr.deriveRunway s.env.now (s.db.books.usable ep.machine mr) := rfl
      have hk := hrun.marked _ mr hm
      split at h
      · rename_i hc
        obtain ⟨hatt, hg, hfen, _⟩ := hc
        rw [hw] at h
        split at h
        · rename_i hlt
          cases h
          have hnone : mr.fencedBy = none := by
            apply Classical.byContradiction
            intro hf
            have := hrun.spent _ mr hm hf
            simp only [MachineRecord.deriveRunway] at hlt
            omega
          refine row_ok (mr' := { mr with
              runwayUntil := mr.deriveRunway s.env.now (s.db.books.usable ep.machine mr)
              fencedBy := none }) hwf hm rfl rfl rfl rfl
            (hwf.live.meter _ _ hm).2.1 Rat.le_refl (hwf.live.gone _ mr hm) rfl rfl rfl rfl rfl rfl
            rfl rfl (fun _ hd => funding_of_derived (mr := mr) hk hd) (fun hf => absurd rfl hf)
            (held_set hep (by rfl) hm rfl rfl (fun hs => ?_) (fun e _ hf => ?_))
          · rcases hs with ⟨r, hr, _⟩ | ⟨_, hf⟩
            · rw [hatt] at hr; cases hr
            · rw [hnone] at hf; cases hf
          · rw [hnone] at hf; cases hf
        · rename_i hge
          split at h
          · cases h
            refine row_ok (mr' := { mr with fencedBy := some eid }) hwf hm rfl rfl rfl rfl
              (hwf.live.meter _ _ hm).2.1 Rat.le_refl (hwf.live.gone _ mr hm) rfl rfl rfl rfl rfl rfl
              rfl rfl (hrun.backed _ mr hm) (fun _ => ?_)
              (held_set (ep' := ep) hep rfl hm (assocSet_same hep).symm rfl (fun hs => ?_)
                (fun e hne hf => ?_))
            · have h1 : mr.secondsBought (s.db.books.usable ep.machine mr) = 0 := by
                simp only [MachineRecord.deriveRunway] at hge
                omega
              exact h1
            · exact hs.imp_right (fun ⟨ho, _⟩ => ⟨ho, rfl⟩)
            · rcases hfen with h | h <;> rw [h] at hf <;> cases hf
              exact absurd rfl hne
          · cases h
      · cases h

private theorem cmdEpisode_ok {s : SystemState} {eff : Effect} {acked : Bool} {eid : EpisodeId}
    {ev : Tables.Event} (hwf : StateWf s) (h : cmdEpisode s eid ev = some eff) :
    EffectOk s eff acked := by
  unfold cmdEpisode at h
  split at h
  · cases h
  · rename_i ep hep
    split at h
    · cases h
    · rename_i mr hm
      dsimp only at h
      split at h
      · rename_i hc
        cases h
        have hrun := hwf.live.runway
        refine row_ok (mr' := { mr with
            runwayUntil :=
              if ev = .keep ∧ mr.currency ∈ s.env.rated then
                mr.deriveRunway s.env.now (s.db.books.usable ep.machine mr)
              else mr.runwayUntil
            fencedBy := if (Tables.episodeStep Tables.currentRows ep.state ev).2 = true ∧
              mr.fencedBy = some eid then none else mr.fencedBy }) hwf hm rfl rfl rfl rfl
          (hwf.live.meter _ _ hm).2.1 Rat.le_refl (hwf.live.gone _ mr hm) rfl rfl rfl rfl rfl rfl
          rfl rfl (fun hg hd => ?_) (fun hf => ?_)
          (held_set hep (by rfl) hm rfl rfl (fun hs => ?_) (fun e hne hf => ?_))
        · dsimp only at hd hg
          split at hd
          · exact funding_of_derived (mr := mr) (hrun.marked _ mr hm) hd
          · exact hrun.backed _ mr hm hg hd
        · dsimp only at hf
          split at hf
          · exact absurd rfl hf
          · exact hrun.spent _ mr hm hf
        · obtain ⟨_, hne, hnm⟩ := hc
          rcases hs with ⟨r, hr, _⟩ | ⟨ho, hf⟩
          · exfalso; apply hne; rw [hr]; rfl
          · dsimp only
            cases hst : (Tables.episodeStep Tables.currentRows ep.state ev).1.isOpen with
            | false =>
              left
              cases hcl : (Tables.episodeStep Tables.currentRows ep.state ev).1 with
              | closed r =>
                refine ⟨r, rfl, ?_⟩
                rintro rfl
                exact hnm (Tables.funded_only_from_its_rows _ _ ho hcl)
              | _ => rw [hcl] at hst; cases hst
            | true =>
              right
              refine ⟨rfl, ?_⟩
              rw [if_neg]
              · exact hf
              · intro ⟨h2, _⟩
                have := ((Tables.fence_cleared_iff_closes true false ep.state ev).mp h2).2
                have h3 : (Tables.episodeStep Tables.currentRows ep.state ev).1.isOpen = false := this
                rw [hst] at h3; cases h3
        · dsimp only
          rw [if_neg]
          · exact hf
          · intro ⟨_, h2⟩; rw [hf] at h2; cases h2; exact hne rfl
      · cases h

private theorem cmdGone_ok {s : SystemState} {eff : Effect} {acked : Bool} {m : MachineId}
    (hwf : StateWf s) (h : cmdGone s m = some eff) : EffectOk s eff acked := by
  unfold cmdGone at h
  split at h
  · cases h
  · rename_i mr hm
    split at h
    · rename_i hst
      cases h
      refine row_ok (mr' := { mr with gone := true, fencedBy := none }) hwf hm rfl rfl rfl rfl
        (hwf.live.meter _ _ hm).2.1 Rat.le_refl (fun _ => hst) rfl rfl rfl rfl rfl rfl rfl rfl
        (fun hg => by cases hg) (fun hf => absurd rfl hf) (fun e m' ⟨ep, h1, h2, h3⟩ => ?_)
      have hget := assocGet_map_val (fun (_ : EpisodeId) (x : EpisodeRecord) =>
        if x.machine = m then
          { x with state := (Tables.episodeStep Tables.currentRows x.state .goneWrite).1 } else x)
        s.db.episodeList e
      rw [h1] at hget
      refine ⟨_, hget, ?_, ?_⟩
      · dsimp only; split <;> exact h2
      · by_cases hmm : ep.machine = m
        · simp only [hmm, if_true]
          left
          rcases h3 with ⟨r, hr, hne⟩ | ⟨ho, _⟩
          · exact ⟨r, by rw [hr]; rfl, hne⟩
          · exact ⟨.resourceGone, by rw [Tables.gone_closes_and_clears _ ho], by decide⟩
        · simp only [hmm, if_false]
          refine h3.imp_right (fun ⟨ho, r, hr, hf⟩ => ⟨ho, r, ?_, hf⟩)
          rw [machines_set rfl, if_neg (fun he => hmm (h2.trans he))]; exact hr
    · cases h

private theorem status_cons (db : Db) (acc acc' : AccountId) (st : AccountState) :
    (setStatus db acc st).status acc' = if acc' = acc then st else db.status acc' := by
  simp only [Db.status, setStatus, assocGet]
  split <;> rfl

private theorem cmdStatus_ok {s : SystemState} {eff : Effect} {acked : Bool} {acc : AccountId}
    {was now : AccountState} (hn : now ≠ .terminated) (hwf : StateWf s)
    (h : cmdStatus s acc was now = some eff) : EffectOk s eff acked := by
  unfold cmdStatus at h
  split at h
  · cases h
    refine .store hwf (hwf.live.frame₀ hwf.live.books rfl rfl rfl (fun a ha => ?_)
      (hwf.live.runway.same rfl rfl rfl rfl)) (.same rfl rfl (fun _ h => h))
      (fun _ _ h => h) rfl
    rw [status_cons] at ha
    split at ha
    · exact absurd ha hn
    · exact ha
  · cases h

private theorem cmdTerminated_ok {s : SystemState} {eff : Effect} {acked : Bool} {acc : AccountId}
    (hwf : StateWf s) (h : cmdTerminated s acc = some eff) : EffectOk s eff acked := by
  unfold cmdTerminated at h
  split at h
  · cases h
    generalize he : ({ s.env with
        terminated := acc :: s.env.terminated
        resources := s.env.resources.map (fun p => (p.1,
          if p.1.1 = acc ∧ p.2.status = .billing then { p.2 with status := .stopped }
          else p.2)) } : Env) = e'
    have hres : ∀ key, e'.res key =
        if key.1 = acc ∧ (s.env.res key).status = .billing then
          { s.env.res key with status := .stopped } else s.env.res key := by
      intro key
      subst he
      simp only [Env.res]
      rw [assocGet_map_val (fun (k : ResourceKey) (r : Resource) =>
        if k.1 = acc ∧ r.status = .billing then { r with status := .stopped } else r)]
      cases assocGet s.env.resources key <;> simp
    have hterm : e'.terminated = acc :: s.env.terminated := by subst he; rfl
    have hcred : e'.credentials = s.env.credentials := by subst he; rfl
    have hmono : EnvMono s.env e' := by
      refine ⟨by subst he; exact Nat.le_refl _, fun key => ?_, fun key => ?_, fun key hk => ?_,
        fun key hk => ?_, fun a ha => by
        rw [hterm]; exact List.mem_cons_of_mem _ ha, fun o ho => by subst he; exact ho⟩
      · rw [hres]; split <;> (try dsimp only) <;> omega
      · rw [hres]; split <;> (try dsimp only) <;> omega
      · rw [hres]; split
        · exact ⟨by simp, rfl, rfl⟩
        · exact ⟨hk, rfl, rfl⟩
      · rw [hres]; split
        · rfl
        · exact hk
    have hnb : ∀ key, (e'.res key).status = .billing →
        (s.env.res key).status = .billing ∧ e'.res key = s.env.res key ∧ key.1 ≠ acc := by
      intro key hb
      rw [hres] at hb ⊢; split at hb
      · cases hb
      · rename_i hno; exact ⟨hb, if_neg hno, fun ha => hno ⟨ha, hb⟩⟩
    refine .of hwf ?_ (fun _ => hmono) ⟨fun key hk hb => ?_, fun key hb => ?_, fun key hk => ?_,
        fun key => ?_, fun key hb => ?_, fun key => ?_⟩ (fun key hb => (hnb key hb).1)
      (.same rfl rfl (fun _ h => h)) (by subst he; rfl) (fun _ _ h => h) (fun h => h) (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
    · have hm := hwf.live.mono hmono
      have hs := hm.frame₀ (db' := { s.db with statusList := s.db.statusList }) hm.books rfl rfl rfl
        (fun _ h => h) (hm.runway.same rfl rfl rfl rfl)
      refine { hs with
        terminated := fun a ha => ?_
        runway := hs.runway.same rfl rfl rfl rfl }
      rw [status_cons] at ha
      split at ha
      · rename_i h; rw [hterm, h]; exact List.mem_cons_self
      · exact hm.terminated a ha
    · dsimp only at hk hb
      rw [hterm] at hk
      rcases List.mem_cons.mp hk with hk | hk
      · exact (hnb key hb).2.2 hk
      · exact hwf.world.ended key hk (hnb key hb).1
    · simpa only [Env.credentialOf, hcred] using hwf.world.configured key (hnb key hb).1
    · dsimp only at hk ⊢
      rw [hres] at hk ⊢; split at hk
      · cases hk
      · rename_i hno; rw [if_neg hno]; exact hwf.world.idle key hk
    · dsimp only
      rw [hres]; split
      · rename_i hy; intro _; exact hwf.world.rated key (by rw [hy.2]; decide)
      · exact hwf.world.rated key
    · have hn : e'.now = s.env.now := by subst he; rfl
      dsimp only
      rw [(hnb key hb).2.1, hn]; exact hwf.world.clock key (hnb key hb).1
    · have hn : e'.now = s.env.now := by subst he; rfl
      dsimp only
      rw [hres, hn]; split
      · rename_i hy; intro _; exact hwf.world.past key (by rw [hy.2]; decide)
      · exact hwf.world.past key
  · cases h

private theorem assocGet_const [DecidableEq K] {l : List K} {v w : V} {k : K}
    (h : assocGet (l.map (fun x => (x, v))) k = some w) : w = v := by
  induction l with
  | nil => simp [assocGet] at h
  | cons x xs ih =>
    simp only [List.map_cons, assocGet] at h
    split at h
    · cases h; rfl
    · exact ih h

private theorem assocGet_const_mem [DecidableEq K] {l : List K} {v : V} {k : K} (h : k ∈ l) :
    assocGet (l.map (fun x => (x, v))) k = some v := by
  induction l with
  | nil => cases h
  | cons x xs ih =>
    simp only [List.map_cons, assocGet]
    split
    · rfl
    · rename_i hne
      exact ih ((List.mem_cons.mp h).resolve_left hne)

private theorem refused_eq (s : SystemState) (acc : AccountId) (cred : CredentialId) :
    refusedAccounts current s acc cred =
      ((s.env.credentials.filter (fun p => decide (p.2 = cred) &&
        decide (s.db.status p.1 ≠ .terminated))).map (·.1)).map (fun a => (a, .authHalted)) := by
  simp [refusedAccounts, current, List.map_map, Function.comp_def]

/-- After a refusal's record, an account's status is `authHalted` or what it was. -/
private theorem status_refused {s : SystemState} {acc : AccountId} {cred : CredentialId} {db : Db}
    (hs : db.statusList = refusedAccounts current s acc cred ++ s.db.statusList)
    (acc' : AccountId) : db.status acc' = .authHalted ∨ db.status acc' = s.db.status acc' := by
  have hst : db.status acc' = ((assocGet (refusedAccounts current s acc cred) acc').or
      (assocGet s.db.statusList acc')).getD .healthy := by rw [Db.status, hs, assocGet_append]
  rw [hst]
  cases h : assocGet (refusedAccounts current s acc cred) acc' with
  | none => exact .inr rfl
  | some w =>
    rw [refused_eq] at h
    exact .inl (assocGet_const h)

private theorem cmdRefusal_ok {s : SystemState} {eff : Effect} {acked : Bool} {acc : AccountId}
    (hwf : StateWf s) (h : cmdRefusal current s acc = some eff) : EffectOk s eff acked := by
  unfold cmdRefusal at h
  split at h
  · cases h
  · rename_i cred _
    split at h
    · cases h
      have hmono : EnvMono s.env { s.env with
          pending := s.env.pending.erase acc
          stoppedCredentials := cred :: s.env.stoppedCredentials } :=
        .of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => h)
      refine .of hwf ?_ (fun _ => hmono) (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h))
        (fun _ h => h) (.same rfl rfl (fun _ h => h)) rfl (fun _ _ h => h) (fun h => h)
        (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
      refine (hwf.live.mono hmono).frame₀ hwf.live.books rfl rfl rfl (fun a ha => ?_)
        (hwf.live.runway.same rfl rfl rfl rfl)
      rcases status_refused (s := s) (acc := acc) (cred := cred) (db := { s.db with
        statusList := refusedAccounts current s acc cred ++ s.db.statusList }) rfl a with h | h
      · rw [h] at ha; cases ha
      · exact h ▸ ha
    · cases h

private theorem cmdReplace_ok {s : SystemState} {eff : Effect} {acked : Bool} {acc : AccountId}
    {cred : CredentialId} (hwf : StateWf s) (h : cmdReplace s acc cred = some eff) :
    EffectOk s eff acked := by
  unfold cmdReplace at h
  split at h
  · cases h
    have hmono : EnvMono s.env { s.env with
        credentials := assocSet s.env.credentials acc cred, stoppedCredentials := []
        accepted := [], pending := [] } := .of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => h)
    refine .of hwf ?_ (fun _ => hmono) (hwf.world.aside (fun _ => rfl) rfl rfl (fun a h => ?_))
      (fun _ h => h) (.same rfl rfl (fun _ h => h)) rfl (fun _ _ h => h) (fun h => h)
      (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
    · refine (hwf.live.mono hmono).frame₀ hwf.live.books rfl rfl rfl (fun a ha => ?_)
        (hwf.live.runway.same rfl rfl rfl rfl)
      rw [status_cons] at ha
      split at ha
      · cases ha
      · exact ha
    · simp only [Env.credentialOf] at h ⊢
      by_cases he : a = acc
      · subst he; simp [assocGet_set_self]
      · rw [assocGet_set_other _ _ _ _ he]; exact h
  · cases h

/-- An update of the open incident that keeps it open and keeps its completed passes. -/
private theorem incident_ok {s : SystemState} {acked : Bool} {inc inc' : RecoveryIncident}
    {db : Db} {d : List AccountId} (hwf : StateWf s) (hi : s.db.incident = some inc)
    (ho : inc.closedAt = none) (ho' : inc'.closedAt = none)
    (hp : inc'.secondPass = inc.secondPass) (hdb : db.incident = some inc')
    (hb : db.books = s.db.books) (hl : db.machineList = s.db.machineList)
    (hs : db.statusList = s.db.statusList) (hu : db.unresolved = s.db.unresolved)
    (hr : db.reports = s.db.reports) (hor : db.orders = s.db.orders)
    (hd : db.dispatched = s.db.dispatched) (he : db.episodeList = s.db.episodeList) :
    EffectOk s { env := s.env, db := db, dispatched := d } acked :=
  .of hwf (hwf.live.frame₀ (hb ▸ hwf.live.books) (by rw [hb]) hl hor
      (fun _ h => by simpa only [Db.status, hs] using h) (hwf.live.runway.same hb hl hu hd))
    (fun _ => .refl _) hwf.world (fun _ h => h) (.same hl he (.keep hd (fun _ h => hu ▸ h))) rfl
    (fun _ _ h => by simpa only [Covered, Db.Awaits, Db.machines, hl, hu, hr] using h)
    (fun _ => ⟨inc', hdb, ho'⟩)
    (fun i h _ => by
      dsimp only at h; rw [hdb] at h; cases h; exact ⟨inc, hi, ho, hp⟩)

private theorem cmdMarkStep_ok {s : SystemState} {eff : Effect} {acked : Bool}
    (hwf : StateWf s) (h : cmdMarkStep s = some eff) : EffectOk s eff acked := by
  unfold cmdMarkStep at h
  split at h
  · cases h
  · rename_i inc hi
    split at h
    · rename_i hc
      dsimp only at h
      split at h
      · cases h
        exact incident_ok hwf hi hc.1 (by exact hc.1) (by rfl) rfl rfl rfl rfl rfl rfl rfl rfl rfl
      · split at h
        · cases h
          exact incident_ok hwf hi hc.1 (by exact hc.1) (by rfl) rfl rfl rfl rfl rfl rfl rfl rfl rfl
        · cases h
          exact incident_ok hwf hi hc.1 (by exact hc.1) (by rfl) rfl rfl rfl rfl rfl rfl rfl rfl rfl
    · cases h

/-- After a complete second pass nothing the provider bills on the account is without a record. -/
private theorem unrecordedOn_covers {s : SystemState} (hwf : StateWf s) {db : Db}
    {key : ResourceKey} (hb : (s.env.res key).status = .billing)
    (hl : db.machineList = s.db.machineList)
    (hr : db.reports = unrecordedOn s key.1 ++ s.db.reports) : Covered db key := by
  by_cases hno : noRowFor s.db key = true
  · right; right
    rw [hr]
    refine List.mem_append_left _ (List.mem_map.mpr ?_)
    simp only [Env.res] at hb
    cases hg : assocGet s.env.resources key with
    | none => rw [hg] at hb; cases hb
    | some r => exact ⟨(key, r), List.mem_filter.mpr ⟨assocGet_mem hg, by simp [hno]⟩, rfl⟩
  · left
    simp only [noRowFor, List.all_eq_true, decide_eq_true_eq] at hno
    have ⟨p, hp, hk⟩ : ∃ p ∈ s.db.machineList, p.2.key = key := by
      apply Classical.byContradiction
      intro hx
      exact hno (fun p hp he => hx ⟨p, hp, he⟩)
    exact ⟨p.1, p.2, by
      simpa only [Db.machines, hl] using mem_assocGet hwf.live.noDupMachines hp, hk⟩

private theorem cmdPass_ok {s : SystemState} {eff : Effect} {acked : Bool} {acc : AccountId}
    (hwf : StateWf s) (h : cmdPass current s acc = some eff) : EffectOk s eff acked := by
  unfold cmdPass at h
  split at h
  · cases h
  · rename_i inc hi
    split at h
    · rename_i hc
      split at h
      · cases h
        exact .accept (eff := { env := s.env, db := _, dispatched := [acc] }) acc
          (by exact incident_ok hwf hi hc.1 (by exact hc.1) (by rfl) rfl rfl rfl rfl rfl rfl rfl rfl rfl)
      · split at h
        · cases h
          have hcov : ∀ k, Covered s.db k → Covered { s.db with
              incident := some { inc with secondPass := acc :: inc.secondPass }
              reports := unrecordedOn s acc ++ s.db.reports } k :=
            fun k h => h.imp_right (Or.imp_right (List.mem_append_right _))
          refine .accept (eff := { env := s.env, db := _, dispatched := [acc] }) acc {
            snap := hwf.live.frame₀ hwf.live.books rfl rfl rfl (fun _ h => h)
              (hwf.live.runway.same rfl rfl rfl rfl)
            old := fun _ => .refl _
            world := hwf.world
            rows := .same rfl rfl (fun _ h => h)
            sends := rfl
            covered := fun _ _ => .inr ⟨_, rfl, hc.1⟩
            passed := by
              intro i h1 h2 key hk hb
              cases h1
              rcases List.mem_cons.mp hk with hk | hk
              · subst hk; exact unrecordedOn_covers hwf hb rfl rfl
              · exact hcov key (hwf.passed inc hi hc.1 key hk hb) }
        · cases h
    · cases h

private theorem onIncident_some {s : SystemState} {eff : Effect}
    {f : RecoveryIncident → Option RecoveryIncident} (h : onIncident s f = some eff) :
    ∃ inc inc', s.db.incident = some inc ∧ inc.closedAt = none ∧ f inc = some inc' ∧
      eff = { env := s.env, db := { s.db with incident := some inc' } } := by
  unfold onIncident at h
  split at h
  · cases h
  · rename_i inc hi
    split at h
    · rename_i hc
      cases hf : f inc with
      | none => simp [hf] at h
      | some inc' =>
        simp only [hf, Option.map_some, Option.some.injEq] at h
        exact ⟨inc, inc', hi, hc, hf, h.symm⟩
    · cases h

/-- What an admitted close found on the live store. -/
theorem cmdClose_some {g : Guards} {s : SystemState} {eff : Effect} {id : Nat}
    (h : cmdClose g s id = some eff) :
    ∃ inc, s.db.incident = some inc ∧ inc.closedAt = none ∧ inc.incidentId = id ∧
      inc.stepsCompleted = 3 ∧ (∃ t ∈ inc.graceEndsAt, t ≤ s.env.now) ∧
      s.db.waitingParents = [] ∧
      (if g.everyAccountDischarged then
          s.env.credentials.all (fun p => accountDischarged g s inc p.1)
        else s.env.credentials.any (fun p => accountDischarged g s inc p.1)) = true ∧
      (∀ p ∈ s.db.machineList, CurrencyDischarged s inc p.2.currency) ∧
      eff = { env := s.env, db := { s.db with
        incident := some { inc with closedAt := some s.env.now } } } := by
  unfold cmdClose at h
  obtain ⟨inc, inc', hi, ho, hf, he⟩ := onIncident_some h
  simp only [Option.ite_none_right_eq_some] at hf
  obtain ⟨⟨h1, h2, h3, h4, h5, h6⟩, hf⟩ := hf
  cases hf
  exact ⟨inc, hi, ho, h1, h2, h3, h4, h5, h6, he⟩

private theorem cmdClose_ok {s : SystemState} {eff : Effect} {acked : Bool} {id : Nat}
    (hwf : StateWf s) (h : cmdClose current s id = some eff) : EffectOk s eff acked := by
  obtain ⟨inc, hi, ho, _, _, _, _, hall, _, he⟩ := cmdClose_some h
  subst he
  exact {
    snap := hwf.live.frame₀ hwf.live.books rfl rfl rfl (fun _ h => h)
      (hwf.live.runway.same rfl rfl rfl rfl)
    old := fun _ => .refl _
    world := hwf.world
    rows := .same rfl rfl (fun _ h => h)
    sends := rfl
    covered := by
      intro key hb
      left
      cases hcr : s.env.credentialOf key.1 with
      | none => have := hwf.world.configured key hb; rw [hcr] at this; cases this
      | some cred =>
        simp only [current, ite_true, List.all_eq_true] at hall
        have hd := hall (key.1, cred) (assocGet_mem hcr)
        simp only [accountDischarged, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq,
          List.contains_iff_mem] at hd
        rcases hd with hd | hd
        · exact hwf.passed inc hi ho key hd hb
        · exact absurd hb (hwf.world.ended key (hwf.live.terminated _ hd.1.1))
    passed := by
      intro i h1 h2
      cases h1; cases h2 }

private theorem applyCommand_ok {s : SystemState} {eff : Effect} {acked : Bool} {cmd : Command}
    (hwf : StateWf s) (h : applyCommand current s acked cmd = some eff) :
    EffectOk s eff acked := by
  have hbk := hwf.live.books
  cases cmd with
  | enrolTenant tid =>
    exact onBooks_ok hwf h (fun _ hb => ⟨bookEnrol_wf hbk hb, fun m mr _ =>
      (bookEnrol_shrinks hb).row m mr⟩)
  | deposit tid amount =>
    exact onBooks_ok hwf h (fun _ hb => ⟨bookDeposit_wf hbk hb, fun m mr _ =>
      (bookDeposit_shrinks hb).row m mr⟩)
  | attributeDeposit src dst amount =>
    exact onBooks_ok hwf h (fun _ hb => ⟨bookAttribute_wf hbk hb, fun m mr _ =>
      (bookAttribute_shrinks hb).row m mr⟩)
  | takeSnapshot tid =>
    exact onBooks_ok hwf h (fun _ hb => ⟨bookSnapshot_wf hbk hb, fun m mr _ =>
      (bookSnapshot_shrinks hb).row m mr⟩)
  | openCommitment tid m order acc purpose amount => exact cmdOpen_ok hwf h
  | extendCommitment tid m amount => exact cmdExtend_ok hwf h
  | openRunway tid m order amount => exact cmdOpenRunway_ok hwf h
  | releaseCommitment tid m => exact cmdRelease_ok hwf h
  | postFee order amount => exact cmdFee_ok hwf h
  | meterMachine m dt => exact cmdMeter_ok hwf h
  | resetMeterPeriod m =>
    exact onRow_ok hwf h (fun _ _ hf => by
      cases hf; exact ⟨rfl, rfl, rfl, rfl, rfl, .inr rfl, ⟨rfl, rfl, rfl⟩, .inl rfl⟩)
  | rederiveRunway m =>
    refine onRow_ok hwf h (fun mr mr' hf => ?_)
    split at hf
    · cases hf; exact ⟨rfl, rfl, rfl, rfl, rfl, .inl rfl, ⟨rfl, rfl, rfl⟩, .inr rfl⟩
    · cases hf
  | provisionMachine tid m key cur rate credit att setup unit => exact cmdProvision_ok hwf h
  | ambiguousCreate tid m key cur rate setup unit landed => exact cmdAmbiguous_ok hwf h
  | resolveObserved order credit att cleanup => exact cmdObserved_ok hwf h
  | resolveAbsent order => exact cmdAbsent_ok hwf h
  | dismissReport key => exact cmdDismiss_ok hwf h
  | sweepExhausted m eid => exact cmdSweep_ok hwf h
  | decideCancellation eid => exact cmdDecide_ok hwf h
  | episodeEvent eid ev => exact cmdEpisode_ok hwf h
  | recordGone m => exact cmdGone_ok hwf h
  | releaseAttachment m =>
    refine onRow_ok hwf h (fun mr mr' hf => ?_)
    split at hf
    · cases hf
    · cases hf; exact ⟨rfl, rfl, rfl, rfl, rfl, .inl rfl, ⟨rfl, rfl, rfl⟩, .inl rfl⟩
  | recordUnreachable acc => exact cmdStatus_ok (by decide) hwf h
  | recordHealthy acc => exact cmdStatus_ok (by decide) hwf h
  | recordTerminated acc => exact cmdTerminated_ok hwf h
  | authRefusal acc => exact cmdRefusal_ok hwf h
  | replaceCredential acc cred => exact cmdReplace_ok hwf h
  | startParent op => cases h; exact aside_ok hwf rfl rfl rfl rfl rfl rfl rfl rfl (fun _ _ h => h)
  | resolveParent op => cases h; exact aside_ok hwf rfl rfl rfl rfl rfl rfl rfl rfl (fun _ _ h => h)
  | markStep => exact cmdMarkStep_ok hwf h
  | accountPass acc => exact cmdPass_ok hwf h
  | recordAttestation att =>
    obtain ⟨inc, inc', hi, ho, hf, he⟩ := onIncident_some h
    subst he
    split at hf
    · cases hf
      exact incident_ok hwf hi ho (by exact ho) (by rfl) rfl rfl rfl rfl rfl rfl rfl rfl rfl
    · cases hf
  | closeIncident id => exact cmdClose_ok hwf h

/-! ## Failover and time keep the invariant -/

theorem res_elapse (e : Env) (dt : Nat) (outage : Bool) (priced : List CurrencyId)
    (key : ResourceKey) : (e.elapse dt outage priced).res key = (e.res key).elapse dt outage := by
  simp only [Env.res, Env.elapse]
  rw [assocGet_map_val (fun _ => Resource.elapse dt outage)]
  cases assocGet e.resources key <;> simp [Resource.elapse]

private theorem elapse_status (r : Resource) (dt : Nat) (outage : Bool) :
    (r.elapse dt outage).status = r.status := by
  unfold Resource.elapse; split <;> rfl

private theorem envMono_elapse (e : Env) (dt : Nat) (outage : Bool) (priced : List CurrencyId) :
    EnvMono e (e.elapse dt outage priced) := by
  refine ⟨Nat.le_add_right _ _, fun key => ?_, fun key => ?_, fun key h => ?_, fun key h => ?_,
    fun _ h => h, fun _ h => h⟩ <;> rw [res_elapse]
  · unfold Resource.elapse
    split
    · cases outage <;> simp <;> omega
    · omega
  · unfold Resource.elapse; split <;> (try dsimp only) <;> omega
  · unfold Resource.elapse; split <;> exact ⟨h, rfl, rfl⟩
  · rw [elapse_status]; exact h

private theorem EnvOk.elapse {e : Env} (h : EnvOk e) (dt : Nat) (outage : Bool)
    (priced : List CurrencyId) : EnvOk (e.elapse dt outage priced) := by
  refine ⟨fun key hk => ?_, fun key hb => ?_, fun key hk => ?_, fun key hk => ?_, fun key hb => ?_,
    fun key hk => ?_⟩
  · rw [res_elapse, elapse_status]; exact h.ended key hk
  · rw [res_elapse, elapse_status] at hb; exact h.configured key hb
  · rw [res_elapse, elapse_status] at hk
    rw [res_elapse, h.idle key hk]; rfl
  · rw [res_elapse, elapse_status] at hk
    have := h.rated key hk
    rw [res_elapse]; unfold Resource.elapse; split <;> exact this
  · rw [res_elapse, elapse_status] at hb
    have := h.clock key hb
    have hn : (e.elapse dt outage priced).now = e.now + dt := rfl
    rw [hn, res_elapse]
    simp only [Resource.elapse, hb, if_true]; omega
  · rw [res_elapse, elapse_status] at hk
    have := h.past key hk
    have hn : (e.elapse dt outage priced).now = e.now + dt := rfl
    rw [hn, res_elapse]
    unfold Resource.elapse; split <;> (try dsimp only) <;> omega

/-- The world moves and the history does not. -/
private theorem world_wf {s : SystemState} {e : Env} {d : List AccountId} (hwf : StateWf s)
    (hmono : EnvMono s.env e)
    (hbill : ∀ key, (e.res key).status = .billing → (s.env.res key).status = .billing)
    (hworld : EnvOk e)
    (hsent : ∀ p ∈ e.cancelsSent, ∀ n, Retains s n → Held (snapAt s.base s.wal n) p.1 p.2) :
    StateWf { s with env := e, lastDispatches := d } where
  sent := hsent
  snaps := fun n hn => (hwf.snaps n hn).mono hmono
  acksRecord := hwf.acksRecord
  world := hworld
  rows := hwf.rows
  covered := fun key hb => hwf.covered key (hbill key hb)
  passed := fun inc hi hc key hk hb => hwf.passed inc hi hc key hk (hbill key hb)
  heldStopped := hwf.heldStopped

theorem fencedUnder_held {db : Db} {eid : EpisodeId} {m : MachineId}
    (h : fencedUnder db eid m = true) : Held db eid m := by
  simp only [fencedUnder, Bool.and_eq_true] at h
  obtain ⟨h1, h2⟩ := h
  split at h1
  · cases h1
  · rename_i ep hep
    simp only [Bool.and_eq_true, decide_eq_true_eq] at h1
    split at h2
    · cases h2
    · rename_i mr hm
      exact ⟨ep, hep, h1.1, .inr ⟨h1.2, mr, hm, by simpa using h2⟩⟩

/-- An acknowledged fence is in every prefix a promotion may keep, and stands there. -/
private theorem fenceAcknowledged_held {s : SystemState} {eid : EpisodeId} {m : MachineId} {n : Nat}
    (hrows : ∀ i j, i ≤ j → j ≤ s.wal.length →
      Keeps (snapAt s.base s.wal i) (snapAt s.base s.wal j))
    (h : fenceAcknowledged s eid m = true) (hn : Retains s n) :
    Held (snapAt s.base s.wal n) eid m := by
  obtain ⟨ack, hack, h⟩ := List.any_eq_true.mp h
  simp only [Bool.and_eq_true] at h
  have := hn.2 ack hack h.1
  exact (hrows (ack.index + 1) n (by omega) hn.1).held _ _ (fencedUnder_held h.2)

private theorem stepFailover_wf {s s' : SystemState} {req : Establishment} {outageSecs : Nat}
    {replica : WalHistory.Replica} {acked : Bool} (hwf : StateWf s)
    (h : stepFailover current s req outageSecs replica acked = some s') : StateWf s' := by
  have hmono : EnvMono s.env (outageEnv s.env outageSecs) := by
    have := envMono_elapse s.env outageSecs true []
    exact ⟨this.now, this.charged, this.fees, this.kept, this.stopped, this.terminated, this.issued⟩
  have hworld : EnvOk (outageEnv s.env outageSecs) :=
    (hwf.world.elapse outageSecs true []).aside (fun _ => rfl) rfl rfl (fun _ h => h)
  have hbill : ∀ key, ((outageEnv s.env outageSecs).res key).status = .billing →
      (s.env.res key).status = .billing := by
    intro key hb
    have : (outageEnv s.env outageSecs).res key = (s.env.elapse outageSecs true []).res key := rfl
    rw [this, res_elapse, elapse_status] at hb
    exact hb
  unfold stepFailover at h
  dsimp only at h
  split at h
  · split at h
    · simp only [current, ite_true, Option.some.injEq] at h
      subst h
      refine commit_wf (fun _ n hn => (hwf.snaps n hn).mono hmono) hwf.acksRecord hwf.rows hwf.sent
        (.of hwf (hwf.live.mono hmono) (fun _ => hmono) hworld hbill (.refl _) rfl (fun _ _ h => h)
          (fun h => h) (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩))
        (fun hr => hwf.heldStopped ?_)
      simp only [Bool.or_eq_false_iff] at hr
      exact hr.1
    · cases h
  · split at h
    · rename_i hc
      cases h
      obtain ⟨⟨⟨hprefix, hsync⟩, _⟩, _⟩ := hc
      have hkeep : Retains s replica.reportedEnd := by
        refine ⟨?_, fun ack ha hr => (hsync rfl ack ha hr).2⟩
        simpa [SystemState.history] using hprefix.1
      have hsnap := (hwf.snaps _ hkeep).mono hmono
      have hback : ∀ n, Retains (truncate s (outageEnv s.env outageSecs) replica.reportedEnd) n →
          n ≤ replica.reportedEnd ∧ Retains s n := by
        intro n ⟨hle, hret⟩
        simp only [truncate, List.length_take] at hle hret
        refine ⟨by omega, by omega, fun ack ha hr => ?_⟩
        exact hret ack (List.mem_filter.mpr ⟨ha, by simpa using hkeep.2 ack ha hr⟩) hr
      refine commit_wf ?_ ?_ ?_ ?_ ?_ (fun _ => ⟨_, rfl, rfl⟩)
      · intro _ n hn
        obtain ⟨hle, hret⟩ := hback n hn
        simp only [truncate]
        rw [snapAt_take hle]
        exact (hwf.snaps n hret).mono hmono
      · intro ack ha
        simp only [truncate, List.mem_filter, decide_eq_true_eq] at ha
        have hr := hwf.acksRecord ack ha.1
        simp only [truncate, SystemState.history, List.map_take, WalHistory.CommitAt] at hr ⊢
        rw [List.getElem?_take_of_lt ha.2]
        exact hr
      · intro i j hij hj
        simp only [truncate, List.length_take] at hj ⊢
        rw [snapAt_take (by omega), snapAt_take (by omega)]
        exact hwf.rows i j hij (by omega)
      · intro p hp n hn
        obtain ⟨hle, hret⟩ := hback n hn
        simp only [truncate]
        rw [snapAt_take hle]
        exact hwf.sent p hp n hret
      · have hlive : (truncate s (outageEnv s.env outageSecs) replica.reportedEnd).db =
            snapAt s.base s.wal replica.reportedEnd := by
          simp only [SystemState.db, truncate, List.length_take, Nat.min_eq_left hkeep.1]
          exact snapAt_take (Nat.le_refl _)
        exact {
          snap := hsnap.frame₀ hsnap.books rfl rfl rfl (fun _ h => h)
            (hsnap.runway.same rfl rfl rfl rfl)
          old := fun _ => .refl _
          world := hworld
          rows := by rw [hlive]; exact .same rfl rfl (fun _ h => h)
          sends := rfl
          covered := fun _ _ => .inr ⟨_, rfl, rfl⟩
          passed := by
            intro inc hi _ key hk
            simp only [establish, Option.some.injEq] at hi
            subst hi
            cases hk }
    · cases h

private theorem step_wf {s s' : SystemState} {ev : Event} (hwf : StateWf s)
    (h : Step current s ev s') : StateWf s' := by
  unfold Step at h
  cases ev with
  | exec cmd acked =>
    simp only [step?] at h
    split at h
    · rename_i hrun
      cases he : applyCommand current s acked cmd with
      | none => simp [he] at h
      | some eff =>
        simp only [he, Option.map_some, Option.some.injEq] at h
        subst h
        have hok := applyCommand_ok hwf he
        have := commit_wf (running := s.running) (fun hack n hn => (hwf.snaps n hn).mono
          (hok.old hack)) hwf.acksRecord hwf.rows hwf.sent hok (fun hr => by rw [hrun] at hr; cases hr)
        exact this
    · cases h
  | elapse dt priced =>
    cases h
    refine world_wf hwf (envMono_elapse _ _ _ _) (fun key hb => ?_) (hwf.world.elapse _ _ _) hwf.sent
    rw [res_elapse, elapse_status] at hb; exact hb
  | request acc =>
    simp only [step?] at h
    split at h
    · cases h
      exact world_wf hwf (.of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => h))
        (fun _ h => h) (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h)) hwf.sent
    · cases h
  | reply acc answered =>
    simp only [step?] at h
    split at h
    · cases h
      have : ∃ l, (if answered then
          ({ s.env with pending := s.env.pending.erase acc } : Env).accept acc
          else { s.env with pending := s.env.pending.erase acc }) =
          { s.env with pending := s.env.pending.erase acc, accepted := l } := by
        cases answered with
        | false => exact ⟨_, rfl⟩
        | true =>
          obtain ⟨l, hl⟩ := accept_eq { s.env with pending := s.env.pending.erase acc } acc
          exact ⟨l, hl⟩
      obtain ⟨l, hl⟩ := this
      rw [hl]
      exact world_wf hwf (.of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => h))
        (fun _ h => h) (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h)) hwf.sent
    · cases h
  | dispatchCancellation eid =>
    simp only [step?, stepCancel] at h
    split at h
    · cases h
    · rename_i ep hep
      split at h
      · cases h
      · rename_i mr hm
        split at h
        · rename_i hc
          cases h
          refine world_wf hwf (.of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => h))
            (fun _ h => h) (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h)) (fun p hp n hn => ?_)
          rcases List.mem_cons.mp hp with rfl | hp
          · exact fenceAcknowledged_held hwf.rows (hc.2.2.2.2.2.2.1 rfl) hn
          · exact hwf.sent p hp n hn
        · cases h
  | providerStop key =>
    simp only [step?] at h
    split at h
    · rename_i hb
      cases h
      have hst : ∀ k, ((s.env.setRes key { s.env.res key with status := .stopped }).res k).status =
          .billing → k ≠ key ∧ (s.env.res k).status = .billing := by
        intro k hk; rw [res_setRes] at hk; split at hk
        · cases hk
        · rename_i hne; exact ⟨hne, hk⟩
      refine world_wf hwf ⟨Nat.le_refl _, fun k => ?_, fun k => ?_, fun k hk => ?_, fun k hk => ?_,
          fun _ h => h, fun _ h => h⟩ (fun k hk => (hst k hk).2)
        ⟨fun k hk hs => ?_, fun k hs => ?_, fun k => ?_, fun k => ?_, fun k hs => ?_, fun k => ?_⟩
        hwf.sent
      · rw [res_setRes]; split
        · rename_i he; rw [he]; dsimp only; omega
        · omega
      · rw [res_setRes]; split
        · rename_i he; rw [he]; dsimp only; omega
        · omega
      · rw [res_setRes]; split
        · rename_i he; rw [he]; exact ⟨by simp, rfl, rfl⟩
        · exact ⟨hk, rfl, rfl⟩
      · rw [res_setRes]; split
        · rfl
        · exact hk
      · exact hwf.world.ended k hk (hst k hs).2
      · exact hwf.world.configured k (hst k hs).2
      · rw [res_setRes]; split
        · intro hk; cases hk
        · exact hwf.world.idle k
      · rw [res_setRes]; split
        · intro _; exact hwf.world.rated key (by rw [hb]; decide)
        · exact hwf.world.rated k
      · have := hst k hs
        rw [res_setRes, if_neg this.1]; exact hwf.world.clock k this.2
      · rw [res_setRes]; split
        · intro _; exact hwf.world.past key (by rw [hb]; decide)
        · exact hwf.world.past k
    · cases h
  | processRestart =>
    cases h
    exact world_wf hwf (.of_res (Nat.le_refl _) (fun _ => rfl) (fun _ h => h) (fun _ h => h))
      (fun _ h => h) (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h)) hwf.sent
  | crashAndFailover req outageSecs replica acked => exact stepFailover_wf hwf h

/-- Every state reachable under `current` keeps the invariant. -/
theorem reach_wf {s : SystemState} (hr : Reach current s) : StateWf s := by
  induction hr with
  | init credentials rederivationSecs visibilitySecs negativeWindowSecs =>
    have hdb : ∀ n, snapAt (SystemState.init credentials rederivationSecs visibilitySecs
        negativeWindowSecs).base (SystemState.init credentials rederivationSecs visibilitySecs
        negativeWindowSecs).wal n = .empty := by
      intro n; cases n <;> rfl
    exact {
      snaps := fun n _ => by
        rw [hdb n]
        exact {
          books := booksWf_empty
          noDupMachines := trivial
          uniqueKey := fun _ _ _ _ h => by cases h
          row := fun _ _ h => by cases h
          meter := fun _ _ h => by cases h
          gap := fun _ _ h => by cases h
          gapNoRow := fun _ _ => Nat.le_refl 0
          fees := fun _ => Int.le_refl 0
          unpaid := fun _ _ => rfl
          gone := fun _ _ h => by cases h
          terminated := fun _ h => by cases h
          orders := fun _ h => by cases h
          runway := {
            marked := fun _ _ h => by cases h
            backed := fun _ _ h => by cases h
            spent := fun _ _ h => by cases h
            creates := ⟨fun _ h => (by cases h), fun _ h => (by cases h)⟩ } }
      acksRecord := fun _ h => by cases h
      world := {
        ended := fun _ h => by cases h
        configured := fun _ h => by cases h
        idle := fun _ _ => rfl
        rated := fun _ h => absurd rfl h
        clock := fun _ h => by cases h
        past := fun _ h => absurd rfl h }
      sent := fun _ h => by cases h
      rows := fun i j _ _ => by rw [hdb i, hdb j]; exact .refl _
      covered := fun _ h => by cases h
      passed := fun _ h => by cases h
      heldStopped := fun h => by cases h }
  | step _ hstep ih => exact step_wf ih hstep

/-! ## Money: every tenant, every debit kind -/

/-- `LDG-9`: in every reachable state each commitment is nonnegative, each tenant's available
balance is its ledger sum less its open commitments, and deposits less every customer debit, of
whatever kind, are what the tenants hold. -/
@[req "LDG-9"]
theorem multi_tenant_ledger_conservation {s : SystemState} (hr : Reach current s) :
    (∀ tid t, s.db.tenants tid = some t →
      (∀ m c, t.commitments m = some c → 0 ≤ c.reserved) ∧
      t.available = t.ledgerSum - sumReserved t.commitmentList) ∧
    s.db.books.totalDeposits - s.db.books.customerDebits = s.db.books.tenantBalances := by
  have hb := (reach_wf hr).live.books
  exact ⟨fun tid t ht => ⟨(hb.tenantsWf tid t ht).reservedNonneg,
    (hb.tenantsWf tid t ht).availableEq⟩, hb.balance⟩

/-- `LDG-31` over usage, setup, operation and first-unit debits: no tenant falls below zero, no
customer pays more than was computed, and what was computed is what customers paid plus what the
operator absorbed. -/
@[req "LDG-31"]
theorem multi_tenant_clamping_and_solvency_floor {s : SystemState} (hr : Reach current s) :
    (∀ tid t, s.db.tenants tid = some t →
      (∀ m c, t.commitments m = some c → 0 ≤ c.reserved) ∧ 0 ≤ t.available) ∧
    (∀ p ∈ s.db.books.postings, 0 ≤ p.customer ∧ p.customer ≤ p.computed) ∧
    s.db.books.customerDebits + s.db.books.operatorDeficiency =
      sumPostings (·.computed) s.db.books.postings := by
  have hb := (reach_wf hr).live.books
  refine ⟨fun tid t ht => ⟨(hb.tenantsWf tid t ht).reservedNonneg,
    (hb.tenantsWf tid t ht).availableNonneg⟩, hb.postingsWf, ?_⟩
  simp only [Books.customerDebits, Books.operatorDeficiency]
  induction s.db.books.postings with
  | nil => rfl
  | cons p ps ih => simp only [sumPostings, Posting.absorbed] at ih ⊢; omega

/-- `LDG-31` for one debit of any kind against a commitment that pays for it: ledger and commitment
fall together by the clamped amount, `available` does not move, and the excess is the operator's. -/
@[req "LDG-31"]
theorem paired_debit_clamps {b b' : Books} {o : Obligation} {t : TenantState} {c : Commitment}
    {computed : Int} (ht : assocGet b.tenantList o.tenant = some t)
    (hc : t.commitments o.machine = some c) (hk : c.pays current o = true)
    (h : bookDebit current b o computed = some b') :
    let customer := (Ledger.clamp c.reserved computed).1
    (∃ t', assocGet b'.tenantList o.tenant = some t' ∧ t'.available = t.available ∧
      t'.ledgerSum = t.ledgerSum - customer ∧
      t'.commitments o.machine = some { c with reserved := c.reserved - customer }) ∧
    b'.customerDebits = b.customerDebits + customer ∧
    b'.operatorDeficiency = b.operatorDeficiency + (computed - customer) := by
  have hg : current.clampAtCommitment = true := rfl
  simp only [bookDebit, ht, hc, hk, hg, ite_true, Option.some.injEq] at h
  subst h
  refine ⟨⟨_, assocGet_set_self _ _ _, rfl, rfl, assocGet_set_self _ _ _⟩, ?_, ?_⟩
  · simp only [Books.customerDebits, sumPostings]; omega
  · simp only [Books.operatorDeficiency, sumPostings, Posting.absorbed]; omega

/-- `LDG-39`: a commitment opened for another order never pays a fee, whatever its purpose and
whether or not it is under the same machine id. -/
@[req "LDG-39"]
theorem another_orders_commitment_never_pays_a_fee {c : Commitment} {o : Obligation}
    (hk : o.kind ≠ .usage) (h : c.order ≠ o.order) : c.pays current o = false := by
  simp [Commitment.pays, current, hk, h]

private theorem bookDebit_unpaid {b : Books} {o : Obligation} {t : TenantState} {computed : Int}
    (ht : assocGet b.tenantList o.tenant = some t)
    (hc : ∀ c, t.commitments o.machine = some c → c.pays current o = false) :
    ∃ b', bookDebit current b o computed = some b' ∧
      (∀ tid, assocGet b'.tenantList tid = assocGet b.tenantList tid) ∧
      b'.customerDebits = b.customerDebits ∧
      b'.operatorDeficiency = b.operatorDeficiency + computed := by
  refine ⟨bookUnpaired current b t o computed, ?_, fun tid => ?_, ?_, ?_⟩
  · cases hcm : t.commitments o.machine with
    | none => simp only [bookDebit, ht, hcm]
    | some c => simp [bookDebit, ht, hcm, hc c hcm]
  · by_cases he : tid = o.tenant
    · subst he; simp [bookUnpaired, current, assocGet_set_self, ht]
    · simp [bookUnpaired, assocGet_set_other _ _ _ _ he]
  · simp [bookUnpaired, current, Books.customerDebits, sumPostings]
  · simp only [bookUnpaired, current, ite_true, Books.operatorDeficiency, sumPostings,
      Posting.absorbed]
    omega

/-- `LDG-39`: a fee whose own commitment is no longer open leaves every tenant exactly as it was and
is the operator's in full, whatever else is open for the machine. -/
@[req "LDG-39"]
theorem late_fee_is_operator_deficiency {s s' : SystemState} {order : OperationId}
    {o : OrderRecord} {t : TenantState} {amount : Nat} {acked : Bool}
    (hStep : Step current s (.exec (.postFee order amount) acked) s')
    (ho : assocGet s.db.orders order = some o) (ht : s.db.tenants o.tenant = some t)
    (hc : ∀ c, t.commitments o.machine = some c → c.order ≠ order) :
    (∀ tid, s'.db.tenants tid = s.db.tenants tid) ∧
    s'.db.books.customerDebits = s.db.books.customerDebits ∧
    s'.db.books.operatorDeficiency = s.db.books.operatorDeficiency + amount := by
  unfold Step at hStep
  simp only [step?, applyCommand, cmdFee, ho] at hStep
  split at hStep
  · split at hStep
    · cases hStep
    · rename_i mr hm
      split at hStep
      · obtain ⟨b, hb, h1, h2, h3⟩ := bookDebit_unpaid (b := s.db.books)
          (o := ⟨o.tenant, o.machine, order, mr.key, .operationFee⟩) (computed := amount) ht
          (fun c hcm => another_orders_commitment_never_pays_a_fee (by simp) (hc c hcm))
        simp only [hb, Option.map_some, Option.some.injEq] at hStep
        subst hStep
        simp only [db_commit]
        exact ⟨h1, h2, h3⟩
      · cases hStep
  · cases hStep

/-- An operation id is never issued twice, and that holds across failovers: a new commitment's order
is one no surviving store has a record of. -/
@[req "LDG-39"]
theorem new_commitment_takes_an_unused_order {s s' : SystemState} {tid : TenantId} {m : MachineId}
    {order order' : OperationId} {o : OrderRecord} {acc : AccountId} {purpose : CommitmentPurpose}
    {amount : Int} {acked : Bool} (hr : Reach current s)
    (ho : assocGet s.db.orders order = some o)
    (hStep : Step current s (.exec (.openCommitment tid m order' acc purpose amount) acked) s') :
    order' ≠ order ∧ assocGet s'.db.orders order = some o := by
  have hin : order ∈ s.env.issued := (reach_wf hr).live.orders _ (assocGet_mem ho)
  unfold Step at hStep
  simp only [step?, applyCommand, cmdOpen] at hStep
  split at hStep
  · split at hStep
    · cases hStep
    · rename_i hni
      have hne : order' ≠ order := fun he => hni (.inl (he ▸ hin))
      cases hb : bookOpen current s.db.books tid m order' acc purpose amount with
      | none => simp [hb] at hStep
      | some b =>
        simp only [hb, Option.map_some, Option.some.injEq] at hStep
        subst hStep
        refine ⟨hne, ?_⟩
        simp [assocGet, Ne.symm hne, ho]
  · cases hStep

/-- `LDG-39`, for the whole sequence: whatever commitment is opened for a machine after an order's own
one was released, a fee that then arrives for the earlier order does not touch it. The tenant is left
as the replacement left them and the fee is operator deficiency. -/
@[req "LDG-39"]
theorem late_fee_never_draws_on_a_replacement {s s₁ s₂ : SystemState} {order order' : OperationId}
    {o : OrderRecord} {acc : AccountId} {purpose : CommitmentPurpose} {reserve : Int}
    {amount : Nat} {a₁ a₂ : Bool} (hr : Reach current s)
    (ho : assocGet s.db.orders order = some o)
    (hOpen : Step current s
      (.exec (.openCommitment o.tenant o.machine order' acc purpose reserve) a₁) s₁)
    (hFee : Step current s₁ (.exec (.postFee order amount) a₂) s₂) :
    (∀ tid, s₂.db.tenants tid = s₁.db.tenants tid) ∧
    s₂.db.books.customerDebits = s₁.db.books.customerDebits ∧
    s₂.db.books.operatorDeficiency = s₁.db.books.operatorDeficiency + amount := by
  obtain ⟨hne, ho₁⟩ := new_commitment_takes_an_unused_order hr ho hOpen
  have ht : ∃ t, s₁.db.tenants o.tenant = some t ∧
      ∀ c, t.commitments o.machine = some c → c.order = order' := by
    unfold Step at hOpen
    simp only [step?, applyCommand, cmdOpen] at hOpen
    split at hOpen
    · split at hOpen
      · cases hOpen
      · cases hb : bookOpen current s.db.books o.tenant o.machine order' acc purpose reserve with
        | none => simp [hb] at hOpen
        | some b =>
          simp only [hb, Option.map_some, Option.some.injEq] at hOpen
          subst hOpen
          unfold bookOpen at hb
          split at hb
          · cases hb
          · split at hb
            · cases hb
            · simp only [current, ite_true] at hb
              split at hb
              · cases hb
                simp only [db_commit, Db.tenants]
                refine ⟨_, assocGet_set_self _ _ _, fun c hc => ?_⟩
                simp only [TenantState.commitments, assocGet_set_self, Option.some.injEq] at hc
                rw [← hc]
              · cases hb
    · cases hOpen
  obtain ⟨t, ht, hc⟩ := ht
  exact late_fee_is_operator_deficiency hFee ho₁ ht (fun c h => (hc c h).symm ▸ hne)

private theorem observed_some {s s' : SystemState} {order : OperationId}
    {credit : Rat} {att : Nat} {cleanup : EpisodeId} {acked : Bool} {r : ParkedCreate}
    (hStep : Step current s (.exec (.resolveObserved order credit att cleanup) acked) s')
    (hr : parkedFor s.db order = some r) :
    ∃ b, bookCreateFees current s.db.books r = some b ∧ s'.db.books = b ∧
      s'.db.machines r.machine = some (freshRow s.env.now b r (s.env.res r.key) credit att) ∧
      r ∉ s'.db.unresolved := by
  unfold Step at hStep
  simp only [step?, applyCommand, cmdObserved, hr] at hStep
  split at hStep
  · split at hStep
    · cases hb : bookCreateFees current s.db.books r with
      | none => simp [hb] at hStep
      | some b =>
        simp only [hb, Option.map_some, Option.some.injEq] at hStep
        subst hStep
        refine ⟨b, rfl, by rw [db_commit], ?_, ?_⟩
        · rw [db_commit]; exact assocGet_set_self _ _ _
        · simp [db_commit]
    · cases hStep
  · cases hStep

/-- `LDG-39`, resolved *observed* after the release: the parked setup fee and prepaid unit settle in
the resolution's own commit, both as operator deficiency. No tenant changes, even where a replacement
commitment is open for the same machine, and nothing stays parked. -/
@[req "LDG-39"]
theorem observed_after_release_is_operator_deficiency {s s' : SystemState} {order : OperationId}
    {credit : Rat} {att : Nat} {cleanup : EpisodeId} {acked : Bool} {r : ParkedCreate}
    {t : TenantState}
    (hStep : Step current s (.exec (.resolveObserved order credit att cleanup) acked) s')
    (hr : parkedFor s.db order = some r) (ht : s.db.tenants r.tenant = some t)
    (hc : ∀ c, t.commitments r.machine = some c → c.order ≠ r.order) :
    (∀ tid, s'.db.tenants tid = s.db.tenants tid) ∧
    s'.db.books.customerDebits = s.db.books.customerDebits ∧
    s'.db.books.operatorDeficiency = s.db.books.operatorDeficiency + r.fees ∧
    r ∉ s'.db.unresolved := by
  obtain ⟨b, hb, hb', _, hun⟩ := observed_some hStep hr
  obtain ⟨b₁, h1, t1, c1, d1⟩ := bookDebit_unpaid (b := s.db.books) (o := r.owes .setupFee)
    (computed := r.setupFee) ht
    (fun c hcm => another_orders_commitment_never_pays_a_fee (by simp [ParkedCreate.owes]) (hc c hcm))
  obtain ⟨b₂, h2, t2, c2, d2⟩ := bookDebit_unpaid (b := b₁) (o := r.owes .firstUnit)
    (computed := r.firstUnit) ((t1 _).trans ht)
    (fun c hcm => another_orders_commitment_never_pays_a_fee (by simp [ParkedCreate.owes]) (hc c hcm))
  simp only [bookCreateFees, h1, Option.bind_some, h2, Option.some.injEq] at hb
  subst hb
  simp only [Db.tenants, hb']
  refine ⟨fun tid => (t2 tid).trans (t1 tid), c2.trans c1, ?_, hun⟩
  rw [d2, d1]; simp only [ParkedCreate.fees]; omega

/-- `LDG-39`, resolved *observed* with the create's own commitment still open: "debit against it". The
two parked fees draw on it together and on nothing else, up to what it holds, and only the excess is
the operator's. -/
@[req "LDG-39"]
theorem observed_draws_on_its_own_commitment {s s' : SystemState} {order : OperationId}
    {credit : Rat} {att : Nat} {cleanup : EpisodeId} {acked : Bool} {r : ParkedCreate}
    {t : TenantState} {c : Commitment} (hreach : Reach current s)
    (hStep : Step current s (.exec (.resolveObserved order credit att cleanup) acked) s')
    (hr : parkedFor s.db order = some r) (ht : s.db.tenants r.tenant = some t)
    (hc : t.commitments r.machine = some c) (ho : c.order = r.order) (ha : c.account = r.key.1) :
    let paid := min c.reserved (r.fees : Int)
    (∃ t', s'.db.tenants r.tenant = some t' ∧ t'.available = t.available ∧
      t'.ledgerSum = t.ledgerSum - paid ∧
      t'.commitments r.machine = some { c with reserved := c.reserved - paid }) ∧
    s'.db.books.customerDebits = s.db.books.customerDebits + paid ∧
    s'.db.books.operatorDeficiency = s.db.books.operatorDeficiency + (r.fees - paid) ∧
    r ∉ s'.db.unresolved := by
  obtain ⟨b, hb, hb', _, hun⟩ := observed_some hStep hr
  have h0 := ((reach_wf hreach).live.books.tenantsWf _ t ht).reservedNonneg _ c hc
  obtain ⟨b₁, h1, h2⟩ := Option.bind_eq_some_iff.mp hb
  have hpay : ∀ (c' : Commitment) (k : DebitKind), c'.order = c.order → c'.account = c.account →
      c'.pays current (r.owes k) = true := fun c' k e1 e2 => by
    simp [Commitment.pays, current, ParkedCreate.owes, e1, e2, ho, ha]
  obtain ⟨⟨t₁, ht₁, a₁, l₁, m₁⟩, c₁, d₁⟩ :=
    paired_debit_clamps (o := r.owes .setupFee) ht hc (hpay c _ rfl rfl) h1
  obtain ⟨⟨t₂, ht₂, a₂, l₂, m₂⟩, c₂, d₂⟩ :=
    paired_debit_clamps (o := r.owes .firstUnit) ht₁ m₁ (hpay _ _ rfl rfl) h2
  simp only [Ledger.clamp] at l₁ c₁ d₁ m₁ l₂ c₂ d₂ m₂
  simp only [Db.tenants, hb', ParkedCreate.fees]
  refine ⟨⟨t₂, ht₂, a₂.trans a₁, by omega, ?_⟩, by omega, by omega, hun⟩
  have : t₂.commitments r.machine = _ := m₂
  rw [this]
  simp only [Option.some.injEq, Commitment.mk.injEq, true_and]
  omega

/-- `LDG-62`, `LDG-39`: an extension that opens a commitment for a present machine opens it under an
operation id nothing used before, on the account the machine bills to, holding the whole amount. The
earlier order keeps its record. -/
@[req "LDG-62"]
theorem extension_opens_its_own_commitment {s s' : SystemState} {tid : TenantId} {m : MachineId}
    {order : OperationId} {amount : Int} {acked : Bool} (hr : Reach current s)
    (hStep : Step current s (.exec (.openRunway tid m order amount) acked) s') :
    ∃ mr, s.db.machines m = some mr ∧ extendable s tid mr ∧ 0 < amount ∧
      s.db.books.commitment tid m = none ∧
      s'.db.books.commitment tid m = some ⟨mr.key.1, order, .extension, amount⟩ ∧
      s'.db.machines m = some (mr.rederived s.env.now s'.db.books m) ∧
      s'.db.episodeList = s.db.episodeList ∧ s'.env.now = s.env.now ∧
      ∀ order₀ o, assocGet s.db.orders order₀ = some o →
        order ≠ order₀ ∧ assocGet s'.db.orders order₀ = some o := by
  unfold Step at hStep
  simp only [step?, applyCommand, cmdOpenRunway] at hStep
  split at hStep
  · split at hStep
    · cases hStep
    · rename_i mr hm
      split at hStep
      · rename_i hc
        cases hb : bookOpen current s.db.books tid m order mr.key.1 .extension amount with
        | none => simp [hb] at hStep
        | some b =>
          simp only [hb, Option.map_some, Option.some.injEq] at hStep
          subst hStep
          obtain ⟨c1, c2, _⟩ := bookOpen_commitment hb
          refine ⟨mr, hm, hc.1, hc.2.2, c1, by rw [db_commit]; exact c2, ?_, by rw [db_commit], rfl,
            fun order₀ o ho => ?_⟩
          · rw [db_commit]; exact assocGet_set_self _ _ _
          · have hin : order₀ ∈ s.env.issued := (reach_wf hr).live.orders _ (assocGet_mem ho)
            have hne : order ≠ order₀ := fun he => hc.2.1 (he ▸ hin)
            refine ⟨hne, ?_⟩
            rw [db_commit]
            simp [assocGet, Ne.symm hne, ho]
      · cases hStep
  · cases hStep

/-- `LDG-39` after `OPS-36`: runway bought for a late-attached machine is out of the earlier order's
reach. A fee that then arrives for that order leaves every tenant as the extension left them and is
operator deficiency. -/
@[req "LDG-39"]
theorem late_fee_never_draws_on_an_extension {s s₁ s₂ : SystemState} {order order' : OperationId}
    {o : OrderRecord} {reserve : Int} {amount : Nat} {a₁ a₂ : Bool} (hr : Reach current s)
    (ho : assocGet s.db.orders order = some o)
    (hOpen : Step current s (.exec (.openRunway o.tenant o.machine order' reserve) a₁) s₁)
    (hFee : Step current s₁ (.exec (.postFee order amount) a₂) s₂) :
    (∀ tid, s₂.db.tenants tid = s₁.db.tenants tid) ∧
    s₂.db.books.customerDebits = s₁.db.books.customerDebits ∧
    s₂.db.books.operatorDeficiency = s₁.db.books.operatorDeficiency + amount := by
  obtain ⟨_, _, _, _, _, hc, _, _, _, hkeep⟩ := extension_opens_its_own_commitment hr hOpen
  obtain ⟨hne, ho₁⟩ := hkeep order o ho
  obtain ⟨t, ht, hct⟩ := Option.bind_eq_some_iff.mp hc
  refine late_fee_is_operator_deficiency hFee ho₁ ht (fun c h => ?_)
  rw [hct] at h; cases h; exact hne

/-- `OPS-36`: every attach leaves the machine funded by a commitment of its own, or leaves the
cleanup cancellation's episode open on it, in the one commit. The row it writes is present and
unfenced. -/
@[req "OPS-36"]
theorem attach_is_funded_or_has_its_cleanup {s s' : SystemState} {order : OperationId}
    {credit : Rat} {att : Nat} {cleanup : EpisodeId} {acked : Bool} {r : ParkedCreate}
    (hStep : Step current s (.exec (.resolveObserved order credit att cleanup) acked) s')
    (hr : parkedFor s.db order = some r) :
    ∃ mr, s'.db.machines r.machine = some mr ∧ mr.gone = false ∧ mr.fencedBy = none ∧
      (Funding s'.db.books r.machine mr ∨
        assocGet s'.db.episodeList cleanup = some ⟨r.machine, .attempting⟩) := by
  unfold Step at hStep
  simp only [step?, applyCommand, cmdObserved, hr] at hStep
  split at hStep
  · split at hStep
    · cases hb : bookCreateFees current s.db.books r with
      | none => simp [hb] at hStep
      | some b =>
        simp only [hb, Option.map_some, Option.some.injEq] at hStep
        subst hStep
        rw [db_commit]
        refine ⟨_, assocGet_set_self _ _ _, rfl, rfl, ?_⟩
        dsimp only
        cases hf : (b.commitment r.tenant r.machine).any (fun c => decide (c.Funds
            (freshRow s.env.now b r (s.env.res r.key) credit att))) with
        | true =>
          left
          cases hbc : b.commitment r.tenant r.machine with
          | none => rw [hbc] at hf; cases hf
          | some c =>
            simp only [hbc, Option.any_some, decide_eq_true_eq] at hf
            exact ⟨c, hbc, hf⟩
        | false => right; simp [current, assocGet_set_self]
    · cases hStep
  · cases hStep

/-- `OPS-36`, where "the original commitment is gone": the attach opens the cleanup episode in its
own commit. The old order's commitment is not reopened, and a replacement's is not borrowed. -/
@[req "OPS-36"]
theorem late_attach_enqueues_its_cleanup {s s' : SystemState} {order : OperationId}
    {credit : Rat} {att : Nat} {cleanup : EpisodeId} {acked : Bool} {r : ParkedCreate}
    (hStep : Step current s (.exec (.resolveObserved order credit att cleanup) acked) s')
    (hr : parkedFor s.db order = some r)
    (hc : ∀ c, s.db.books.commitment r.tenant r.machine = some c →
      c.order ≠ r.order ∧ c.purpose ≠ .extension) (hwf : Reach current s) :
    assocGet s'.db.episodeList cleanup = some ⟨r.machine, .attempting⟩ ∧
    openEpisodeOn s'.db r.machine = true ∧
    ∃ mr, s'.db.machines r.machine = some mr ∧ mr.gone = false ∧ mr.fencedBy = none := by
  obtain ⟨mr, hm, hg, hfe, h⟩ := attach_is_funded_or_has_its_cleanup hStep hr
  obtain ⟨b, hb, hb', hm', _⟩ := observed_some hStep hr
  have he : assocGet s'.db.episodeList cleanup = some ⟨r.machine, .attempting⟩ := by
    refine h.resolve_left ?_
    rintro ⟨c, hcm, _, hf⟩
    rw [hm] at hm'; cases hm'
    rw [hb'] at hcm
    have hcm : b.commitment r.tenant r.machine = some c := hcm
    rcases bookCreateFees_shrinks (reach_wf hwf).live.books hb r.tenant r.machine with h | ⟨c₀, x, h1, _, h2⟩
    · obtain ⟨k1, k2⟩ := hc c (h ▸ hcm)
      exact hf.elim (fun hf => k1 hf.2) k2
    · rw [h2] at hcm; cases hcm
      obtain ⟨k1, k2⟩ := hc c₀ h1
      exact hf.elim (fun hf => k1 hf.2) k2
  refine ⟨he, ?_, mr, hm, hg, hfe⟩
  simp only [openEpisodeOn, List.any_eq_true]
  exact ⟨_, assocGet_mem he, by simp [Tables.Episode.isOpen]⟩

/-- `OPS-43`: "Step 9 MUST begin only after step 8's transaction is acknowledged." Whichever way a
create ends, the commit that records its order is acknowledged, so no failover leaves an order the
promoted store never heard of. -/
@[req "OPS-43"]
theorem create_waits_for_an_acknowledged_record {s s' : SystemState} {tid : TenantId} {m : MachineId}
    {key : ResourceKey} {cur : CurrencyId} {rate : Rat} {acked : Bool} {cmd : Command}
    (hcmd : (∃ credit att setup unit, cmd = .provisionMachine tid m key cur rate credit att setup unit) ∨
      ∃ setup unit landed, cmd = .ambiguousCreate tid m key cur rate setup unit landed)
    (hStep : Step current s (.exec cmd acked) s') : acked = true := by
  unfold Step at hStep
  rcases hcmd with ⟨credit, att, setup, unit, rfl⟩ | ⟨setup, unit, landed, rfl⟩
  · simp only [step?, applyCommand, cmdProvision] at hStep
    split at hStep
    · split at hStep
      · cases hStep
      · split at hStep
        · rename_i hc; exact hc.2.2.2 rfl
        · cases hStep
    · cases hStep
  · simp only [step?, applyCommand, cmdAmbiguous] at hStep
    split at hStep
    · split at hStep
      · cases hStep
      · split at hStep
        · rename_i hc; exact hc.2.2 rfl
        · cases hStep
    · cases hStep

/-- `OPS-27`: the machine is read directly before anything attaches, so a create attaches only what
the provider bills. -/
@[req "OPS-27"]
theorem attach_needs_a_present_machine {s s' : SystemState} {order : OperationId}
    {credit : Rat} {att : Nat} {cleanup : EpisodeId} {acked : Bool} {r : ParkedCreate}
    (hStep : Step current s (.exec (.resolveObserved order credit att cleanup) acked) s')
    (hr : parkedFor s.db order = some r) : (s.env.res r.key).status = .billing := by
  unfold Step at hStep
  simp only [step?, applyCommand, cmdObserved, hr] at hStep
  split at hStep
  · split at hStep
    · rename_i hc; exact hc.2.2.2.2.2.1 rfl
    · cases hStep
  · cases hStep

/-- `LDG-32` and `LDG-39` on a create resolved *absent*, landed and gone or never landed: its own
commitment closes in the resolution's commit and all of it returns to `available`. The ledger does
not move, no customer is debited, and the order is resolved. -/
@[req "LDG-32"]
theorem absent_releases_the_commitment {s s' : SystemState} {order : OperationId} {acked : Bool}
    {r : ParkedCreate} {c : Commitment} (hreach : Reach current s)
    (hStep : Step current s (.exec (.resolveAbsent order) acked) s')
    (hr : parkedFor s.db order = some r)
    (hc : s.db.books.commitment r.tenant r.machine = some c) (ho : c.order = r.order)
    (hp : c.purpose = .create) :
    s'.db.books.commitment r.tenant r.machine = none ∧
    (∃ t t', s.db.tenants r.tenant = some t ∧ s'.db.tenants r.tenant = some t' ∧
      t'.available = t.available + c.reserved ∧ t'.ledgerSum = t.ledgerSum) ∧
    s'.db.books.customerDebits = s.db.books.customerDebits ∧ Resolved s'.db r.order := by
  have hl := (reach_wf hreach).live
  obtain ⟨t, ht, hct⟩ := Option.bind_eq_some_iff.mp hc
  have hrel : bookReleaseOwn s.db.books r = { s.db.books with
      tenantList := assocSet s.db.books.tenantList r.tenant
        { t with
          available := t.available + c.reserved
          commitmentList := assocErase t.commitmentList r.machine } } := by
    simp only [bookReleaseOwn, hc, ho, hp, and_self, ite_true, bookRelease, ht, hct, Option.getD_some]
  have hnone : TenantState.commitments { t with
      available := t.available + c.reserved
      commitmentList := assocErase t.commitmentList r.machine } r.machine = none :=
    assocGet_erase_self _ _ (hl.books.tenantsWf _ t ht).noDupCommitments
  have hin := List.mem_of_find?_eq_some hr
  have hres : ∀ b, Resolved { s.db with
      books := b, unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } r.order :=
    fun b => ⟨hl.runway.creates.1 r hin, fun x hx he => by
      obtain ⟨h1, h2⟩ := List.mem_filter.mp hx
      exact absurd (hl.runway.creates.2 x h1 r hin he) (by simpa using h2)⟩
  unfold Step at hStep
  simp only [step?, applyCommand, cmdAbsent, hr] at hStep
  split at hStep
  · split at hStep
    · cases hStep
    · split at hStep
      · split at hStep
        · cases hStep
          rw [db_commit]
          refine ⟨?_, ⟨t, { t with
              available := t.available + c.reserved
              commitmentList := assocErase t.commitmentList r.machine }, ht, ?_, rfl, rfl⟩, ?_, hres _⟩
          · simp only [Books.commitment, bookAbsorbed, hrel, assocGet_set_self, Option.bind_some, hnone]
          · simp only [Db.tenants, bookAbsorbed, hrel, assocGet_set_self]
          · simp [Books.customerDebits, bookAbsorbed, hrel, sumPostings]
        · cases hStep
      · split at hStep
        · cases hStep
          rw [db_commit]
          refine ⟨?_, ⟨t, { t with
              available := t.available + c.reserved
              commitmentList := assocErase t.commitmentList r.machine }, ht, ?_, rfl, rfl⟩, ?_, hres _⟩
          · simp only [Books.commitment, hrel, assocGet_set_self, Option.bind_some, hnone]
          · simp only [Db.tenants, hrel, assocGet_set_self]
          · simp only [Books.customerDebits, hrel]
        · cases hStep
  · cases hStep

/-- A resolved order debits nothing through a create again: no later resolution finds it parked, so
neither *observed* nor *absent* is admitted on it. -/
@[req "OPS-27"]
theorem resolved_order_never_attaches {s : SystemState} {order : OperationId}
    (h : Resolved s.db order) :
    (∀ credit att cleanup acked s',
      ¬Step current s (.exec (.resolveObserved order credit att cleanup) acked) s') ∧
    (∀ acked s', ¬Step current s (.exec (.resolveAbsent order) acked) s') := by
  have hn : parkedFor s.db order = none := by
    unfold parkedFor
    rw [List.find?_eq_none]
    intro r hr; simpa using h.2 r hr
  refine ⟨fun _ _ _ _ s' hStep => ?_, fun _ s' hStep => ?_⟩ <;> unfold Step at hStep
  · simp [step?, applyCommand, cmdObserved, hn] at hStep
  · simp [step?, applyCommand, cmdAbsent, hn] at hStep

/-- The same for good: once an acknowledged commit resolved an order, it is resolved in every state
reached from there, across any run of failovers. No replayed or late *observed* attaches it, and no
second create is sent under it. -/
@[req "OPS-27"]
theorem acknowledged_resolution_is_permanent {s : SystemState} {ack : WalHistory.Ack}
    {order : OperationId} (hr : Reach current s) (hmem : ack ∈ s.acks)
    (hAck : WalHistory.Acknowledged ack)
    (h : Resolved (snapAt s.base s.wal (ack.index + 1)) order) :
    Resolved s.db order ∧ (∀ credit att cleanup acked s',
      ¬Step current s (.exec (.resolveObserved order credit att cleanup) acked) s') := by
  have hwf := reach_wf hr
  have := (retains_live hwf.acksRecord).2 ack hmem hAck
  have hd := (hwf.rows (ack.index + 1) s.wal.length (by omega) (Nat.le_refl _)).resolved _ h
  exact ⟨hd, (resolved_order_never_attaches hd).1⟩

/-! ## Nothing bills unseen -/

private theorem floor_natDiv (a b : Nat) : ((((a : Int) : Rat) / (b : Rat)).floor).toNat = a / b := by
  have h : ((a : Int) : Rat) / (b : Rat) = Rat.divInt (a : Int) (b : Int) := by
    rw [Rat.divInt_eq_div]; rfl
  have hf : (Rat.divInt (a : Int) (b : Int)).floor = (a : Int) / (b : Int) := by
    rcases Nat.eq_zero_or_pos b with rfl | hb
    · simp [Rat.floor_def]
    · have hb' : (0 : Rat) < ((b : Int) : Rat) := Rat.intCast_pos.mpr (by omega)
      have hle : (a : Int) / (b : Int) * (b : Int) ≤ (a : Int) :=
        Int.ediv_mul_le _ (by omega)
      have hlt : (a : Int) < ((a : Int) / (b : Int) + 1) * (b : Int) :=
        Int.lt_ediv_add_one_mul_self _ (by omega)
      have h1 : (a : Int) / (b : Int) ≤ (Rat.divInt (a : Int) (b : Int)).floor := by
        rw [Rat.le_floor_iff, Rat.divInt_eq_div, ← Rat.not_lt, Rat.div_lt_iff hb', Rat.not_lt,
          ← Rat.intCast_mul, Rat.intCast_le_intCast]
        exact hle
      have h2 : (Rat.divInt (a : Int) (b : Int)).floor < (a : Int) / (b : Int) + 1 := by
        rw [Rat.floor_lt_iff, Rat.divInt_eq_div, Rat.div_lt_iff hb', ← Rat.intCast_mul,
          Rat.intCast_lt_intCast]
        exact hlt
      omega
  rw [h, hf]
  exact Int.toNat_natCast (a / b)

/-- `LDG-33`: at a whole rate the date every writer stores, and the cancellation worker compares
with the clock, is `Provisiond.Runway.runwayUntil` at the derivation's own instant and the meter's
mark, with nothing protected. The clock and the mark are separate arguments on both sides: a mark
behind the clock never stands in for it. -/
@[req "LDG-33"]
theorem runway_until_is_the_ldg33_derivation {mr : MachineRecord} {rate : Nat} (now reserved : Nat)
    (h : mr.providerRate = (rate : Rat)) :
    mr.deriveRunway now (reserved : Int) =
      Runway.runwayUntil Runway.current now (some mr.mark) reserved 0 rate := by
  simp only [MachineRecord.deriveRunway, MachineRecord.secondsBought, h, floor_natDiv,
    Runway.runwayUntil, Runway.runwayStart, Runway.current, ite_true, Option.getD_some,
    Runway.runwaySeconds, Runway.usableSats, Nat.sub_zero]

/-- `OPS-41`: the worker's comparison is `Provisiond.Runway.abortDate`, "strictly in the future", at
the instant it reads the clock. -/
@[req "OPS-41"]
theorem worker_abort_is_ops41 {mr : MachineRecord} {rate : Nat} (now reserved : Nat)
    (h : mr.providerRate = (rate : Rat)) :
    decide (now < mr.deriveRunway now (reserved : Int)) =
      Runway.abortDate Runway.current now (some mr.mark) reserved 0 rate := by
  rw [runway_until_is_the_ldg33_derivation now reserved h]; rfl

/-- What a date is worth in money: from the instant it was derived, or from the mark if that is
later, up to the date, every second is already reserved at the machine's rate. Seconds the meter had
not posted by then are not in it: they fall on the same commitment first, and the clamp leaves what
it cannot pay to the operator. -/
@[req "LDG-33"]
theorem derived_runway_is_paid_from_the_derivation_on {mr : MachineRecord} {now t : Nat} {usable : Int}
    (hpos : 0 < mr.providerRate) (h0 : 0 ≤ usable) (ht : t ≤ mr.deriveRunway now usable) :
    mr.providerRate * ((t - max now mr.mark : Nat) : Rat) ≤ (usable : Rat) := by
  have h0 := rat_intCast_nonneg h0
  simp only [MachineRecord.deriveRunway, MachineRecord.secondsBought] at ht
  generalize hq : (usable : Rat) / mr.providerRate = q at ht
  have hle : t - max now mr.mark ≤ q.floor.toNat := by omega
  have hmul : mr.providerRate * q = (usable : Rat) := by
    rw [← hq, Rat.mul_comm, Rat.div_mul_cancel (by grind)]
  have hq0 : 0 ≤ q := by
    apply Classical.byContradiction
    intro hn
    have := Rat.mul_pos hpos (show 0 < -q by grind)
    grind
  have hfl : ((q.floor.toNat : Nat) : Rat) ≤ q := by
    have h1 : (0 : Int) ≤ q.floor := Rat.le_floor_iff.mpr (by simpa using hq0)
    rw [rat_natCast_eq_intCast, Int.toNat_of_nonneg h1]
    exact Rat.floor_le q
  have := rat_mul_le_mul_of_nonneg_left (Rat.le_of_lt hpos) (Rat.le_trans (rat_natCast_mono hle) hfl)
  rwa [hmul] at this

/-- `LDG-16`: runway is a date. Once the stored one is reached, the resource is not covered,
whatever amount is still written in its commitment, and with no episode open the sweep takes it. A
machine no open commitment funds is in the same place: its date is never ahead of the clock,
whoever's commitment is open under its id. -/
@[req "LDG-16"]
theorem expired_or_unrelated_runway_is_due_for_the_sweep {s : SystemState} {m : MachineId}
    {mr : MachineRecord} (hr : Reach current s) (hm : s.db.machines m = some mr)
    (hLive : (s.env.res mr.key).status = .billing)
    (hc : mr.runwayUntil ≤ s.env.now ∨ ¬Funding s.db.books m mr)
    (he : openEpisodeOn s.db m = false) :
    ¬TrackedWithActiveRunway s mr.key ∧ SweepDue s mr.key := by
  have hl := (reach_wf hr).live
  have hg : mr.gone = false := by
    cases hg : mr.gone with
    | false => rfl
    | true => have := hl.gone m mr hm hg; rw [hLive] at this; cases this
  have hd : mr.runwayUntil ≤ s.env.now := hc.elim id (fun hn =>
    Nat.le_of_not_lt (fun hlt => hn (hl.runway.backed m mr hm hg hlt)))
  refine ⟨?_, m, mr, hm, rfl, hg, hd, he⟩
  rintro ⟨m', mr', hm', hk, hf⟩
  obtain rfl := hl.uniqueKey m' m mr' mr hm' hm hk
  rw [hm] at hm'; cases hm'
  have := hf.2; omega

/-- Time alone ends runway. With no meter posting and nothing written to the store, the resource
stops being covered at the instant the stored date is reached. -/
@[req "LDG-16"]
theorem runway_expires_without_a_posting {s : SystemState} {m : MachineId} {mr : MachineRecord}
    {dt : Nat} {priced : List CurrencyId} (hr : Reach current s)
    (hm : s.db.machines m = some mr) (hLive : (s.env.res mr.key).status = .billing)
    (hdate : mr.runwayUntil ≤ s.env.now + dt) (he : openEpisodeOn s.db m = false) :
    ∃ s', Step current s (.elapse dt priced) s' ∧ s'.db = s.db ∧
      ¬TrackedWithActiveRunway s' mr.key ∧ SweepDue s' mr.key := by
  have hstep : Step current s (.elapse dt priced)
      { s with env := s.env.elapse dt false priced, lastDispatches := [] } := rfl
  refine ⟨_, hstep, rfl, expired_or_unrelated_runway_is_due_for_the_sweep (hr.step hstep) hm ?_
    (.inl hdate) he⟩
  dsimp only; rw [res_elapse, elapse_status]; exact hLive

/-- `OPS-48`: whatever the provider bills has a row with runway left on the clock, an open episode, an
unresolved create or report, or is what the exhaustion sweep selects next; failing all of those a
recovery incident's alarm is up. A halted account is not accepted as cover. -/
@[req "OPS-48"]
theorem no_silent_zombie_billing {s : SystemState} {key : ResourceKey} (hr : Reach current s)
    (hLive : (s.env.res key).status = .billing) :
    TrackedWithActiveRunway s key ∨ HasOpenEpisodeOrReconciliation s.db key ∨
    SweepDue s key ∨ IncidentAlarmActive s.db := by
  have hwf := reach_wf hr
  rcases hwf.covered key hLive with (⟨m, mr, hm, hk⟩ | h | h) | h
  · by_cases hf : Funded s.env.now s.db.books m mr
    · exact .inl ⟨m, mr, hm, hk, hf⟩
    · cases he : openEpisodeOn s.db m with
      | true => exact .inr (.inl (.inl ⟨m, mr, hm, hk, he⟩))
      | false =>
        have hg : mr.gone = false := by
          cases hg : mr.gone with
          | false => rfl
          | true =>
            have := hwf.live.gone m mr hm hg
            rw [hk, hLive] at this
            cases this
        refine .inr (.inr (.inl ⟨m, mr, hm, hk, hg, Nat.le_of_not_lt (fun hlt => hf ?_), he⟩))
        exact ⟨hwf.live.runway.backed m mr hm hg hlt, hlt⟩
  · exact .inr (.inl (.inr (.inl h)))
  · exact .inr (.inl (.inr (.inr h)))
  · exact .inr (.inr (.inr h))

private theorem openEpisode_set {db db' : Db} {m : MachineId} {eid : EpisodeId}
    (h : db'.episodeList = assocSet db.episodeList eid { machine := m, state := .attempting }) :
    openEpisodeOn db' m = true := by
  simp only [openEpisodeOn, h, List.any_eq_true]
  exact ⟨_, assocGet_mem (assocGet_set_self _ _ _), by simp [Tables.Episode.isOpen]⟩

/-- Some episode id is always unused. -/
theorem fresh_episode_id (l : List (EpisodeId × EpisodeRecord)) :
    ∃ eid, assocGet l eid = none := by
  have hb : ∃ n, ∀ p ∈ l, p.1.n < n := by
    induction l with
    | nil => exact ⟨0, fun _ h => by cases h⟩
    | cons p ps ih =>
      obtain ⟨n, hn⟩ := ih
      refine ⟨max n (p.1.n + 1), fun q hq => ?_⟩
      rcases List.mem_cons.mp hq with rfl | hq
      · omega
      · have := hn q hq; omega
  obtain ⟨n, hn⟩ := hb
  refine ⟨⟨n⟩, ?_⟩
  cases h : assocGet l ⟨n⟩ with
  | none => rfl
  | some v => exact absurd (hn _ (assocGet_mem h)) (Nat.lt_irrefl n)

/-- `SweepDue` is acted on: outside an incident, and while the machine's currency has a rate, the
sweep is admitted on that machine under any unused id, and it leaves an open episode. This is
`OPS-48`'s "a later sweep may open a fresh episode". -/
@[req "OPS-48"]
theorem sweep_opens_an_episode {s : SystemState} {key : ResourceKey} (hr : Reach current s)
    (hDue : SweepDue s key) (hNoAlarm : ¬IncidentAlarmActive s.db)
    (hRate : ∀ m mr, s.db.machines m = some mr → mr.key = key → mr.currency ∈ s.env.rated) :
    ∃ m eid, assocGet s.db.episodeList eid = none ∧ ∀ acked, ∃ s',
      Step current s (.exec (.sweepExhausted m eid) acked) s' ∧
      HasOpenEpisodeOrReconciliation s'.db key := by
  obtain ⟨m, mr, hm, hk, hg, hf, he⟩ := hDue
  obtain ⟨eid, hfresh⟩ := fresh_episode_id s.db.episodeList
  refine ⟨m, eid, hfresh, fun acked => ?_⟩
  have hrun : s.running = true := by
    cases h : s.running with
    | true => rfl
    | false => exact absurd ((reach_wf hr).heldStopped h) hNoAlarm
  have hfro : sweepFrozen s = false := by
    unfold sweepFrozen
    cases hi : s.db.incident with
    | none => rfl
    | some inc =>
      cases hc : inc.closedAt with
      | none => exact absurd ⟨inc, hi, hc⟩ hNoAlarm
      | some _ => simp [hc]
  have hfb : datePassed current s.env.now s.db.books m mr = true := by simp [datePassed, current, hf]
  have hcur := hRate m mr hm hk
  refine ⟨commit s { env := s.env, db := { s.db with
    episodeList := assocSet s.db.episodeList eid { machine := m, state := .attempting } } } acked, by
    simp only [Step, step?, hrun, ite_true, applyCommand, cmdSweep, hm, hfresh, hg, hfb, hcur, he,
      hfro, and_self, Option.map_some], ?_⟩
  simp only [db_commit]
  exact .inl ⟨m, mr, hm, hk, openEpisode_set rfl⟩

/-- `OPS-48`'s abandoned row on a resource that may still be billing: the close is admitted, it is
permanent, the fence its episode holds is cleared with it, and the resource is still not silent
afterwards. -/
@[req "OPS-48"]
theorem abandoned_close_is_admitted_and_not_silent {s : SystemState} {eid : EpisodeId}
    {ep : EpisodeRecord} {mr : MachineRecord} (hr : Reach current s) (hrun : s.running = true)
    (hep : assocGet s.db.episodeList eid = some ep) (hst : ep.state = .uncertain)
    (hm : s.db.machines ep.machine = some mr) (acked dated : Bool) :
    ∃ s', Step current s (.exec (.episodeEvent eid (.resolved .abandoned dated)) acked) s' ∧
      assocGet s'.db.episodeList eid = some { ep with state := .closed .abandoned } ∧
      s'.db.machines ep.machine =
        some { mr with fencedBy := if mr.fencedBy = some eid then none else mr.fencedBy } ∧
      ((s'.env.res mr.key).status = .billing →
        TrackedWithActiveRunway s' mr.key ∨ HasOpenEpisodeOrReconciliation s'.db mr.key ∨
        SweepDue s' mr.key ∨ IncidentAlarmActive s'.db) := by
  have hstep : Step current s (.exec (.episodeEvent eid (.resolved .abandoned dated)) acked)
      (commit s { env := s.env, db := { s.db with
        episodeList := assocSet s.db.episodeList eid { ep with state := .closed .abandoned }
        machineList := assocSet s.db.machineList ep.machine
          { mr with fencedBy := if mr.fencedBy = some eid then none else mr.fencedBy } } } acked) := by
    simp [Step, step?, hrun, applyCommand, cmdEpisode, hep, hm, hst, saysGone, Tables.episodeStep,
      Tables.close]
  refine ⟨_, hstep, ?_, ?_, fun hb => no_silent_zombie_billing (hr.step hstep) hb⟩
  · simp only [db_commit, assocGet_set_self]
  · simp only [db_commit, Db.machines, assocGet_set_self]

/-! ## The operator's exposure -/

/-- The operator's whole exposure on a resource is the provider charge no posting covers plus what the
operator absorbed. The absorbed part is a term of its own: a clamp or a late fee can never make the
exposure look smaller. -/
@[req "LDG-66"]
theorem operator_exposure_is_unbilled_plus_absorbed (s : SystemState) (key : ResourceKey) :
    operatorExposure s key = unbilledProviderCost s key + (s.db.books.absorbedOn key : Rat) := by
  have h : ((s.db.books.usageComputed key + s.db.books.feeComputed key : Int) : Rat) =
      ((s.db.books.customerDebited key + s.db.books.absorbedOn key : Int) : Rat) :=
    congrArg _ (sumPostings_split s.db.books.postings key)
  rw [Rat.intCast_add, Rat.intCast_add] at h
  simp only [operatorExposure, unbilledProviderCost]
  grind

/-- `LDG-35`, for every provider resource and across any run of failovers. No row is assumed: a
resource whose create was lost with an unacknowledged commit is bounded by the same expression, and
its whole time since the order is in the two clocks. For whatever outage length `outageSecs`, metering
or recovery lag `lagSecs` and unposted fees `lateFees` the deployment kept to, unbilled provider cost
is at most the rate over both durations plus those fees plus one satoshi of rounding, and the
operator's whole exposure is at most that plus what it absorbed. The three are hypotheses about the
world. No transition refuses to exceed them: `elapsed_time_is_never_refused`. -/
@[req "LDG-35"]
theorem bounded_operator_exposure_under_crash_failover {s : SystemState} {key : ResourceKey}
    {outageSecs lagSecs lateFees : Nat} (hr : Reach current s)
    (hOutage : (s.env.res key).outageUnmetered ≤ outageSecs)
    (hLag : (s.env.res key).runUnmetered ≤ lagSecs)
    (hFees : (s.env.res key).feesUnposted ≤ lateFees) :
    unbilledProviderCost s key ≤
      (s.env.res key).rate * ((outageSecs + lagSecs : Nat) : Rat) + ((lateFees : Int) : Rat) + 1 ∧
    operatorExposure s key ≤
      (s.env.res key).rate * ((outageSecs + lagSecs : Nat) : Rat) + ((lateFees : Int) : Rat) + 1 +
        (s.db.books.absorbedOn key : Rat) ∧
    0 ≤ s.db.books.absorbedOn key := by
  have hwf := reach_wf hr
  have hl := hwf.live
  have hrate : 0 ≤ (s.env.res key).rate := by
    by_cases ha : (s.env.res key).status = .absent
    · rw [hwf.world.idle key ha]; decide
    · exact Rat.le_of_lt (hwf.world.rated key ha)
  have hfee : ((s.env.res key).feesCharged : Int) ≤ s.db.books.feeComputed key + (lateFees : Int) := by
    have := hl.fees key; omega
  have hfee := Rat.intCast_le_intCast.mpr hfee
  rw [Rat.intCast_add] at hfee
  have htime : (s.env.res key).rate * ((s.env.res key).billedSecs : Rat) ≤
      (s.env.res key).rate * ((outageSecs + lagSecs : Nat) : Rat) +
        (s.db.books.usageComputed key : Rat) + 1 := by
    by_cases hrow : ∃ m mr, s.db.machines m = some mr ∧ mr.key = key
    · obtain ⟨m, mr, hm, rfl⟩ := hrow
      obtain ⟨_, hc0, _, hbound⟩ := hl.meter m mr hm
      rw [(hl.row m mr hm).2.1] at hbound
      have hgap := hl.gap m mr hm
      have hle : (s.env.res mr.key).billedSecs ≤ mr.meteredSecs + (outageSecs + lagSecs) := by omega
      have hcast := rat_natCast_mono hle
      rw [rat_natCast_add] at hcast
      have hmul := rat_mul_le_mul_of_nonneg_left hrate hcast
      rw [Rat.mul_add] at hmul
      grind
    · have hgap := hl.gapNoRow key (fun m mr hm hk => hrow ⟨m, mr, hm, hk⟩)
      have hle : (s.env.res key).billedSecs ≤ outageSecs + lagSecs := by omega
      have hmul := rat_mul_le_mul_of_nonneg_left hrate (rat_natCast_mono hle)
      have hu := rat_intCast_nonneg (usageComputed_nonneg hl.books key)
      grind
  have hub : unbilledProviderCost s key ≤
      (s.env.res key).rate * ((outageSecs + lagSecs : Nat) : Rat) + ((lateFees : Int) : Rat) + 1 := by
    simp only [unbilledProviderCost, Resource.charged]
    grind
  refine ⟨hub, ?_, sumPostings_nonneg (fun p hp => ?_)⟩
  · rw [operator_exposure_is_unbilled_plus_absorbed]; grind
  · have := hl.books.postingsWf p hp
    simp only [Posting.absorbed]; split <;> omega

/-- A resource with no row is exposed in full: everything the provider charged for it, time and fees,
is the operator's, it is positive as soon as a second has been billed, and it is not silent. An
unresolved create or a pass's report names it, or a recovery incident is still open and its pass has
yet to look. -/
@[req "OPS-48"]
theorem unrecorded_resource_is_exposed_in_full {s : SystemState} {key : ResourceKey}
    (hr : Reach current s) (hno : Unrecorded s.db key) :
    operatorExposure s key = (s.env.res key).charged ∧
    ((s.env.res key).status = .billing →
      (0 < (s.env.res key).billedSecs → 0 < operatorExposure s key) ∧
      (s.db.Awaits key ∨ key ∈ s.db.reports ∨ IncidentAlarmActive s.db)) := by
  have hwf := reach_wf hr
  have he : operatorExposure s key = (s.env.res key).charged := by
    have h0 : ((0 : Int) : Rat) = 0 := rfl
    rw [operatorExposure, hwf.live.unpaid key hno, h0]; grind
  refine ⟨he, fun hb => ⟨fun hsecs => ?_, ?_⟩⟩
  · have hrate := hwf.world.rated key (by rw [hb]; decide)
    have hs : (0 : Rat) < ((s.env.res key).billedSecs : Rat) := by
      have h1 := rat_natCast_mono (show 1 ≤ (s.env.res key).billedSecs from hsecs)
      have h2 : ((1 : Nat) : Rat) = 1 := rfl
      grind
    have hm := Rat.mul_pos hrate hs
    have hf := rat_intCast_nonneg (Int.natCast_nonneg (s.env.res key).feesCharged)
    rw [he, Resource.charged]; grind
  · rcases hwf.covered key hb with (⟨m, mr, hm, hk⟩ | h | h) | h
    · exact absurd hk (hno m mr hm)
    · exact .inl h
    · exact .inr (.inl h)
    · exact .inr (.inr h)

/-- Provider time passes under every guard setting, account status and store, and every billing
resource is charged for all of it. -/
@[req "LDG-35"]
theorem elapsed_time_is_never_refused (g : Guards) (s : SystemState) (dt : Nat)
    (priced : List CurrencyId) :
    ∃ s', Step g s (.elapse dt priced) s' ∧ ∀ key, (s.env.res key).status = .billing →
      (s'.env.res key).billedSecs = (s.env.res key).billedSecs + dt := by
  refine ⟨_, rfl, fun key hb => ?_⟩
  dsimp only
  rw [res_elapse]
  simp [Resource.elapse, hb]

/-! ## Failover -/

/-- `STO-54`: a caught-up standby is promoted whatever the outage's length, with the account's state
playing no part. The guard that keeps acknowledged commits never bounds time. -/
@[req "STO-54"]
theorem caught_up_failover_admits_any_outage {s : SystemState} {req : Establishment}
    (hr : Reach current s)
    (hfresh : ∀ inc ∈ s.db.incident.toList ++ s.db.pastIncidents, inc.incidentId ≠ req.incidentId)
    (hpred : (openIncident s.db).map (·.incidentId) = req.predecessor)
    (outageSecs : Nat) (hnow : req.restoreInstant = s.env.now + outageSecs) (acked : Bool) :
    ∃ s', Step current s
      (.crashAndFailover req outageSecs ⟨s.history, s.wal.length⟩ acked) s' := by
  have hwf := reach_wf hr
  have hnone : (retryCandidates current s.db).find?
      (fun inc => decide (inc.incidentId = req.incidentId)) = none := by
    rw [List.find?_eq_none]
    intro inc hi; simpa using hfresh inc (List.mem_append_left _ hi)
  have hpast : s.db.pastIncidents.all
      (fun inc => decide (inc.incidentId ≠ req.incidentId)) = true := by
    rw [List.all_eq_true]
    intro inc hi; simpa using hfresh inc (List.mem_append_right _ hi)
  have hlen : s.history.length = s.wal.length := by simp [SystemState.history]
  have hprem : PromotionPremise current s ⟨s.history, s.wal.length⟩ := by
    refine ⟨⟨by simp [hlen], by rw [← hlen]; simp⟩, fun _ ack ha hrec => ?_⟩
    exact ⟨hwf.acksRecord ack ha, (retains_live hwf.acksRecord).2 ack ha hrec⟩
  exact ⟨_, by
    simp only [Step, step?, stepFailover, hnone]
    exact if_pos ⟨⟨hprem, hpred⟩, hnow, hpast⟩⟩

/-- `STO-7`: after any failover or establishment retry, every acknowledged commit is in the
surviving history and leaves there exactly the store it left before. On a promotion the membership
is `Provisiond.WalHistory.acknowledged_in_designated_prefix`, applied to the promoted replica; the
unacknowledged tail may be lost. -/
@[req "STO-7"]
theorem sync_failover_preserves_acknowledged_commits {s s' : SystemState} {req : Establishment}
    {outageSecs : Nat} {replica : WalHistory.Replica} {acked : Bool} {ack : WalHistory.Ack}
    (hr : Reach current s)
    (hStep : Step current s (.crashAndFailover req outageSecs replica acked) s')
    (hmem : ack ∈ s.acks) (hAck : WalHistory.Acknowledged ack) :
    ack.commit ∈ s'.history ∧
    snapAt s'.base s'.wal (ack.index + 1) = snapAt s.base s.wal (ack.index + 1) := by
  have hwf := reach_wf hr
  have hidx := (retains_live hwf.acksRecord).2 ack hmem hAck
  unfold Step at hStep
  simp only [step?, stepFailover] at hStep
  split at hStep
  · split at hStep
    · simp only [current, ite_true, Option.some.injEq] at hStep
      subst hStep
      refine ⟨?_, snapAt_append (by omega)⟩
      simp only [SystemState.history, commit, List.map_append]
      exact List.mem_append_left _ (List.mem_of_getElem? (hwf.acksRecord ack hmem))
    · cases hStep
  · split at hStep
    · rename_i hc
      cases hStep
      obtain ⟨⟨⟨hprefix, hsync⟩, _⟩, _⟩ := hc
      have hrep : WalHistory.Replicated ack.commit replica :=
        WalHistory.acknowledged_in_designated_prefix hAck (hsync rfl ack hmem) hprefix
      have hlt := (hsync rfl ack hmem hAck).2
      constructor
      · simp only [SystemState.history, commit, truncate, List.map_append, List.map_take]
        refine List.mem_append_left _ ?_
        have hin : ack.commit ∈ replica.durable := hrep
        rw [hprefix.2] at hin
        simpa only [SystemState.history, List.map_take] using hin
      · simp only [commit, truncate]
        rw [snapAt_append (by simp only [List.length_take]; omega), snapAt_take (by omega)]
    · cases hStep

/-- The consequence for money: when the last commit was acknowledged, a failover leaves every
ledger, posting and meter position where it was. -/
@[req "STO-7"]
theorem sync_failover_preserves_metered_commits {s s' : SystemState} {req : Establishment}
    {outageSecs : Nat} {replica : WalHistory.Replica} {acked : Bool} {ack : WalHistory.Ack}
    (hr : Reach current s)
    (hStep : Step current s (.crashAndFailover req outageSecs replica acked) s')
    (hmem : ack ∈ s.acks) (hAck : WalHistory.Acknowledged ack)
    (hlast : ack.index + 1 = s.wal.length) :
    s'.db.books = s.db.books ∧ s'.db.machineList = s.db.machineList := by
  have hkeep := (sync_failover_preserves_acknowledged_commits hr hStep hmem hAck).2
  unfold Step at hStep
  simp only [step?, stepFailover] at hStep
  split at hStep
  · split at hStep
    · simp only [current, ite_true, Option.some.injEq] at hStep
      subst hStep
      rw [db_commit_running]; exact ⟨rfl, rfl⟩
    · cases hStep
  · split at hStep
    · rename_i hc
      cases hStep
      obtain ⟨⟨⟨hprefix, hsync⟩, _⟩, _⟩ := hc
      have hlt := (hsync rfl ack hmem hAck).2
      have hle : replica.reportedEnd ≤ s.wal.length := by
        simpa [SystemState.history] using hprefix.1
      have heq : replica.reportedEnd = s.wal.length := by omega
      rw [db_commit_running, heq]
      exact ⟨rfl, rfl⟩
    · cases hStep

/-- An acknowledged commit stays acknowledged through a failover. -/
private theorem ack_survives {s s' : SystemState} {req : Establishment} {outageSecs : Nat}
    {replica : WalHistory.Replica} {acked : Bool} {ack : WalHistory.Ack}
    (hStep : Step current s (.crashAndFailover req outageSecs replica acked) s')
    (hmem : ack ∈ s.acks) (hAck : WalHistory.Acknowledged ack) : ack ∈ s'.acks := by
  unfold Step at hStep
  simp only [step?, stepFailover] at hStep
  split at hStep
  · split at hStep
    · simp only [current, ite_true, Option.some.injEq] at hStep
      subst hStep
      exact List.mem_append_left _ hmem
    · cases hStep
  · split at hStep
    · rename_i hc
      cases hStep
      refine List.mem_append_left _ (List.mem_filter.mpr ⟨hmem, ?_⟩)
      simpa using (hc.1.1.2 rfl ack hmem hAck).2
    · cases hStep

/-- A row an acknowledged commit left is in every later store, for the same resource. -/
@[req "STO-7"]
theorem acknowledged_row_is_never_lost {s : SystemState} {ack : WalHistory.Ack} {m : MachineId}
    {mr : MachineRecord} (hr : Reach current s) (hmem : ack ∈ s.acks)
    (hAck : WalHistory.Acknowledged ack)
    (hrow : (snapAt s.base s.wal (ack.index + 1)).machines m = some mr) :
    ∃ mr', s.db.machines m = some mr' ∧ mr'.key = mr.key := by
  have hwf := reach_wf hr
  have := (retains_live hwf.acksRecord).2 ack hmem hAck
  exact (hwf.rows (ack.index + 1) s.wal.length (by omega) (Nat.le_refl _)).rows m mr hrow

/-- `STO-7` and `LDG-35` together: a machine whose provisioning commit was acknowledged still has its
row after any failover, at the rate the provider bills, so its exposure is the unmetered part only.
The rows a failover can lose are the unacknowledged ones, and
`unrecorded_resource_is_exposed_in_full` says what those cost. -/
@[req "STO-7"]
theorem acknowledged_machine_exposure_after_failover {s s' : SystemState} {req : Establishment}
    {down : Nat} {replica : WalHistory.Replica} {acked : Bool} {ack : WalHistory.Ack}
    {m : MachineId} {mr : MachineRecord} {outageSecs lagSecs lateFees : Nat} (hr : Reach current s)
    (hStep : Step current s (.crashAndFailover req down replica acked) s')
    (hmem : ack ∈ s.acks) (hAck : WalHistory.Acknowledged ack)
    (hrow : (snapAt s.base s.wal (ack.index + 1)).machines m = some mr)
    (hOutage : (s'.env.res mr.key).outageUnmetered ≤ outageSecs)
    (hLag : (s'.env.res mr.key).runUnmetered ≤ lagSecs)
    (hFees : (s'.env.res mr.key).feesUnposted ≤ lateFees) :
    ∃ mr', s'.db.machines m = some mr' ∧ mr'.key = mr.key ∧
      operatorExposure s' mr.key ≤
        mr'.providerRate * ((outageSecs + lagSecs : Nat) : Rat) + ((lateFees : Int) : Rat) + 1 +
          (s'.db.books.absorbedOn mr.key : Rat) := by
  have hr' := hr.step hStep
  obtain ⟨mr', hm', hk⟩ := acknowledged_row_is_never_lost hr' (ack_survives hStep hmem hAck) hAck
    ((sync_failover_preserves_acknowledged_commits hr hStep hmem hAck).2 ▸ hrow)
  refine ⟨mr', hm', hk, ?_⟩
  rw [((reach_wf hr').live.row m mr' hm').2.1, hk]
  exact (bounded_operator_exposure_under_crash_failover hr' hOutage hLag hFees).2.1

/-- `STO-56`: repeating establishment with the id the store holds, on any replica and after any
delay, leaves the whole store as it was: step marks, passes, grace and evidence included. -/
@[req "STO-56"]
theorem matching_establishment_changes_nothing {s s' : SystemState} {req : Establishment}
    {outageSecs : Nat} {replica : WalHistory.Replica} {acked : Bool} {inc : RecoveryIncident}
    (hi : s.db.incident = some inc) (hid : inc.incidentId = req.incidentId)
    (hStep : Step current s (.crashAndFailover req outageSecs replica acked) s') :
    s'.db = s.db ∧ inc.restoreInstant = req.restoreInstant ∧ inc.supersedes = req.predecessor := by
  unfold Step at hStep
  have hfind : (retryCandidates current s.db).find?
      (fun inc => decide (inc.incidentId = req.incidentId)) = some inc := by
    simp [retryCandidates, current, hi, hid]
  simp only [step?, stepFailover, hfind] at hStep
  split at hStep
  · rename_i hc
    simp only [current, ite_true, Option.some.injEq] at hStep
    subst hStep
    exact ⟨db_commit_running _ _ _ _, hc.2, hc.1⟩
  · cases hStep

/-- `STO-56`: a retry that names the latest incident with another restore instant or another
predecessor is refused. -/
@[req "STO-56"]
theorem mismatched_retry_is_refused {s s' : SystemState} {req : Establishment} {outageSecs : Nat}
    {replica : WalHistory.Replica} {acked : Bool} {inc : RecoveryIncident}
    (hi : s.db.incident = some inc) (hid : inc.incidentId = req.incidentId)
    (hne : inc.restoreInstant ≠ req.restoreInstant ∨ inc.supersedes ≠ req.predecessor) :
    ¬Step current s (.crashAndFailover req outageSecs replica acked) s' := fun hStep => by
  obtain ⟨_, h1, h2⟩ := matching_establishment_changes_nothing hi hid hStep
  exact hne.elim (· h1) (· h2)

/-- `STO-56`: a superseded incident's establishment cannot be replayed. Whatever instant and
predecessor it brings, and whether or not the newer incident was ever acknowledged, it is refused. -/
@[req "STO-56"]
theorem superseded_incident_retry_is_refused {s s' : SystemState} {req : Establishment}
    {outageSecs : Nat} {replica : WalHistory.Replica} {acked : Bool} {old : RecoveryIncident}
    (hold : old ∈ s.db.pastIncidents) (hid : old.incidentId = req.incidentId)
    (hcur : ∀ inc, s.db.incident = some inc → inc.incidentId ≠ req.incidentId) :
    ¬Step current s (.crashAndFailover req outageSecs replica acked) s' := by
  intro hStep
  unfold Step at hStep
  have hnone : (retryCandidates current s.db).find?
      (fun inc => decide (inc.incidentId = req.incidentId)) = none := by
    rw [List.find?_eq_none]
    intro inc hi
    simpa using hcur inc (by simpa [retryCandidates, current] using hi)
  simp only [step?, stepFailover, hnone] at hStep
  split at hStep
  · rename_i hc
    have := List.all_eq_true.mp hc.2.2 old hold
    simp [hid] at this
  · cases hStep

/-- `STO-56`: "No component starts between closing R and establishing the new record." Stopped
components start on one kind of step alone: an acknowledged establishment, first or repeated, of the
incident that is then the store's latest, naming its own restore instant and predecessor. -/
@[req "STO-56"]
theorem components_start_only_on_the_latest_incident {s s' : SystemState} {ev : Event}
    (hStep : Step current s ev s') (hstopped : s.running = false) (hrun : s'.running = true) :
    ∃ req outageSecs replica inc, ev = .crashAndFailover req outageSecs replica true ∧
      s'.db.incident = some inc ∧ inc.incidentId = req.incidentId ∧
      inc.restoreInstant = req.restoreInstant ∧ inc.supersedes = req.predecessor := by
  unfold Step at hStep
  cases ev with
  | exec cmd acked => simp [step?, hstopped] at hStep
  | elapse dt priced => cases hStep; rw [hstopped] at hrun; cases hrun
  | request acc => simp [step?, hstopped] at hStep
  | reply acc answered =>
    simp only [step?] at hStep
    split at hStep
    · cases hStep; rw [hstopped] at hrun; cases hrun
    · cases hStep
  | dispatchCancellation eid =>
    simp only [step?, stepCancel] at hStep
    repeat' split at hStep
    all_goals first
      | (rename_i hc; exact absurd hc.1 (by simp [hstopped]))
      | cases hStep
  | providerStop key =>
    simp only [step?] at hStep
    split at hStep
    · cases hStep; rw [hstopped] at hrun; cases hrun
    · cases hStep
  | processRestart => cases hStep; rw [hstopped] at hrun; cases hrun
  | crashAndFailover req outageSecs replica acked =>
    simp only [step?, stepFailover] at hStep
    split at hStep
    · rename_i held hf
      split at hStep
      · rename_i hc
        simp only [current, ite_true, Option.some.injEq] at hStep
        subst hStep
        simp only [hstopped, Bool.false_or] at hrun
        subst hrun
        have hin := List.mem_of_find?_eq_some hf
        have hid := List.find?_some hf
        refine ⟨req, outageSecs, replica, held, rfl, ?_, by simpa using hid, hc.2, hc.1⟩
        rw [db_commit_running]
        simpa [retryCandidates, current] using hin
      · cases hStep
    · split at hStep
      · cases hStep
        dsimp only at hrun
        subst hrun
        exact ⟨req, outageSecs, replica, _, rfl, by rw [db_commit_running]; rfl, rfl, rfl, rfl⟩
      · cases hStep

/-! ## The recovery close -/

theorem Attestation.qualifies_iff {s : SystemState} {inc : RecoveryIncident} {att : Attestation} :
    att.qualifies s inc = true ↔ att.Qualifies s inc := by
  simp only [Attestation.qualifies, Attestation.Qualifies, List.any_eq_true, List.mem_range]
  constructor
  · rintro ⟨i, hi, h⟩
    cases hw : s.wal[i]? with
    | none => simp [hw] at h
    | some p =>
      simp only [hw, Bool.and_eq_true, decide_eq_true_eq] at h
      exact ⟨i, hi, p.2, by rw [hw, ← h.1], h.2⟩
  · rintro ⟨i, hi, db, hw, hst⟩
    exact ⟨i, hi, by simp [hw, hst]⟩

theorem terminationEvidence_iff {s : SystemState} {inc : RecoveryIncident} {acc : AccountId} :
    terminationEvidence s inc acc = true ↔ TerminationEvidence s inc acc := by
  unfold terminationEvidence TerminationEvidence
  cases inc.terminatedAtEstablishment with
  | some accs => simp
  | none => simp [Attestation.qualifies_iff]

/-- `STO-56`, for an actual close. The step closes the one open incident it names, and on the live
store: step (3) is marked, the grace has ended, no parent waits, every configured account has its
second pass or is terminated on establishment evidence with nothing outstanding, and every currency
with a machine priced in it is discharged. -/
@[req "STO-56"]
theorem recovery_close_requires_valid_attestation {s s' : SystemState} {id : Nat} {acked : Bool}
    (hStep : Step current s (.exec (.closeIncident id) acked) s') :
    ∃ inc, s.db.incident = some inc ∧ inc.incidentId = id ∧ inc.closedAt = none ∧
      s'.db.incident = some { inc with closedAt := some s.env.now } ∧
      inc.stepsCompleted = 3 ∧ (∃ t, inc.graceEndsAt = some t ∧ t ≤ s.env.now) ∧
      s.db.waitingParents = [] ∧
      (∀ acc, (s.env.credentialOf acc).isSome = true →
        acc ∈ inc.secondPass ∨
        (s.db.status acc = .terminated ∧ TerminationEvidence s inc acc ∧
          ¬OutstandingWork s.db acc)) ∧
      (∀ m mr, s.db.machines m = some mr → CurrencyDischarged s inc mr.currency) := by
  unfold Step at hStep
  simp only [step?, applyCommand] at hStep
  split at hStep
  · cases hc : cmdClose current s id with
    | none => simp [hc] at hStep
    | some eff =>
      simp only [hc, Option.map_some, Option.some.injEq] at hStep
      subst hStep
      obtain ⟨inc, hi, ho, h1, h2, ⟨t, ht, hle⟩, h4, h5, h6, he⟩ := cmdClose_some hc
      subst he
      refine ⟨inc, hi, h1, ho, by rw [db_commit], h2, ⟨t, ht, hle⟩, h4, fun acc hacc => ?_,
        fun m mr hm => h6 (m, mr) (assocGet_mem hm)⟩
      cases hcr : s.env.credentialOf acc with
      | none => rw [hcr] at hacc; cases hacc
      | some cred =>
        simp only [current, ite_true, List.all_eq_true] at h5
        have hd := h5 (acc, cred) (assocGet_mem hcr)
        simp only [accountDischarged, Bool.not_true, Bool.false_or, Bool.or_eq_true,
          Bool.and_eq_true, decide_eq_true_eq, List.contains_iff_mem, Bool.not_eq_true',
          decide_eq_false_iff_not, terminationEvidence_iff] at hd
        exact hd.imp_right (fun h => ⟨h.1.1, h.1.2, h.2⟩)
  · cases hStep

/-- `STO-56` and `OPS-48` together: the step that closes an incident takes the alarm down, and
everything the provider still bills is covered without it. -/
@[req "STO-56"]
theorem no_silent_zombie_billing_after_recovery_close {s s' : SystemState} {id : Nat}
    {acked : Bool} {key : ResourceKey} (hr : Reach current s)
    (hStep : Step current s (.exec (.closeIncident id) acked) s')
    (hLive : (s'.env.res key).status = .billing) :
    ¬IncidentAlarmActive s'.db ∧
    (TrackedWithActiveRunway s' key ∨ HasOpenEpisodeOrReconciliation s'.db key ∨
      SweepDue s' key) := by
  obtain ⟨inc, _, _, _, hi', _⟩ := recovery_close_requires_valid_attestation hStep
  have hno : ¬IncidentAlarmActive s'.db := by
    rintro ⟨i, h1, h2⟩
    rw [hi'] at h1; cases h1; cases h2
  refine ⟨hno, ?_⟩
  rcases no_silent_zombie_billing (hr.step hStep) hLive with h | h | h | h
  · exact .inl h
  · exact .inr (.inl h)
  · exact .inr (.inr h)
  · exact absurd h hno

private theorem grace_ended {s : SystemState} {inc : RecoveryIncident} (h : sweepFrozen s = false)
    (hi : s.db.incident = some inc) (ho : inc.closedAt = none) :
    ∃ t, inc.graceEndsAt = some t ∧ t ≤ s.env.now := by
  simp only [sweepFrozen, hi, ho, Option.isNone_none, Bool.true_and] at h
  cases hg : inc.graceEndsAt with
  | none => simp [hg] at h
  | some t => simp only [hg, decide_eq_false_iff_not] at h; exact ⟨t, rfl, by omega⟩

private theorem grace_spent {s : SystemState} {inc : RecoveryIncident} {cur : CurrencyId}
    (h : pausedGraceOver s cur = true) (hi : s.db.incident = some inc) (ho : inc.closedAt = none) :
    RateGraceSpent s inc cur := by
  simpa only [pausedGraceOver, hi, ho, Option.isSome_none, Bool.false_or, decide_eq_true_eq] using h

/-- `OPS-41` step 3, in full: the decision follows the date derived from the later of now and the
mark, not the stored one the sweep read. Strictly in the future, the date is written, the episode
closes as `funded` and the row is left unfenced. Otherwise the commitment buys not one second from
now on, and the row is fenced under the episode. No other outcome is admitted. -/
@[req "OPS-41"]
theorem decision_follows_the_rederived_date {s s' : SystemState} {eid : EpisodeId} {acked : Bool}
    (hStep : Step current s (.exec (.decideCancellation eid) acked) s') :
    ∃ ep mr, assocGet s.db.episodeList eid = some ep ∧ s.db.machines ep.machine = some mr ∧
      mr.gone = false ∧ sweepFrozen s = false ∧ s'.env = s.env ∧ s'.db.books = s.db.books ∧
      ((s.env.now < mr.deriveRunway s.env.now (s.db.books.usable ep.machine mr) ∧
          assocGet s'.db.episodeList eid = some { ep with state := .closed .funded } ∧
          s'.db.machineList = assocSet s.db.machineList ep.machine
            { mr with
              runwayUntil := mr.deriveRunway s.env.now (s.db.books.usable ep.machine mr)
              fencedBy := none }) ∨
        (mr.mark ≤ s.env.now ∧ mr.secondsBought (s.db.books.usable ep.machine mr) = 0 ∧
          pausedGraceOver s mr.currency = true ∧ s'.db.episodeList = s.db.episodeList ∧
          s'.db.machineList = assocSet s.db.machineList ep.machine
            { mr with fencedBy := some eid })) := by
  unfold Step at hStep
  simp only [step?, applyCommand, cmdDecide] at hStep
  split at hStep
  · split at hStep
    · cases hStep
    · rename_i ep hep
      split at hStep
      · cases hStep
      · rename_i mr hm
        have hw : workerDate current s.env.now s.db.books ep.machine mr =
            mr.deriveRunway s.env.now (s.db.books.usable ep.machine mr) := rfl
        rw [hw] at hStep
        split at hStep
        · rename_i hc
          refine ⟨ep, mr, hep, hm, hc.2.1, hc.2.2.2.1, ?_⟩
          split at hStep
          · rename_i hlt
            simp only [Option.map_some, Option.some.injEq] at hStep
            subst hStep
            rw [db_commit]
            exact ⟨rfl, rfl, .inl ⟨hlt, assocGet_set_self _ _ _, rfl⟩⟩
          · rename_i hge
            split at hStep
            · rename_i hp
              simp only [Option.map_some, Option.some.injEq] at hStep
              subst hStep
              rw [db_commit]
              simp only [MachineRecord.deriveRunway] at hge
              exact ⟨rfl, rfl, .inr ⟨by omega, by omega, hp rfl, rfl, rfl⟩⟩
            · cases hStep
        · cases hStep
  · cases hStep

/-- `OPS-41`: while the commitment buys a single second from now, the worker never fences, however
far the meter lags and however long ago the stored date passed. -/
@[req "OPS-41"]
theorem worker_never_fences_a_machine_with_runway {s s' : SystemState} {eid : EpisodeId}
    {acked : Bool} {ep : EpisodeRecord} {mr : MachineRecord}
    (hStep : Step current s (.exec (.decideCancellation eid) acked) s')
    (hep : assocGet s.db.episodeList eid = some ep) (hm : s.db.machines ep.machine = some mr)
    (hb : 0 < mr.secondsBought (s.db.books.usable ep.machine mr)) :
    assocGet s'.db.episodeList eid = some { ep with state := .closed .funded } ∧
    ∃ mr', s'.db.machines ep.machine = some mr' ∧ mr'.fencedBy = none ∧
      s'.env.now < mr'.runwayUntil := by
  obtain ⟨ep', mr', hep', hm', _, _, he, _, h⟩ := decision_follows_the_rederived_date hStep
  rw [hep] at hep'; cases hep'
  rw [hm] at hm'; cases hm'
  rcases h with ⟨hlt, h1, h2⟩ | ⟨_, h0, _⟩
  · exact ⟨h1, _, by rw [machines_set h2, if_pos rfl], rfl, by rw [he]; exact hlt⟩
  · omega

/-- `OPS-36`'s survival: an extension that commits before the fence aborts the cleanup. The machine
is then funded by the extension's own commitment, holding exactly what it was opened with, with its
date ahead of the clock and no fence, and every ledger still balances against the deposits. -/
@[req "OPS-36"]
theorem extension_before_the_fence_aborts_cleanup {s s₁ s₂ : SystemState} {tid : TenantId}
    {order : OperationId} {amount : Int} {a₁ a₂ : Bool} {eid : EpisodeId} {ep : EpisodeRecord}
    {mr : MachineRecord} (hr : Reach current s)
    (hep : assocGet s.db.episodeList eid = some ep) (hm : s.db.machines ep.machine = some mr)
    (hExt : Step current s (.exec (.openRunway tid ep.machine order amount) a₁) s₁)
    (hbuys : 0 < mr.secondsBought amount)
    (hDec : Step current s₁ (.exec (.decideCancellation eid) a₂) s₂) :
    assocGet s₂.db.episodeList eid = some { ep with state := .closed .funded } ∧
    (∃ mr₂, s₂.db.machines ep.machine = some mr₂ ∧ mr₂.key = mr.key ∧ mr₂.fencedBy = none ∧
      Funded s₂.env.now s₂.db.books ep.machine mr₂) ∧
    s₂.db.books.commitment tid ep.machine = some ⟨mr.key.1, order, .extension, amount⟩ ∧
    s₂.db.books.totalDeposits - s₂.db.books.customerDebits = s₂.db.books.tenantBalances := by
  obtain ⟨mr₀, hm₀, hx, _, _, hc, hm₁, he₁, _, _⟩ := extension_opens_its_own_commitment hr hExt
  rw [hm] at hm₀; cases hm₀
  have hr₂ := (hr.step hExt).step hDec
  have hus : s₁.db.books.usable ep.machine (mr.rederived s.env.now s₁.db.books ep.machine) = amount := by
    have hc' : s₁.db.books.commitment mr.tenant ep.machine = _ := hx.1 ▸ hc
    simp [Books.usable, MachineRecord.rederived, hc', Commitment.Funds]
  obtain ⟨h1, _⟩ := worker_never_fences_a_machine_with_runway hDec (he₁ ▸ hep) hm₁ (by
    rw [hus]; exact hbuys)
  obtain ⟨ep', mr', hep', hm', _, _, he, hbk, h⟩ := decision_follows_the_rederived_date hDec
  rw [he₁, hep] at hep'; cases hep'
  rw [hm₁] at hm'; cases hm'
  refine ⟨h1, ?_, hbk ▸ hc, (reach_wf hr₂).live.books.balance⟩
  rcases h with ⟨hlt, _, h2⟩ | ⟨_, h0, _⟩
  · have hm₂ := (machines_set h2 ep.machine).trans (if_pos rfl)
    have hc₂ : s₂.db.books.commitment mr.tenant ep.machine =
        some ⟨mr.key.1, order, .extension, amount⟩ := by rw [hbk, hx.1]; exact hc
    exact ⟨_, hm₂, rfl, rfl, ⟨_, hc₂, rfl, .inr rfl⟩, by rw [he]; exact hlt⟩
  · have hb : 0 < (mr.rederived s.env.now s₁.db.books ep.machine).secondsBought amount := hbuys
    rw [hus] at h0; omega

/-- That extension is admitted: before the fence, on a machine whose original commitment is gone,
any unused order and any positive amount the tenant has available will do. An open cleanup episode
does not refuse it. -/
@[req "LDG-62"]
theorem extension_is_admitted_before_the_fence {s : SystemState} {tid : TenantId} {m : MachineId}
    {mr : MachineRecord} {t : TenantState} {order : OperationId} {amount : Int} (acked : Bool)
    (hrun : s.running = true) (hm : s.db.machines m = some mr) (hx : extendable s tid mr)
    (ht : s.db.tenants tid = some t) (hc : t.commitments m = none) (ho : order ∉ s.env.issued)
    (h0 : 0 < amount) (hle : amount ≤ t.available) :
    ∃ s', Step current s (.exec (.openRunway tid m order amount) acked) s' := by
  have ht' : assocGet s.db.books.tenantList tid = some t := ht
  have hb : ∃ b, bookOpen current s.db.books tid m order mr.key.1 .extension amount = some b := by
    simp only [bookOpen, ht', hc, current, ite_true]
    exact ⟨_, if_pos ⟨by omega, hle⟩⟩
  obtain ⟨b, hb⟩ := hb
  exact ⟨_, by
    simp only [Step, step?, hrun, ite_true, applyCommand, cmdOpenRunway, hm, hb, Option.map_some]
    rw [if_pos ⟨hx, ho, h0⟩]; rfl⟩

/-- `OPS-42` and `STO-7`: the provider call comes after an acknowledged fence. Whatever sent it,
some acknowledged commit already holds the row fenced under this very episode. -/
@[req "STO-7"]
theorem cancellation_waits_for_an_acknowledged_fence {s s' : SystemState} {eid : EpisodeId}
    (hStep : Step current s (.dispatchCancellation eid) s') :
    ∃ ep mr ack, assocGet s.db.episodeList eid = some ep ∧ s.db.machines ep.machine = some mr ∧
      mr.fencedBy = some eid ∧ ack ∈ s.acks ∧ WalHistory.Acknowledged ack ∧
      fencedUnder (snapAt s.base s.wal (ack.index + 1)) eid ep.machine = true ∧
      sweepFrozen s = false ∧ pausedGraceOver s mr.currency = true ∧
      DispatchedToProvider s' mr.key.1 ∧ (eid, ep.machine) ∈ s'.env.cancelsSent ∧ s'.db = s.db := by
  unfold Step at hStep
  simp only [step?, stepCancel] at hStep
  split at hStep
  · cases hStep
  · rename_i ep hep
    split at hStep
    · cases hStep
    · rename_i mr hm
      split at hStep
      · rename_i hc
        obtain ⟨_, _, _, hf, hz, hp, ha, _⟩ := hc
        cases hStep
        obtain ⟨ack, hack, h⟩ := List.any_eq_true.mp (ha rfl)
        simp only [Bool.and_eq_true] at h
        exact ⟨ep, mr, ack, hep, hm, hf, hack, h.1, h.2, hz, hp rfl, List.mem_singleton.mpr rfl,
          List.mem_cons_self, rfl⟩
      · cases hStep

/-- `STO-7` and `OPS-42`: a cancellation once sent stands in every state reached afterwards,
failovers included. Its episode is still there for its machine, open with the row fenced under it,
or closed for a reason other than fresh funding. -/
@[req "STO-7"]
theorem sent_cancellation_keeps_its_fence {s : SystemState} {eid : EpisodeId} {m : MachineId}
    (hr : Reach current s) (h : (eid, m) ∈ s.env.cancelsSent) :
    ∃ ep, assocGet s.db.episodeList eid = some ep ∧ ep.machine = m ∧
      ((∃ r, ep.state = .closed r ∧ r ≠ .funded) ∨
        (ep.state.isOpen = true ∧ ∃ mr, s.db.machines m = some mr ∧ mr.fencedBy = some eid)) :=
  (reach_wf hr).sent _ h _ (retains_live (reach_wf hr).acksRecord)

/-- `OPS-42`'s race, closed for good: from the moment a cancellation has been sent, and across every
later commit, restart and failover, no extension of either form is admitted on its machine while the
episode is open. -/
@[req "OPS-42"]
theorem no_extension_races_a_sent_cancellation {s : SystemState} {eid : EpisodeId} {m : MachineId}
    {ep : EpisodeRecord} (hr : Reach current s) (h : (eid, m) ∈ s.env.cancelsSent)
    (hep : assocGet s.db.episodeList eid = some ep) (ho : ep.state.isOpen = true) :
    (∀ tid amount acked s', ¬Step current s (.exec (.extendCommitment tid m amount) acked) s') ∧
    (∀ tid order amount acked s',
      ¬Step current s (.exec (.openRunway tid m order amount) acked) s') := by
  obtain ⟨ep', hep', _, hs⟩ := sent_cancellation_keeps_its_fence hr h
  rw [hep] at hep'; cases hep'
  obtain ⟨mr, hm, hf⟩ : ∃ mr, s.db.machines m = some mr ∧ mr.fencedBy = some eid := by
    rcases hs with ⟨r, hc, _⟩ | ⟨_, h⟩
    · rw [hc] at ho; cases ho
    · exact h
  have hx : ∀ tid, ¬extendable s tid mr := fun tid hx => by
    have := hx.2.2.1; rw [hf] at this; cases this
  refine ⟨fun tid amount acked s' hStep => ?_, fun tid order amount acked s' hStep => ?_⟩ <;>
    unfold Step at hStep
  · simp [step?, applyCommand, cmdExtend, hm, hx] at hStep
  · simp [step?, applyCommand, cmdOpenRunway, hm, hx] at hStep

/-- `OPS-41`: with an incident open, a cancellation that is fenced found both ends of the grace
past: `grace_ends_at` on the wall clock, and one re-derivation interval of rate-present time in that
machine's currency. While either is short the worker "writes no new fence, makes no provider call".
An abort, which fences nothing, waits for the first alone. -/
@[req "OPS-41"]
theorem cancellation_waits_for_unspent_grace {s s' : SystemState} {eid : EpisodeId} {acked : Bool}
    {inc : RecoveryIncident}
    (hStep : Step current s (.exec (.decideCancellation eid) acked) s')
    (hi : s.db.incident = some inc) (ho : inc.closedAt = none) :
    ∃ ep mr, assocGet s.db.episodeList eid = some ep ∧ s.db.machines ep.machine = some mr ∧
      mr.gone = false ∧ (∃ t, inc.graceEndsAt = some t ∧ t ≤ s.env.now) ∧ s'.env = s.env ∧
      ((RateGraceSpent s inc mr.currency ∧ s'.db.machineList =
          assocSet s.db.machineList ep.machine { mr with fencedBy := some eid }) ∨
        s'.db.machineList = assocSet s.db.machineList ep.machine
          { mr with
            runwayUntil := mr.deriveRunway s.env.now (s.db.books.usable ep.machine mr)
            fencedBy := none }) := by
  obtain ⟨ep, mr, hep, hm, hg, hz, he, _, h⟩ := decision_follows_the_rederived_date hStep
  refine ⟨ep, mr, hep, hm, hg, grace_ended hz hi ho, he, ?_⟩
  rcases h with ⟨_, _, h⟩ | ⟨_, _, hp, _, h⟩
  · exact .inr h
  · exact .inl ⟨grace_spent hp hi ho, h⟩

/-- The same for the provider call itself, which after a failover may be made under an incident its
fence never saw. -/
@[req "OPS-41"]
theorem dispatch_waits_for_unspent_grace {s s' : SystemState} {eid : EpisodeId}
    {inc : RecoveryIncident} (hStep : Step current s (.dispatchCancellation eid) s')
    (hi : s.db.incident = some inc) (ho : inc.closedAt = none) :
    ∃ ep mr, assocGet s.db.episodeList eid = some ep ∧ s.db.machines ep.machine = some mr ∧
      (∃ t, inc.graceEndsAt = some t ∧ t ≤ s.env.now) ∧ RateGraceSpent s inc mr.currency := by
  obtain ⟨ep, mr, _, hep, hm, _, _, _, _, hz, hp, _⟩ :=
    cancellation_waits_for_an_acknowledged_fence hStep
  exact ⟨ep, mr, hep, hm, grace_ended hz hi ho, grace_spent hp hi ho⟩

private theorem mem_assocSet_of_ne [DecidableEq K] {l : List (K × V)} {k : K} {v : V} {p : K × V}
    (hp : p ∈ l) (hne : p.1 ≠ k) : p ∈ assocSet l k v := by
  induction l with
  | nil => cases hp
  | cons q rest ih =>
    simp only [assocSet]
    rcases List.mem_cons.mp hp with rfl | hp
    · rw [if_neg (Ne.symm hne)]; exact List.mem_cons_self
    · split
      · exact List.mem_cons_of_mem _ hp
      · exact List.mem_cons_of_mem _ (ih hp)

/-- `STO-56` and `OPS-41`: "Closing at the original end alone MUST NOT disable unspent paused grace
for a currency with a live unfenced machine", and a fence is no way round it. If a currency meets
the close's condition after a cancellation's decision, it met it before: the cancellation's own
fence never clears the alarm. -/
@[req "STO-56"]
theorem cancellation_never_discharges_a_currency {s s' : SystemState} {eid : EpisodeId}
    {acked : Bool} {inc : RecoveryIncident} {cur : CurrencyId} (hr : Reach current s)
    (hStep : Step current s (.exec (.decideCancellation eid) acked) s')
    (hi : s.db.incident = some inc) (ho : inc.closedAt = none)
    (hd : CurrencyDischarged s' inc cur) : CurrencyDischarged s inc cur := by
  obtain ⟨ep, mr, _, hm, hg, _, henv, h⟩ := cancellation_waits_for_unspent_grace hStep hi ho
  have hm' : assocGet s.db.machineList ep.machine = some mr := hm
  rcases hd with hd | hd
  · left; simpa only [RateGraceSpent, henv] using hd
  · by_cases hcur : mr.currency = cur
    · rcases h with ⟨hspent, _⟩ | hl
      · exact .inl (hcur ▸ hspent)
      · have hin := assocGet_mem (l := s'.db.machineList) (k := ep.machine)
          (by rw [hl]; exact assocGet_set_self _ _ _)
        rcases hd _ hin hcur with h | h
        · exact absurd h (by simp [hg])
        · exact absurd h (by simp [MachineRecord.fenced])
    · refine .inr (fun p hp hpc => hd p ?_ hpc)
      have hne : p.1 ≠ ep.machine := fun he => hcur (by
        have := mem_assocGet (reach_wf hr).live.noDupMachines (show (p.1, p.2) ∈ _ from hp)
        rw [he, hm'] at this; cases this
        exact hpc)
      rcases h with ⟨_, hl⟩ | hl <;> rw [hl] <;> exact mem_assocSet_of_ne hp hne

private theorem command_keeps_alarm {g : Guards} {s : SystemState} {eff : Effect} {acked : Bool}
    {cmd : Command} (h : applyCommand g s acked cmd = some eff)
    (hne : ∀ id, cmd ≠ .closeIncident id) (ha : IncidentAlarmActive s.db) :
    IncidentAlarmActive eff.db := by
  obtain ⟨inc, hi, ho⟩ := ha
  have same : ∀ {db : Db}, db.incident = s.db.incident → IncidentAlarmActive db :=
    fun hd => ⟨inc, hd ▸ hi, ho⟩
  have books : ∀ {ob : Option Books}, onBooks s ob = some eff → IncidentAlarmActive eff.db := by
    intro ob ho
    cases ob with
    | none => cases ho
    | some b => cases ho; exact same rfl
  have row : ∀ {m f}, onRow s m f = some eff → IncidentAlarmActive eff.db := by
    intro m f ho
    unfold onRow at ho
    split at ho
    · cases ho
    · rename_i mr _
      cases hf : f mr with
      | none => simp [hf] at ho
      | some _ => simp only [hf, Option.map_some, Option.some.injEq] at ho; subst ho; exact same rfl
  cases cmd <;> simp only [applyCommand] at h
  case closeIncident id => exact absurd rfl (hne id)
  case recordAttestation att =>
    obtain ⟨i, i', h1, h2, h3, h4⟩ := onIncident_some h
    subst h4
    split at h3
    · cases h3; exact ⟨_, rfl, h2⟩
    · cases h3
  case markStep =>
    simp only [cmdMarkStep, hi, ho] at h
    split at h
    · split at h
      · cases h; exact ⟨_, rfl, by first | rfl | exact ho⟩
      · split at h
        · cases h; exact ⟨_, rfl, by first | rfl | exact ho⟩
        · cases h; exact ⟨_, rfl, by first | rfl | exact ho⟩
    · cases h
  case accountPass acc =>
    simp only [cmdPass, hi] at h
    split at h
    · split at h
      · cases h; exact ⟨_, rfl, ho⟩
      · split at h
        · cases h; exact ⟨_, rfl, ho⟩
        · cases h
    · cases h
  all_goals first
    | exact books h
    | exact row h
    | (try simp only [cmdOpen, cmdExtend, cmdOpenRunway, cmdRelease, cmdFee, cmdMeter, cmdProvision,
        cmdAmbiguous, cmdObserved, cmdAbsent, cmdDismiss, cmdSweep, cmdDecide, cmdEpisode, cmdGone, cmdStatus, cmdTerminated,
        cmdRefusal, cmdReplace] at h
       repeat' split at h
       all_goals first
         | exact books h
         | (obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp h; exact same rfl)
         | (cases h; exact same rfl)
         | cases h
         | (cases h; split <;> exact same rfl))

/-- `STO-56`: nothing but an admitted close takes the alarm down. No pass, attestation, step mark,
failover, restart or passage of time does. -/
@[req "STO-56"]
theorem alarm_clears_only_at_the_close {s s' : SystemState} {ev : Event}
    (hStep : Step current s ev s') (ha : IncidentAlarmActive s.db)
    (hn : ¬IncidentAlarmActive s'.db) : ∃ id acked, ev = .exec (.closeIncident id) acked := by
  unfold Step at hStep
  cases ev with
  | exec cmd acked =>
    simp only [step?] at hStep
    split at hStep
    · cases he : applyCommand current s acked cmd with
      | none => simp [he] at hStep
      | some eff =>
        simp only [he, Option.map_some, Option.some.injEq] at hStep
        subst hStep
        rw [db_commit] at hn
        apply Classical.byContradiction
        intro hx
        exact hn (command_keeps_alarm he (fun id hc => hx ⟨id, acked, by rw [hc]⟩) ha)
    · cases hStep
  | elapse dt priced => cases hStep; exact absurd ha hn
  | reply acc answered =>
    simp only [step?] at hStep
    split at hStep
    · cases hStep; exact absurd ha hn
    · cases hStep
  | dispatchCancellation eid =>
    obtain ⟨_, _, _, _, _, _, _, _, _, _, _, _, _, he⟩ :=
      cancellation_waits_for_an_acknowledged_fence hStep
    exact absurd ha (he ▸ hn)
  | request acc =>
    simp only [step?] at hStep
    split at hStep
    · cases hStep; exact absurd ha hn
    · cases hStep
  | providerStop key =>
    simp only [step?] at hStep
    split at hStep
    · cases hStep; exact absurd ha hn
    · cases hStep
  | processRestart => cases hStep; exact absurd ha hn
  | crashAndFailover req outageSecs replica acked =>
    exfalso
    simp only [step?, stepFailover] at hStep
    split at hStep
    · split at hStep
      · simp only [current, ite_true, Option.some.injEq] at hStep
        subst hStep
        rw [db_commit_running] at hn
        exact hn ha
      · cases hStep
    · split at hStep
      · cases hStep
        rw [db_commit_running] at hn
        exact hn ⟨_, rfl, rfl⟩
      · cases hStep

/-! ## Refused credentials -/

private theorem command_dispatch {g : Guards} {s : SystemState} {eff : Effect} {acked : Bool}
    {cmd : Command} {acc : AccountId} (h : applyCommand g s acked cmd = some eff)
    (hd : acc ∈ eff.dispatched) : mayDispatch g s acc = true := by
  have books : ∀ {ob : Option Books}, onBooks s ob = some eff → eff.dispatched = [] := by
    intro ob ho
    cases ob with
    | none => cases ho
    | some b => cases ho; rfl
  have row : ∀ {m f}, onRow s m f = some eff → eff.dispatched = [] := by
    intro m f ho
    unfold onRow at ho
    split at ho
    · cases ho
    · rename_i mr _
      cases hf : f mr with
      | none => simp [hf] at ho
      | some _ => simp only [hf, Option.map_some, Option.some.injEq] at ho; subst ho; rfl
  cases cmd <;> simp only [applyCommand] at h
  case closeIncident id =>
    obtain ⟨_, _, _, _, _, _, _, _, _, he⟩ := cmdClose_some h
    subst he; cases hd
  case recordAttestation att =>
    obtain ⟨_, _, _, _, _, he⟩ := onIncident_some h
    subst he; cases hd
  case provisionMachine =>
    unfold cmdProvision at h
    split at h
    · cases h
    · split at h
      · rename_i hc
        obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp h
        cases List.mem_singleton.mp hd; exact hc.1.2.1
      · cases h
  case ambiguousCreate =>
    unfold cmdAmbiguous at h
    split at h
    · cases h
    · split at h
      · rename_i hc; cases h; cases List.mem_singleton.mp hd; exact hc.1.2.1
      · cases h
  case accountPass =>
    unfold cmdPass at h
    split at h
    · cases h
    · split at h
      · rename_i hc
        split at h
        · cases h; cases List.mem_singleton.mp hd; exact hc.2
        · split at h
          · cases h; cases List.mem_singleton.mp hd; exact hc.2
          · cases h
      · cases h
  all_goals first
    | (rw [books h] at hd; cases hd)
    | (rw [row h] at hd; cases hd)
    | (try simp only [cmdOpen, cmdExtend, cmdOpenRunway, cmdRelease, cmdFee, cmdMeter, cmdObserved,
        cmdAbsent, cmdDismiss, cmdSweep, cmdDecide, cmdEpisode, cmdGone, cmdStatus, cmdTerminated, cmdRefusal, cmdReplace,
        cmdMarkStep] at h
       repeat' split at h
       all_goals first
         | (rw [books h] at hd; cases hd)
         | (obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp h; cases hd)
         | (cases h; cases hd)
         | cases h)

/-- Every request any transition sends passed `mayDispatch`: an order, a cancellation and an account
pass alike. -/
theorem dispatch_was_permitted {g : Guards} {s s' : SystemState} {ev : Event} {acc : AccountId}
    (hStep : Step g s ev s') (hd : DispatchedToProvider s' acc) : mayDispatch g s acc = true := by
  unfold Step at hStep
  unfold DispatchedToProvider at hd
  cases ev with
  | exec cmd acked =>
    simp only [step?] at hStep
    split at hStep
    · cases he : applyCommand g s acked cmd with
      | none => simp [he] at hStep
      | some eff =>
        simp only [he, Option.map_some, Option.some.injEq] at hStep
        subst hStep
        exact command_dispatch he hd
    · cases hStep
  | elapse dt priced => cases hStep; cases hd
  | reply a answered =>
    simp only [step?] at hStep
    split at hStep
    · cases hStep; cases hd
    · cases hStep
  | dispatchCancellation eid =>
    simp only [step?, stepCancel] at hStep
    split at hStep
    · cases hStep
    · split at hStep
      · cases hStep
      · split at hStep
        · rename_i hc; cases hStep; cases List.mem_singleton.mp hd; exact hc.2.2.2.2.2.2.2
        · cases hStep
  | request a =>
    simp only [step?] at hStep
    split at hStep
    · rename_i hc; cases hStep; cases List.mem_singleton.mp hd; exact hc.2
    · cases hStep
  | providerStop key =>
    simp only [step?] at hStep
    split at hStep
    · cases hStep; cases hd
    · cases hStep
  | processRestart => cases hStep; cases hd
  | crashAndFailover req outageSecs replica acked =>
    simp only [step?, stepFailover] at hStep
    split at hStep
    · split at hStep
      · split at hStep <;> (cases hStep; cases hd)
      · cases hStep
    · split at hStep
      · cases hStep; cases hd
      · cases hStep

/-- `PRV-41`: while an account is recorded `credentials_rejected`, no transition sends it a
request, in or out of recovery, and closing an incident sends nothing to anyone. -/
@[req "PRV-41"]
theorem auth_halted_refuses_recovery_dispatch {s s' : SystemState} {ev : Event} {acc : AccountId}
    (hAuth : s.db.status acc = .authHalted) (hStep : Step current s ev s') :
    ¬DispatchedToProvider s' acc := by
  intro hd
  have := (mayDispatch_current (dispatch_was_permitted hStep hd)).1
  rw [hAuth] at this
  cases this

/-- `PRV-41`: one refusal stops the credential. Every account configured with it is recorded
`credentials_rejected`, or was already `terminated`, and no later transition from there reaches any
of them: not an order, not a cancellation, not a recovery pass. -/
@[req "PRV-41"]
theorem refusal_stops_every_account_on_the_credential {s s' : SystemState} {acc : AccountId}
    {cred : CredentialId} {acked : Bool} (hc : s.env.credentialOf acc = some cred)
    (hStep : Step current s (.exec (.authRefusal acc) acked) s') :
    ∀ sib, s.env.credentialOf sib = some cred →
      (s'.db.status sib = .authHalted ∨ s'.db.status sib = .terminated) ∧
      cred ∈ s'.env.stoppedCredentials ∧
      ∀ ev s'', Step current s' ev s'' → ¬DispatchedToProvider s'' sib := by
  intro sib hs
  unfold Step at hStep
  simp only [step?, applyCommand, cmdRefusal, hc] at hStep
  split at hStep
  · split at hStep
    case isFalse => cases hStep
    simp only [Option.map_some, Option.some.injEq] at hStep
    have hstat : s'.db.status sib = .authHalted ∨ s'.db.status sib = .terminated := by
      subst hStep
      rw [db_commit]
      by_cases ht : s.db.status sib = .terminated
      · rcases status_refused (s := s) (acc := acc) (cred := cred) (db := { s.db with
          statusList := refusedAccounts current s acc cred ++ s.db.statusList }) rfl sib with h | h
        · exact .inl h
        · exact .inr (h.trans ht)
      · left
        have hin : sib ∈ (s.env.credentials.filter (fun p => decide (p.2 = cred) &&
            decide (s.db.status p.1 ≠ .terminated))).map (·.1) :=
          List.mem_map.mpr ⟨(sib, cred), List.mem_filter.mpr ⟨assocGet_mem hs, by simp [ht]⟩, rfl⟩
        simp only [Db.status, assocGet_append]
        rw [refused_eq, assocGet_const_mem hin]
        rfl
    refine ⟨hstat, by subst hStep; exact List.mem_cons_self, fun ev s'' h hd => ?_⟩
    have := (mayDispatch_current (dispatch_was_permitted h hd)).1
    rcases hstat with h | h <;> rw [h] at this <;> cases this
  · cases hStep

/-- The process's own stop, read by credential: while it stands, an account configured with the
credential is not reached even if the store says nothing about it. -/
@[req "PRV-41"]
theorem stopped_credential_refuses_dispatch {s s' : SystemState} {ev : Event} {acc : AccountId}
    {cred : CredentialId} (hc : s.env.credentialOf acc = some cred)
    (hStop : cred ∈ s.env.stoppedCredentials) (hStep : Step current s ev s') :
    ¬DispatchedToProvider s' acc := fun hd =>
  ((mayDispatch_current (dispatch_was_permitted hStep hd)).2 cred hc).1 hStop

/-! ### Before the first acceptance -/

/-- The requests outstanding on a credential, over every account configured with it. -/
@[req "PRV-41"]
def Env.requestsOn (e : Env) (cred : CredentialId) : List AccountId :=
  e.pending.filter (fun a => decide (e.credentialOf a = some cred))

private theorem requestsOn_nil {e : Env} {cred : CredentialId} (h : e.outstandingOn cred = false) :
    e.requestsOn cred = [] := by
  simp only [Env.outstandingOn, List.any_eq_false] at h
  exact List.filter_eq_nil_iff.mpr h

/-- What a command does to the requests outstanding: it may retire some, accept a credential, or
start a process afresh. It never adds one. -/
private theorem command_requests {g : Guards} {s : SystemState} {eff : Effect} {acked : Bool}
    {cmd : Command} (h : applyCommand g s acked cmd = some eff) :
    eff.env.pending = [] ∨ (eff.env.credentials = s.env.credentials ∧
      (∀ c ∈ s.env.accepted, c ∈ eff.env.accepted) ∧ eff.env.pending.Sublist s.env.pending) := by
  have same : ∀ {e : Env}, e.credentials = s.env.credentials → e.accepted = s.env.accepted →
      e.pending = s.env.pending → e.pending = [] ∨ (e.credentials = s.env.credentials ∧
      (∀ c ∈ s.env.accepted, c ∈ e.accepted) ∧ e.pending.Sublist s.env.pending) :=
    fun h1 h2 h3 => .inr ⟨h1, fun _ h => h2 ▸ h, h3 ▸ List.Sublist.refl _⟩
  have acc : ∀ {e : Env} (a : AccountId), e.credentials = s.env.credentials →
      e.accepted = s.env.accepted → e.pending = s.env.pending →
      (e.accept a).pending = [] ∨ ((e.accept a).credentials = s.env.credentials ∧
      (∀ c ∈ s.env.accepted, c ∈ (e.accept a).accepted) ∧
        (e.accept a).pending.Sublist s.env.pending) := by
    intro e a h1 h2 h3
    unfold Env.accept
    split
    · exact same h1 h2 h3
    · exact .inr ⟨h1, fun _ h => List.mem_cons_of_mem _ (h2 ▸ h), h3 ▸ List.Sublist.refl _⟩
  have books : ∀ {ob : Option Books}, onBooks s ob = some eff → eff.env = s.env := by
    intro ob ho
    cases ob with
    | none => cases ho
    | some b => cases ho; rfl
  have row : ∀ {m f}, onRow s m f = some eff → eff.env = s.env := by
    intro m f ho
    unfold onRow at ho
    split at ho
    · cases ho
    · rename_i mr _
      cases hf : f mr with
      | none => simp [hf] at ho
      | some _ => simp only [hf, Option.map_some, Option.some.injEq] at ho; subst ho; rfl
  cases cmd <;> simp only [applyCommand] at h
  case closeIncident id =>
    obtain ⟨_, _, _, _, _, _, _, _, _, he⟩ := cmdClose_some h
    subst he; exact same rfl rfl rfl
  case recordAttestation att =>
    obtain ⟨_, _, _, _, _, he⟩ := onIncident_some h
    subst he; exact same rfl rfl rfl
  case authRefusal a =>
    unfold cmdRefusal at h
    split at h
    · cases h
    · split at h
      · cases h; exact .inr ⟨rfl, fun _ h => h, List.erase_sublist⟩
      · cases h
  case replaceCredential a cred =>
    unfold cmdReplace at h
    split at h
    · cases h; exact .inl rfl
    · cases h
  all_goals first
    | (rw [books h]; exact same rfl rfl rfl)
    | (rw [row h]; exact same rfl rfl rfl)
    | (try simp only [cmdOpen, cmdExtend, cmdOpenRunway, cmdRelease, cmdFee, cmdMeter, cmdProvision,
        cmdAmbiguous, cmdObserved, cmdAbsent, cmdDismiss, cmdSweep, cmdDecide, cmdEpisode, cmdGone,
        cmdStatus, cmdTerminated, cmdMarkStep, cmdPass] at h
       repeat' split at h
       all_goals first
         | (rw [books h]; exact same rfl rfl rfl)
         | (obtain ⟨_, _, rfl⟩ := Option.map_eq_some_iff.mp h
            first | exact same rfl rfl rfl | exact acc _ rfl rfl rfl)
         | (cases h; first | exact same rfl rfl rfl | exact acc _ rfl rfl rfl)
         | cases h
         | (cases h; split <;> exact same rfl rfl rfl))

private theorem requestsOn_mono {e e' : Env} {cred : CredentialId}
    (hc : e'.credentials = e.credentials) (hp : e'.pending.Sublist e.pending) :
    (e'.requestsOn cred).length ≤ (e.requestsOn cred).length := by
  have : ∀ a, e'.credentialOf a = e.credentialOf a := fun a => by simp only [Env.credentialOf, hc]
  simp only [Env.requestsOn, this]
  exact (hp.filter _).length_le

private theorem requestsOn_accept (e : Env) (acc : AccountId) (cred : CredentialId) :
    (e.accept acc).requestsOn cred = e.requestsOn cred ∧
      (cred ∈ e.accepted → cred ∈ (e.accept acc).accepted) := by
  unfold Env.accept
  split
  · exact ⟨rfl, id⟩
  · exact ⟨rfl, List.mem_cons_of_mem _⟩

/-- Sending one more is allowed only where the credential is accepted or has none outstanding. -/
private theorem requestsOn_send {s : SystemState} {acc : AccountId} {cred : CredentialId}
    {sent : List (EpisodeId × MachineId)} (hd : mayDispatch current s acc = true)
    (hn : cred ∉ s.env.accepted) (ih : (s.env.requestsOn cred).length ≤ 1) :
    (Env.requestsOn { s.env with pending := acc :: s.env.pending, cancelsSent := sent } cred).length
      ≤ 1 := by
  have hcr : ∀ a, Env.credentialOf { s.env with
      pending := acc :: s.env.pending, cancelsSent := sent } a = s.env.credentialOf a := fun _ => rfl
  simp only [Env.requestsOn, hcr, List.filter_cons]
  split
  · rename_i hc
    have := ((mayDispatch_current hd).2 cred (of_decide_eq_true hc)).2.resolve_left hn
    have := requestsOn_nil this
    simp only [Env.requestsOn] at this
    rw [this]; exact Nat.le_refl 1
  · exact ih

/-- `PRV-41`: until the provider has accepted a credential in this process, at most one request is
outstanding on it, counted over every account that shares it. A restart, a failover and a replaced
credential all start the count and the acceptance afresh. -/
@[req "PRV-41"]
theorem unproven_credential_carries_one_request {s : SystemState} (hr : Reach current s) :
    ∀ cred, cred ∉ s.env.accepted → (s.env.requestsOn cred).length ≤ 1 := by
  have none : ∀ {e : Env} (cred : CredentialId), e.pending = [] → (e.requestsOn cred).length ≤ 1 :=
    fun cred h => by simp [Env.requestsOn, h]
  induction hr with
  | init => exact fun cred _ => none cred rfl
  | step hr hStep ih =>
    rename_i s s' ev
    intro cred hn
    unfold Step at hStep
    cases ev with
    | exec cmd acked =>
      simp only [step?] at hStep
      split at hStep
      · cases he : applyCommand current s acked cmd with
        | none => simp [he] at hStep
        | some eff =>
          simp only [he, Option.map_some, Option.some.injEq] at hStep
          subst hStep
          have hn : cred ∉ eff.env.accepted := hn
          rcases command_requests he with h | ⟨h1, h2, h3⟩
          · exact none cred h
          · exact Nat.le_trans (requestsOn_mono h1 h3) (ih cred (fun h => hn (h2 _ h)))
      · cases hStep
    | elapse dt priced => cases hStep; exact ih cred hn
    | request acc =>
      simp only [step?] at hStep
      split at hStep
      · rename_i hc
        cases hStep
        exact requestsOn_send (sent := s.env.cancelsSent) hc.2 hn (ih cred hn)
      · cases hStep
    | reply acc answered =>
      simp only [step?] at hStep
      split at hStep
      · cases hStep
        dsimp only at hn ⊢
        cases answered with
        | false =>
          exact Nat.le_trans (requestsOn_mono (e := s.env) rfl List.erase_sublist) (ih cred hn)
        | true =>
          simp only [if_true] at hn ⊢
          obtain ⟨h1, h2⟩ := requestsOn_accept
            { s.env with pending := s.env.pending.erase acc } acc cred
          rw [h1]
          exact Nat.le_trans (requestsOn_mono (e := s.env) rfl List.erase_sublist)
            (ih cred (fun h => hn (h2 h)))
      · cases hStep
    | dispatchCancellation eid =>
      simp only [step?, stepCancel] at hStep
      split at hStep
      · cases hStep
      · split at hStep
        · cases hStep
        · split at hStep
          · rename_i hc
            cases hStep
            exact requestsOn_send hc.2.2.2.2.2.2.2 hn (ih cred hn)
          · cases hStep
    | providerStop key =>
      simp only [step?] at hStep
      split at hStep
      · cases hStep; exact ih cred hn
      · cases hStep
    | processRestart => cases hStep; exact none cred rfl
    | crashAndFailover req outageSecs replica acked =>
      simp only [step?, stepFailover] at hStep
      split at hStep
      · split at hStep
        · simp only [current, ite_true, Option.some.injEq] at hStep
          subst hStep; exact none cred rfl
        · cases hStep
      · split at hStep
        · cases hStep; exact none cred rfl
        · cases hStep

/-- `PRV-41`: while that one request is outstanding, nothing else goes out on the credential,
whatever the kind of request and whichever of its accounts it is for: not an order, not a
cancellation, not an account pass. -/
@[req "PRV-41"]
theorem unproven_credential_refuses_a_second_request {s s' : SystemState} {ev : Event}
    {acc sib : AccountId} {cred : CredentialId} (hc : s.env.credentialOf acc = some cred)
    (hs : s.env.credentialOf sib = some cred) (hn : cred ∉ s.env.accepted)
    (hp : sib ∈ s.env.pending) (hStep : Step current s ev s') : ¬DispatchedToProvider s' acc := by
  intro hd
  have h := ((mayDispatch_current (dispatch_was_permitted hStep hd)).2 cred hc).2.resolve_left hn
  simp only [Env.outstandingOn, List.any_eq_false] at h
  exact h sib hp (by simpa using hs)

/-- `PRV-41`: a new process, by restart or by the operator's new credential, starts with no
credential proven and nothing outstanding. -/
@[req "PRV-41"]
theorem new_process_has_proven_no_credential {s s' : SystemState} {ev : Event}
    (hev : ev = .processRestart ∨ ∃ acc cred acked, ev = .exec (.replaceCredential acc cred) acked)
    (hStep : Step current s ev s') : s'.env.accepted = [] ∧ s'.env.pending = [] := by
  unfold Step at hStep
  rcases hev with rfl | ⟨acc, cred, acked, rfl⟩
  · cases hStep; exact ⟨rfl, rfl⟩
  · simp only [step?, applyCommand, cmdReplace] at hStep
    split at hStep
    · split at hStep
      · cases hStep; exact ⟨rfl, rfl⟩
      · cases hStep
    · cases hStep

/-! ## Checking traces -/

/-- Run a finite trace and evaluate a decidable predicate on the state it reaches. -/
def runSatisfies (g : Guards) (s0 : SystemState) (evs : List Event)
    (p : SystemState → Bool) : Bool :=
  match run? g s0 evs with
  | none => false
  | some s => p s

theorem runSatisfies_sound {g : Guards} {s0 : SystemState} {evs : List Event}
    {p : SystemState → Bool} (hr0 : Reach g s0) (hok : runSatisfies g s0 evs p = true) :
    ∃ s, run? g s0 evs = some s ∧ Reach g s ∧ p s = true := by
  unfold runSatisfies at hok
  cases hrun : run? g s0 evs with
  | none => simp [hrun] at hok
  | some s =>
    rw [hrun] at hok
    exact ⟨s, rfl, reach_of_run? hr0 hrun, hok⟩

end Provisiond.Solvency
