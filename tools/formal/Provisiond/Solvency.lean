import Provisiond.Req
import Provisiond.Types
import Provisiond.Meter
import Provisiond.Ledger
import Provisiond.Tables
import Provisiond.WalHistory
import Provisiond.Runway

/-! Multi-tenant solvency, unseen billing, failover exposure and the recovery close, in one machine
(`LDG-9`, `LDG-16`, `LDG-31`, `LDG-33`, `LDG-35`, `LDG-39`, `LDG-66`, `LDG-67`, `OPS-41`, `OPS-48`,
`PRV-41`, `STO-7`, `STO-54`, `STO-56`).

The state keeps apart what a failover can roll back (`Db`, one per commit in `wal`) and what it
cannot (`Env`: the provider, time, configuration, the process's memory, the operation ids already
used). A failover promotes a prefix of the commit history, so a rolled-back row or posting is really
gone while the provider's charge stands. The headline results, each over every reachable state or
transition:

1. `multi_tenant_ledger_conservation`, `multi_tenant_clamping_and_solvency_floor`: usage, setup,
   operation and first-unit debits all go through `Provisiond.Ledger.clamp`.
2. Every fee names the order it arose under and draws on that order's commitment alone:
   `observed_draws_on_its_own_commitment`, `observed_after_release_is_operator_deficiency`,
   `late_fee_never_draws_on_a_replacement`.
3. `no_silent_zombie_billing`: what the provider bills has runway left on the clock, an open episode,
   an unresolved create or report, or is what the exhaustion sweep selects next, or an incident's
   alarm is up. Runway is a date: `expired_or_unrelated_runway_is_due_for_the_sweep`,
   `runway_expires_without_a_posting`, and `sweep_opens_an_episode` shows the sweep case is acted on.
4. `bounded_operator_exposure_under_crash_failover`, for every provider resource, with or without a
   row, over an outage, a lag and unposted fees given as hypotheses. Exposure is read from the
   provider: `acknowledged_machine_exposure_after_failover` covers the rows a failover keeps and
   `unrecorded_resource_is_exposed_in_full` the resources it orphans.
5. `sync_failover_preserves_acknowledged_commits`, from `Provisiond.WalHistory`'s premises, and
   `matching_establishment_changes_nothing`, `superseded_incident_retry_is_refused`,
   `components_start_only_on_the_latest_incident`.
6. `recovery_close_requires_valid_attestation`, `alarm_clears_only_at_the_close`, and
   `cancellation_never_discharges_a_currency`: a fence is no way round unspent grace.
7. `refusal_stops_every_account_on_the_credential`, `auth_halted_refuses_recovery_dispatch`.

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
* one rate, fixed at the order, stands for both provider cost and customer price, so margin and rate
  outages (`LDG-64`) are absent, as is the protected wind-down amount (`LDG-33`). A cancellation whose
  grace is paused waits here for its rate; the bound that ends such an outage is `LDG-64`'s;
* `OPS-41`'s step 2, which exempts an operator's retry and a suspended tenant from the funding
  re-check: every cancellation here is a funding cancellation;
* a meter that starts at the end of the prepaid unit (`ADR-0033`): here it starts with the billing,
  which can only bring the date forward;
* abandoning an ambiguous create (`OPS-31`), and giving a reported resource a row;
* the quarantine of creates found after a restore: an order whose dispatch record was lost may be
  sent again here, which only adds states;
* `API-63`'s termination is several commands here, not one transaction; this only adds intermediate
  states;
* that the sweep, a pass or the operator eventually acts: the results are about safety and about
  what is admitted, not about liveness.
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
commitment that it "belongs to a different operation and MUST NOT be decremented by this fee". -/
inductive CommitmentPurpose
  | create
  | windDown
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

/-! ## The store -/

/-- A managed machine row. `key` is its provider resource, `order` the create it came from and
`billableFrom` the instant its billing began; `gone` records an evidenced absence and `fenced` is
`machines.destroy_committed` (`OPS-42`). Funding is not a column: it is read from the commitment and
the clock. -/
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
  fenced                : Bool
  unreleasedAttachments : Nat
  deriving DecidableEq, Repr

/-- The instant the machine is metered up to. -/
def MachineRecord.mark (mr : MachineRecord) : Nat := mr.billableFrom + mr.meteredSecs

/-- `LDG-33`'s date, counted from the meter's own position: a commitment that has not been written
since the last meter posting still runs out at the same instant.
`runway_until_is_the_ldg33_derivation` ties it to `Provisiond.Runway.runwayUntil`. -/
@[req "LDG-33"]
def MachineRecord.runwayUntil (mr : MachineRecord) (reserved : Int) : Nat :=
  mr.mark + ((reserved : Rat) / mr.providerRate).floor.toNat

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
`key` names the resource the order would have produced. -/
@[req "LDG-67"]
structure ParkedCreate where
  order     : OperationId
  tenant    : TenantId
  machine   : MachineId
  key       : ResourceKey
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

/-- What a failover cannot roll back: the provider, elapsed time, the deployment's configuration
and the process's own memory. `terminated` holds accounts the provider has ended. `issued` holds
every operation id ever used: an id is generated once, so a rollback does not make one available
again. `pending` holds requests the process has sent and has no reply to. -/
structure Env where
  now                : Nat
  issued             : List OperationId
  pending            : List AccountId
  resources          : List (ResourceKey × Resource)
  terminated         : List AccountId
  credentials        : List (AccountId × CredentialId)
  stoppedCredentials : List CredentialId
  rateTime           : List (CurrencyId × Nat)
  rederivationSecs   : Nat
  visibilitySecs     : Nat
  deriving DecidableEq, Repr

def Env.res (e : Env) (key : ResourceKey) : Resource := (assocGet e.resources key).getD {}

/-- The credential an account is configured with; `none` for an account not configured. -/
@[req "PRV-41"]
def Env.credentialOf (e : Env) (acc : AccountId) : Option CredentialId :=
  assocGet e.credentials acc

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

/-- Time passing. No account status, window or outage length refuses it. -/
def Env.elapse (e : Env) (dt : Nat) (outage : Bool) (priced : List CurrencyId) : Env :=
  { e with
    now := e.now + dt
    resources := e.resources.map (fun p => (p.1, Resource.elapse dt outage p.2))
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
  /-- `LDG-35`: an open authorizes against the live balance rather than an earlier read. -/
  serializedAuth : Bool
  /-- `OPS-27`: an ambiguous create leaves an unresolved record. -/
  trackProviderOrders : Bool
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
  /-- `STO-56`: every configured account is discharged before the close, not just one. -/
  everyAccountDischarged : Bool
  /-- `STO-56`: the terminated-account exception needs evidence from establishment. -/
  requireTerminatedAttestation : Bool
  /-- `PRV-41`: a recorded `credentials_rejected` is read before each dispatch. -/
  haltDispatchOnAuthFailure : Bool
  /-- `PRV-41`: a refusal stops the credential, on every account configured with it. -/
  stopSharedCredential : Bool
  deriving DecidableEq, Repr

/-- Every guard enabled. -/
@[req "LDG-9"]
def current : Guards :=
  { clampAtCommitment := true
    releasedDebitIsOperators := true
    debitsBoundToOrder := true
    sweepReadsClock := true
    serializedAuth := true
    trackProviderOrders := true
    syncCommitFailover := true
    matchingEstablishmentIsNoOp := true
    retryNamesLatestIncident := true
    cancelWaitsForRateTime := true
    everyAccountDischarged := true
    requireTerminatedAttestation := true
    haltDispatchOnAuthFailure := true
    stopSharedCredential := true }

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
    (rederivationSecs visibilitySecs : Nat) : SystemState :=
  { env :=
      { now := 0, issued := [], pending := [], resources := [], terminated := [],
        credentials := credentials, stoppedCredentials := [], rateTime := [],
        rederivationSecs := rederivationSecs,
        visibilitySecs := visibilitySecs }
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

/-- This commitment is the machine's runway now: it was opened for the machine's own order, on the
account the resource bills to, and the date it runs out on has not been reached. `LDG-16`: "An
instant reached has passed". -/
@[req "LDG-16"]
def Commitment.Carries (c : Commitment) (mr : MachineRecord) (now : Nat) : Prop :=
  c.order = mr.order ∧ c.account = mr.key.1 ∧ now < mr.runwayUntil c.reserved

instance (c : Commitment) (mr : MachineRecord) (now : Nat) : Decidable (c.Carries mr now) := by
  unfold Commitment.Carries; infer_instance

/-- The machine has runway left at `now`. A positive remaining amount is not enough: between two
meter postings it is stale, and it may belong to another order. -/
@[req "OPS-48"]
def Funded (now : Nat) (b : Books) (m : MachineId) (mr : MachineRecord) : Prop :=
  ∃ t c, assocGet b.tenantList mr.tenant = some t ∧ t.commitments m = some c ∧ c.Carries mr now

/-- What the sweep and the worker evaluate. Without the guard, the last written amount alone. -/
def funded (g : Guards) (now : Nat) (b : Books) (m : MachineId) (mr : MachineRecord) : Bool :=
  match assocGet b.tenantList mr.tenant with
  | none => false
  | some t =>
    match t.commitments m with
    | none => false
    | some c => if g.sweepReadsClock then decide (c.Carries mr now) else decide (0 < c.reserved)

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

/-- The exhaustion sweep's own predicate: a present machine with no runway and no open episode.
`sweep_opens_an_episode` is what makes this a state the system acts on and not a gap. -/
@[req "OPS-48"]
def SweepDue (s : SystemState) (key : ResourceKey) : Prop :=
  ∃ m mr, s.db.machines m = some mr ∧ mr.key = key ∧ mr.gone = false ∧
    ¬Funded s.env.now s.db.books m mr ∧ openEpisodeOn s.db m = false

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
  | releaseCommitment (tid : TenantId) (m : MachineId)
  | postFee (order : OperationId) (amount : Nat)
  | meterMachine (m : MachineId) (dt : Nat)
  | resetMeterPeriod (m : MachineId)
  | provisionMachine (tid : TenantId) (m : MachineId) (key : ResourceKey) (cur : CurrencyId)
      (rate credit : Rat) (attachments setupFee firstUnit : Nat)
  | ambiguousCreate (tid : TenantId) (m : MachineId) (key : ResourceKey) (rate : Rat)
      (setupFee firstUnit : Nat) (landed : Bool)
  | resolveObserved (order : OperationId) (cur : CurrencyId) (credit : Rat) (attachments : Nat)
  | resolveAbsent (order : OperationId)
  | dismissReport (key : ResourceKey)
  | sweepExhausted (m : MachineId) (eid : EpisodeId)
  | dispatchCancellation (eid : EpisodeId)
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

/-- `LDG-62`: an extension adds to the open commitment from the live balance. -/
@[req "LDG-62"]
def bookExtend (b : Books) (tid : TenantId) (m : MachineId) (amount : Int) : Option Books :=
  match assocGet b.tenantList tid with
  | none => none
  | some t =>
    match t.commitments m with
    | none => none
    | some c =>
      if 0 ≤ amount ∧ amount ≤ t.available then
        some { b with
          tenantList := assocSet b.tenantList tid
            { t with
              available := t.available - amount
              commitmentList := assocSet t.commitmentList m
                { c with reserved := c.reserved + amount } } }
      else none

/-- `LDG-32`: the remaining amount goes back in full. Nothing here checks that the resource has
stopped: `OPS-33` releases a create's commitment while the order is still unresolved, and the
tracking theorem has to hold through that. -/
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
wind-down commitment also pays for. Without the guard only the purpose is compared, and a replacement
create's commitment passes. -/
@[req "LDG-39"]
def Commitment.pays (g : Guards) (c : Commitment) (o : Obligation) : Bool :=
  if g.debitsBoundToOrder then
    decide (c.account = o.resource.1) &&
      (decide (c.order = o.order) || (decide (o.kind = .usage) && decide (c.purpose = .windDown)))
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

/-- A command that touches the books and nothing else. -/
def onBooks (s : SystemState) (b : Option Books) : Option Effect :=
  b.map (fun b' => { env := s.env, db := { s.db with books := b' } })

/-- An operation id is spent on the commitment opened with it, and stays spent whatever becomes of the
store. -/
@[req "LDG-39"]
def cmdOpen (g : Guards) (s : SystemState) (tid : TenantId) (m : MachineId) (order : OperationId)
    (acc : AccountId) (purpose : CommitmentPurpose) (amount : Int) : Option Effect :=
  if order ∈ s.env.issued then none
  else (bookOpen g s.db.books tid m order acc purpose amount).map (fun b =>
    { env := { s.env with issued := order :: s.env.issued }
      db := { s.db with books := b, orders := (order, ⟨tid, m, acc, purpose⟩) :: s.db.orders } })

/-- `LDG-62`'s extension, refused on a fenced machine or one recorded gone. -/
@[req "LDG-62"]
def cmdExtend (s : SystemState) (tid : TenantId) (m : MachineId) (amount : Int) : Option Effect :=
  if (s.db.machines m).all (fun mr => !mr.fenced && !mr.gone) = true then
    onBooks s (bookExtend s.db.books tid m amount)
  else none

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

/-- One increment through `LDG-38`'s recurrence. Metering runs whatever the commitment holds; the
clamp decides who pays. -/
@[req "LDG-38"]
def cmdMeter (g : Guards) (s : SystemState) (acked : Bool) (m : MachineId) (dt : Nat) :
    Option Effect :=
  match s.db.machines m with
  | none => none
  | some mr =>
    if dt ≤ (s.env.res mr.key).billedSecs - mr.meteredSecs then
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

/-! ### Provider orders -/

/-- Whether the engine may send this account a request. The process's own stop is read by
credential, so it covers every account configured with it; the recorded status is read by account.
`PRV-41` says it "MUST send none on the account while it reads `credentials_rejected`". -/
@[req "PRV-41"]
def mayDispatch (g : Guards) (s : SystemState) (acc : AccountId) : Bool :=
  (match s.env.credentialOf acc with
   | none => false
   | some cred => !g.stopSharedCredential || !s.env.stoppedCredentials.contains cred) &&
  (match s.db.status acc with
   | .healthy => true
   | .authHalted => !g.haltDispatchOnAuthFailure
   | .unreachable | .terminated => false)

def noRowFor (db : Db) (key : ResourceKey) : Bool :=
  db.machineList.all (fun p => decide (p.2.key ≠ key))

/-- No unresolved create is waiting for this resource. -/
def noneAwaits (db : Db) (key : ResourceKey) : Bool :=
  db.unresolved.all (fun r => decide (r.key ≠ key))

/-- The row a settled create leaves. Its rate and its first billed instant are the provider's. -/
def freshRow (r : ParkedCreate) (res : Resource) (cur : CurrencyId) (credit : Rat)
    (attachments : Nat) : MachineRecord :=
  { tenant := r.tenant, key := r.key, order := r.order, billableFrom := res.startedAt
    currency := cur, providerRate := res.rate, meteredSecs := 0, roundingCredit := credit
    gone := false, fenced := false, unreleasedAttachments := attachments }

/-- What every create needs before it is sent: an open create commitment for the machine on that
account, whose order has not been sent before, and a resource nothing else stands for. An account the
provider has ended takes no order, whatever the store says of it. -/
def createReady (g : Guards) (s : SystemState) (m : MachineId) (key : ResourceKey) (rate : Rat)
    (c : Commitment) : Prop :=
  0 < rate ∧ mayDispatch g s key.1 = true ∧ (s.env.res key).status = .absent ∧
    s.db.machines m = none ∧ noRowFor s.db key = true ∧ noneAwaits s.db key = true ∧
    c.account = key.1 ∧ c.purpose = .create ∧ c.order ∉ s.db.dispatched

instance (g : Guards) (s : SystemState) (m : MachineId) (key : ResourceKey) (rate : Rat)
    (c : Commitment) : Decidable (createReady g s m key rate c) := by
  unfold createReady; infer_instance

/-- An order that settles: the provider starts billing, and the row and the fee debits land in the
same commit. A zero commitment is enough to order here, so the row may begin unfunded. -/
def cmdProvision (g : Guards) (s : SystemState) (acked : Bool) (tid : TenantId) (m : MachineId)
    (key : ResourceKey) (cur : CurrencyId) (rate credit : Rat)
    (attachments setupFee firstUnit : Nat) : Option Effect :=
  match (s.db.tenants tid).bind (·.commitments m) with
  | none => none
  | some c =>
    if createReady g s m key rate c ∧ (0 ≤ credit ∧ credit < 1) ∧ key.1 ∉ s.env.terminated then
      let r : ParkedCreate := ⟨c.order, tid, m, key, setupFee, firstUnit⟩
      let res := Resource.start c.order rate s.env.now r.fees acked
      (bookCreateFees g s.db.books r).map (fun b =>
        { env := s.env.setRes key res
          db := { s.db with
            books := b
            machineList := assocSet s.db.machineList m (freshRow r res cur credit attachments)
            dispatched := c.order :: s.db.dispatched }
          dispatched := [key.1] })
    else none

/-- An order whose reply was lost. `landed` is the provider's fact, which the store does not see; the
record is the same either way, and it parks the fees the order would carry. No customer is debited
until the create resolves. -/
@[req "OPS-27"]
def cmdAmbiguous (g : Guards) (s : SystemState) (tid : TenantId) (m : MachineId)
    (key : ResourceKey) (rate : Rat) (setupFee firstUnit : Nat) (landed : Bool) : Option Effect :=
  match (s.db.tenants tid).bind (·.commitments m) with
  | none => none
  | some c =>
    if createReady g s m key rate c ∧ (landed = true → key.1 ∉ s.env.terminated) then
      let r : ParkedCreate := ⟨c.order, tid, m, key, setupFee, firstUnit⟩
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

/-- `OPS-27` finds the order by its correlator and `OPS-36` attaches the machine. `LDG-67`'s parked
obligations settle in the same commit: against the create's own commitment where that is still open,
and otherwise as the operator's. Nothing here funds the machine. -/
@[req "OPS-27"]
def cmdObserved (g : Guards) (s : SystemState) (acked : Bool) (order : OperationId)
    (cur : CurrencyId) (credit : Rat) (attachments : Nat) : Option Effect :=
  match parkedFor s.db order with
  | none => none
  | some r =>
    if s.db.machines r.machine = none ∧ (0 ≤ credit ∧ credit < 1) ∧
        (s.env.res r.key).status ≠ .absent ∧ (s.env.res r.key).order = some r.order ∧
        noRowFor s.db r.key = true then
      (bookCreateFees g s.db.books r).map (fun b =>
        { env := s.env.setRes r.key ((s.env.res r.key).settle r.fees acked)
          db := { s.db with
            books := b
            machineList := assocSet s.db.machineList r.machine
              (freshRow r (s.env.res r.key) cur credit attachments)
            unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } })
    else none

/-- Settles an unresolved create once the provider is known not to bill its resource. Where the order
landed and the machine is gone, its fees are the operator's. -/
@[req "OPS-27"]
def cmdAbsent (s : SystemState) (acked : Bool) (order : OperationId) : Option Effect :=
  match parkedFor s.db order with
  | none => none
  | some r =>
    let rest := s.db.unresolved.filter (fun x => decide (x ≠ r))
    if (s.env.res r.key).status = .billing then none
    else if (s.env.res r.key).status = .stopped ∧ (s.env.res r.key).order = some r.order then
      some { env := s.env.setRes r.key ((s.env.res r.key).settle r.fees acked)
             db := { s.db with books := bookAbsorbed s.db.books r, unresolved := rest } }
    else some { env := s.env, db := { s.db with unresolved := rest } }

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

/-- The sweep opens an episode on a present, unfunded machine that has none open (`OPS-48`). It is
a store write and needs no dispatch. -/
@[req "OPS-48"]
def cmdSweep (g : Guards) (s : SystemState) (m : MachineId) (eid : EpisodeId) : Option Effect :=
  match s.db.machines m, assocGet s.db.episodeList eid with
  | some mr, none =>
    if mr.gone = false ∧ funded g s.env.now s.db.books m mr = false ∧ openEpisodeOn s.db m = false ∧
        sweepFrozen s = false then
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

/-- The attempt's fence and its provider call (`OPS-41`, `OPS-42`). While either end of the grace has
not come, wall clock or rate-present, the worker defers and "writes no new fence". -/
@[req "OPS-41"]
def cmdCancel (g : Guards) (s : SystemState) (eid : EpisodeId) : Option Effect :=
  match assocGet s.db.episodeList eid with
  | none => none
  | some ep =>
    match s.db.machines ep.machine with
    | none => none
    | some mr =>
      if ep.state = .attempting ∧ mr.gone = false ∧
          funded g s.env.now s.db.books ep.machine mr = false ∧ sweepFrozen s = false ∧
          (g.cancelWaitsForRateTime = true → pausedGraceOver s mr.currency = true) ∧
          mayDispatch g s mr.key.1 = true then
        some { env := s.env
               db := { s.db with
                 machineList := assocSet s.db.machineList ep.machine { mr with fenced := true } }
               dispatched := [mr.key.1] }
      else none

/-- The events that say the resource is gone. They are one close with the gone-write (`OPS-48`),
so `recordGone` carries them. -/
def saysGone : Tables.Event → Bool
  | .settled .gone | .resolved .applied false | .goneWrite => true
  | _ => false

/-- Every other row of `OPS-48`, taken from `Provisiond.Tables.episodeStep`: `abandoned`, `kept`
and `funded` closes included, on a resource that may still be billing. An event the state has no
row for is refused. -/
@[req "OPS-48"]
def cmdEpisode (g : Guards) (s : SystemState) (eid : EpisodeId) (ev : Tables.Event) : Option Effect :=
  match assocGet s.db.episodeList eid with
  | none => none
  | some ep =>
    match s.db.machines ep.machine with
    | none => none
    | some mr =>
      let next := Tables.episodeStep Tables.currentRows ep.state ev
      if saysGone ev = false ∧ next.1 ≠ ep.state ∧
          (ev = .settled .noMutation → funded g s.env.now s.db.books ep.machine mr = true) then
        some { env := s.env, db := { s.db with
          episodeList := assocSet s.db.episodeList eid { ep with state := next.1 }
          machineList := assocSet s.db.machineList ep.machine
            { mr with fenced := mr.fenced && !next.2 } } }
      else none

/-- The evidenced gone-write: the provider has stopped the resource. It clears the fence and closes
the machine's open episodes in the same commit. -/
def cmdGone (s : SystemState) (m : MachineId) : Option Effect :=
  match s.db.machines m with
  | none => none
  | some mr =>
    if (s.env.res mr.key).status = .stopped then
      some { env := s.env, db := { s.db with
        machineList := assocSet s.db.machineList m { mr with gone := true, fenced := false }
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
Accounts still configured with the refused one keep their recorded stop. -/
def cmdReplace (s : SystemState) (acc : AccountId) (cred : CredentialId) : Option Effect :=
  if s.db.status acc = .authHalted ∧ (s.env.credentialOf acc).isSome ∧
      cred ∉ s.env.stoppedCredentials ∧ s.env.credentialOf acc ≠ some cred then
    some {
      env := { s.env with
        credentials := assocSet s.env.credentials acc cred, stoppedCredentials := []
        pending := [] }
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
the visibility window, and it reports what it finds unrecorded (`STO-54`, `OPS-32`). -/
@[req "STO-54"]
def cmdPass (g : Guards) (s : SystemState) (acc : AccountId) : Option Effect :=
  match s.db.incident with
  | none => none
  | some inc =>
    if inc.closedAt = none ∧ mayDispatch g s acc = true then
      match assocGet inc.firstPass acc with
      | none =>
        some { env := s.env
               db := { s.db with
                 incident := some { inc with firstPass := (acc, s.env.now) :: inc.firstPass } }
               dispatched := [acc] }
      | some t =>
        if t + s.env.visibilitySecs ≤ s.env.now then
          some { env := s.env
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
  | .releaseCommitment tid m => onBooks s (bookRelease s.db.books tid m)
  | .postFee order amount => cmdFee g s acked order amount
  | .meterMachine m dt => cmdMeter g s acked m dt
  | .resetMeterPeriod m => onRow s m (fun mr => some { mr with roundingCredit := 0 })
  | .provisionMachine tid m key cur rate credit att setup unit =>
      cmdProvision g s acked tid m key cur rate credit att setup unit
  | .ambiguousCreate tid m key rate setup unit landed =>
      cmdAmbiguous g s tid m key rate setup unit landed
  | .resolveObserved order cur credit att => cmdObserved g s acked order cur credit att
  | .resolveAbsent order => cmdAbsent s acked order
  | .dismissReport key => cmdDismiss s key
  | .sweepExhausted m eid => cmdSweep g s m eid
  | .dispatchCancellation eid => cmdCancel g s eid
  | .episodeEvent eid ev => cmdEpisode g s eid ev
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

/-- The provider keeps charging through the outage and the old process is gone. -/
def outageEnv (e : Env) (outageSecs : Nat) : Env :=
  { e.elapse outageSecs true [] with stoppedCredentials := [], pending := [] }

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
  | .providerStop key =>
    if (s.env.res key).status = .billing then
      some { s with
        env := s.env.setRes key { s.env.res key with status := .stopped }, lastDispatches := [] }
    else none
  | .processRestart =>
    some { s with
      env := { s.env with stoppedCredentials := [], pending := [] }, lastDispatches := [] }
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
  | init (credentials : List (AccountId × CredentialId)) (rederivationSecs visibilitySecs : Nat) :
      Reach g (SystemState.init credentials rederivationSecs visibilitySecs)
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

/-- The world outside, by itself: an ended account bills nothing, whatever bills is on a configured
account, an absent resource is blank, an ordered one has a rate, and a billing one has been charged
for exactly the time since it started. -/
structure EnvOk (e : Env) : Prop where
  ended      : ∀ key, key.1 ∈ e.terminated → (e.res key).status ≠ .billing
  configured : ∀ key, (e.res key).status = .billing → (e.credentialOf key.1).isSome = true
  idle       : ∀ key, (e.res key).status = .absent → e.res key = {}
  rated      : ∀ key, (e.res key).status ≠ .absent → 0 < (e.res key).rate
  clock      : ∀ key, (e.res key).status = .billing →
    (e.res key).startedAt + (e.res key).billedSecs = e.now

/-- The resource has something behind it in this store: a row, an unresolved create, or a report. -/
def Covered (db : Db) (key : ResourceKey) : Prop :=
  (∃ m mr, db.machines m = some mr ∧ mr.key = key) ∨ db.Awaits key ∨ key ∈ db.reports

/-- Every row is still there, for the same resource. -/
def KeepsRows (db db' : Db) : Prop :=
  ∀ m mr, db.machines m = some mr → ∃ mr', db'.machines m = some mr' ∧ mr'.key = mr.key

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
    KeepsRows (snapAt s.base s.wal i) (snapAt s.base s.wal j)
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

private theorem EnvMono.of_res {e e' : Env} (hr : ∀ key, e'.res key = e.res key)
    (ht : ∀ acc, acc ∈ e.terminated → acc ∈ e'.terminated)
    (hi : ∀ o, o ∈ e.issued → o ∈ e'.issued) : EnvMono e e' :=
  ⟨fun key => by rw [hr key]; omega, fun key => by rw [hr key]; omega,
    fun key h => by rw [hr key]; exact ⟨h, rfl, rfl⟩, fun key h => by rw [hr key]; exact h, ht, hi⟩

private theorem EnvMono.refl (e : Env) : EnvMono e e :=
  .of_res (fun _ => rfl) (fun _ h => h) (fun _ h => h)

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

/-- A store that differs in none of what `SnapOk` reads, except books that posted more fees. -/
private theorem SnapOk.frame {e : Env} {db db' : Db} {key : ResourceKey} {f : Int}
    (h : SnapOk e db) (hp : Posted db.books db'.books key 0 f) (hf : 0 ≤ f)
    (hk : Unrecorded db key → db'.books.customerDebited key = 0)
    (hm : db'.machineList = db.machineList) (ho : db'.orders = db.orders)
    (hs : ∀ acc, db'.status acc = .terminated → db.status acc = .terminated) : SnapOk e db' where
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
    (hs : ∀ acc, db'.status acc = .terminated → db.status acc = .terminated) : SnapOk e db' :=
  h.frame (key := (⟨0⟩, ⟨0⟩)) (.of_same hb hp _) (Int.le_refl 0)
    (fun hu => by simpa only [Books.customerDebited, hp] using h.unpaid _ hu) hm ho hs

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
    (ht : e'.terminated = e.terminated) (hi : e'.issued = e.issued)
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

/-- Replacing one row by another for the same resource. -/
private theorem machines_set {db db' : Db} {m : MachineId} {mr' : MachineRecord}
    (hl : db'.machineList = assocSet db.machineList m mr') (m' : MachineId) :
    db'.machines m' = if m' = m then some mr' else db.machines m' := by
  simp only [Db.machines, hl]
  by_cases h : m' = m
  · subst h; simp [assocGet_set_self]
  · simp [h, assocGet_set_other _ _ _ _ h]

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
    (hs : db'.statusList = db.statusList) (ho : db'.orders = db.orders) : SnapOk e db' where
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
    (hr : 0 ≤ mr.providerRate ∧ 0 ≤ mr.roundingCredit ∧ mr.roundingCredit < 1) :
    SnapOk e db' where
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
  rows       : KeepsRows s.db eff.db
  covered    : ∀ key, (eff.env.res key).status = .billing →
    Covered eff.db key ∨ IncidentAlarmActive eff.db
  passed     : ∀ inc, eff.db.incident = some inc → inc.closedAt = none →
    ∀ key, key.1 ∈ inc.secondPass → (eff.env.res key).status = .billing → Covered eff.db key

private theorem KeepsRows.refl (db : Db) : KeepsRows db db := fun _ mr h => ⟨mr, h, rfl⟩

private theorem KeepsRows.same {db db' : Db} (h : db'.machineList = db.machineList) :
    KeepsRows db db' := fun _ mr hm => ⟨mr, by simpa only [Db.machines, h] using hm, rfl⟩

private theorem KeepsRows.trans {a b c : Db} (h₁ : KeepsRows a b) (h₂ : KeepsRows b c) :
    KeepsRows a c := fun m mr hm => by
  obtain ⟨r₁, k₁, e₁⟩ := h₁ m mr hm
  obtain ⟨r₂, k₂, e₂⟩ := h₂ m r₁ k₁
  exact ⟨r₂, k₂, e₂.trans e₁⟩

private theorem KeepsRows.set {db db' : Db} {m : MachineId} {mr mr' : MachineRecord}
    (hm : db.machines m = some mr) (hkey : mr'.key = mr.key)
    (hl : db'.machineList = assocSet db.machineList m mr') : KeepsRows db db' := fun m' r hr => by
  by_cases e' : m' = m
  · subst e'
    rw [hm] at hr; cases hr
    exact ⟨mr', by rw [machines_set hl]; simp, hkey⟩
  · exact ⟨r, by rw [machines_set hl]; simp [e', hr], rfl⟩

private theorem KeepsRows.add {db db' : Db} {m : MachineId} {mr : MachineRecord}
    (hm : db.machines m = none) (hl : db'.machineList = assocSet db.machineList m mr) :
    KeepsRows db db' := fun m' r hr => by
  have hne : m' ≠ m := by intro e'; subst e'; rw [hm] at hr; cases hr
  exact ⟨r, by rw [machines_set hl]; simp [hne, hr], rfl⟩

private theorem commit_wf {s : SystemState} {eff : Effect} {acked : Bool} {running : Bool}
    (hold : acked = false → ∀ n, Retains s n → SnapOk eff.env (snapAt s.base s.wal n))
    (hacks : ∀ ack ∈ s.acks, WalHistory.CommitAt s.history ack.index ack.commit)
    (hrows : ∀ i j, i ≤ j → j ≤ s.wal.length →
      KeepsRows (snapAt s.base s.wal i) (snapAt s.base s.wal j))
    (h : EffectOk s eff acked) (hrun : running = false → IncidentAlarmActive eff.db) :
    StateWf { commit s eff acked with running := running } := by
  have hdb : SystemState.db { commit s eff acked with running := running } = eff.db :=
    db_commit s eff acked
  refine ⟨?_, ?_, h.world, ?_, ?_, ?_, ?_⟩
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
  · rw [hdb]; exact h.covered
  · rw [hdb]; exact h.passed
  · rw [hdb]; exact hrun

/-- An effect that starts no billing, loses no record and does not close the incident. -/
private theorem EffectOk.of {s : SystemState} {eff : Effect} {acked : Bool} (hwf : StateWf s)
    (hsnap : SnapOk eff.env eff.db) (hold : acked = false → EnvMono s.env eff.env)
    (hworld : EnvOk eff.env)
    (hbill : ∀ key, (eff.env.res key).status = .billing → (s.env.res key).status = .billing)
    (hrows : KeepsRows s.db eff.db)
    (hcov : ∀ key, (eff.env.res key).status = .billing → Covered s.db key → Covered eff.db key)
    (halarm : IncidentAlarmActive s.db → IncidentAlarmActive eff.db)
    (hinc : ∀ inc', eff.db.incident = some inc' → inc'.closedAt = none →
      ∃ inc, s.db.incident = some inc ∧ inc.closedAt = none ∧ inc'.secondPass = inc.secondPass) :
    EffectOk s eff acked where
  snap := hsnap
  old := hold
  world := hworld
  rows := hrows
  covered := fun key hb => (hwf.covered key (hbill key hb)).imp (hcov key hb) halarm
  passed := fun inc' hi hc key hk hb => by
    obtain ⟨inc, h1, h2, h3⟩ := hinc inc' hi hc
    exact hcov key hb (hwf.passed inc h1 h2 key (h3 ▸ hk) (hbill key hb))

/-- The same with the world untouched and the incident row untouched. -/
private theorem EffectOk.store {s : SystemState} {db : Db} {acked : Bool} {d : List AccountId}
    (hwf : StateWf s) (hsnap : SnapOk s.env db) (hrows : KeepsRows s.db db)
    (hcov : ∀ key, (s.env.res key).status = .billing → Covered s.db key → Covered db key)
    (hinc : db.incident = s.db.incident) :
    EffectOk s { env := s.env, db := db, dispatched := d } acked :=
  .of hwf hsnap (fun _ => .refl _) hwf.world (fun _ h => h) hrows hcov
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

/-- Counters of one ordered resource were rewritten; its status, rate, start and billed time stand. -/
private theorem EnvOk.recount {e : Env} {key : ResourceKey} {r : Resource} (h : EnvOk e)
    (hs : (e.res key).status ≠ .absent)
    (hsame : r.status = (e.res key).status ∧ r.rate = (e.res key).rate ∧
      r.startedAt = (e.res key).startedAt ∧ r.billedSecs = (e.res key).billedSecs) :
    EnvOk (e.setRes key r) := by
  obtain ⟨h1, h2, h3, h4⟩ := hsame
  refine ⟨fun k hk => ?_, fun k => ?_, fun k => ?_, fun k => ?_, fun k => ?_⟩ <;>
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
    (hb : ∀ b, ob = some b → BooksWf b ∧ b.postings = s.db.books.postings) :
    EffectOk s eff acked := by
  cases ob with
  | none => simp [onBooks] at h
  | some b =>
    simp only [onBooks, Option.map_some, Option.some.injEq] at h
    subst h
    obtain ⟨h1, h2⟩ := hb b rfl
    exact .store hwf (hwf.live.frame₀ h1 h2 rfl rfl (fun _ h => h)) (.same rfl) (fun _ _ h => h) rfl

private theorem cmdOpen_ok {s : SystemState} {eff : Effect} {acked : Bool} {tid : TenantId}
    {m : MachineId} {order : OperationId} {acc : AccountId} {purpose : CommitmentPurpose}
    {amount : Int} (hwf : StateWf s)
    (h : cmdOpen current s tid m order acc purpose amount = some eff) : EffectOk s eff acked := by
  unfold cmdOpen at h
  split at h
  · cases h
  · cases hb : bookOpen current s.db.books tid m order acc purpose amount with
    | none => simp [hb] at h
    | some b =>
      simp only [hb, Option.map_some, Option.some.injEq] at h
      subst h
      obtain ⟨h1, h2⟩ := bookOpen_wf hwf.live.books hb
      have hmono : EnvMono s.env { s.env with issued := order :: s.env.issued } :=
        .of_res (fun _ => rfl) (fun _ h => h) (fun _ h => List.mem_cons_of_mem _ h)
      have hs := (hwf.live.mono hmono).frame₀ (db' := { s.db with books := b }) h1 h2 rfl rfl
        (fun _ h => h)
      refine .of hwf { hs with orders := fun p hp => ?_ } (fun _ => hmono)
        (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h)) (fun _ h => h) (.same rfl)
        (fun _ _ h => h) (fun h => h) (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
      rcases List.mem_cons.mp hp with rfl | hp
      · exact List.mem_cons_self
      · exact hs.orders p hp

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
              (fun _ h => h)
          have hbill : ∀ k, ((s.env.setRes mr.key ((s.env.res mr.key).charge amount acked)).res
              k).status = (s.env.res k).status := by
            intro k; rw [res_setRes]; split
            · rename_i he; rw [he]; rfl
            · rfl
          refine .of hwf (hs.recount (fun k => res_setRes _ _ _ _) rfl rfl ⟨rfl, rfl, rfl⟩
              (fun m' r hr hk => ?_) (fun hu => absurd rfl (hu _ mr hm)) ?_) (fun ha => ?_)
            (hwf.world.recount habs ⟨rfl, rfl, rfl, rfl⟩) (fun k hk => hbill k ▸ hk) (.same rfl)
            (fun _ _ h => h) (fun h => h) (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
          · have := hl.gap m' r hr; rw [hk] at this; exact this
          · have := hl.fees mr.key
            have := hp.fees mr.key
            simp only [Resource.charge, if_true] at this ⊢
            cases acked <;> simp <;> omega
          · subst ha
            refine ⟨fun k => ?_, fun k => ?_, fun k hk => ?_, fun k hk => ?_, fun _ h => h,
              fun _ h => h⟩ <;> dsimp only <;> rw [res_setRes] <;> split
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
          dsimp only [mr']
          rw [husage, Rat.intCast_add, rat_natCast_add, hcred]
          grind
        have hrows : KeepsRows s.db { s.db with
            books := b, machineList := assocSet s.db.machineList m mr' } := .set (mr' := mr') hm rfl rfl
        have hkeep : ∀ key, Covered s.db key → Covered { s.db with
            books := b, machineList := assocSet s.db.machineList m mr' } key :=
          fun _ hcov => covered_setRow (mr' := mr') hm rfl (by rfl) (by rfl) (by rfl) hcov
        cases acked with
        | false => exact .store hwf hset hrows (fun key _ => hkeep key) rfl
        | true =>
          refine .of hwf (hset.recount (key := mr.key) (r := (s.env.res mr.key).consume dt)
              (fun k => ?_) rfl rfl ⟨rfl, rfl, rfl⟩ (fun m' r hr hk => ?_) (fun hu => ?_) ?_)
            (fun h => Bool.noConfusion h) ?_ (fun key hb => ?_) hrows (fun key _ => hkeep key)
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
    (ho : db.orders = s.db.orders) :
    EffectOk s { env := s.env, db := db, dispatched := d } acked := by
  obtain ⟨h1, h2, h3, h4⟩ := hwf.live.meter m mr hm
  refine .store hwf (hwf.live.setRow hm hkey ⟨hrate, hfrom⟩ hl
    (.of_same (hb ▸ hwf.live.books) (by rw [hb]) _)
    ⟨hrate ▸ h1, hc0, ?_, ?_⟩ (by omega) hgone hs ho) (.set hm hkey hl)
    (fun _ _ h => covered_setRow hm hkey hl hu hr h) hi
  · grind
  · rw [hrate, hmet, hb]; grind

private theorem onRow_ok {s : SystemState} {eff : Effect} {acked : Bool} {m : MachineId}
    {f : MachineRecord → Option MachineRecord} (hwf : StateWf s) (h : onRow s m f = some eff)
    (hf : ∀ mr mr', f mr = some mr' → mr'.key = mr.key ∧ mr'.providerRate = mr.providerRate ∧
      mr'.billableFrom = mr.billableFrom ∧ mr'.meteredSecs = mr.meteredSecs ∧ mr'.gone = mr.gone ∧
      (mr'.roundingCredit = mr.roundingCredit ∨ mr'.roundingCredit = 0)) :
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
      obtain ⟨hk, hr, hfrom, hmet, hg, hc⟩ := hf mr mr' hfm
      have ⟨_, hc0, _, _⟩ := hwf.live.meter m mr hm
      refine row_ok hwf hm hk hr hfrom hmet ?_ ?_ (fun h => hwf.live.gone m mr hm (hg ▸ h))
        rfl rfl rfl rfl rfl rfl rfl
      · rcases hc with hc | hc <;> rw [hc]
        · exact hc0
        · decide
      · rcases hc with hc | hc <;> rw [hc]
        · exact Rat.le_refl
        · exact hc0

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
      ∀ cred, s.env.credentialOf acc = some cred → cred ∉ s.env.stoppedCredentials := by
  unfold mayDispatch at h
  cases hc : s.env.credentialOf acc with
  | none => simp [hc] at h
  | some cred =>
    simp only [hc, current, Bool.not_true, Bool.false_or, Bool.and_eq_true, Bool.not_eq_true',
      List.contains_eq_mem, decide_eq_false_iff_not] at h
    refine ⟨?_, fun c hcc => by cases hcc; exact h.1⟩
    cases hs : s.db.status acc <;> simp [hs] at h ⊢

/-- The provider starts billing a resource that was absent, with no posting for its fees yet. -/
private theorem envMono_start {e : Env} {key : ResourceKey} (he : EnvOk e) (order : OperationId)
    (rate : Rat) (fees : Nat) (h : (e.res key).status = .absent) :
    EnvMono e (e.setRes key (.start order rate e.now fees false)) := by
  have hz := he.idle key h
  refine ⟨fun k => ?_, fun k => ?_, fun k hk => ?_, fun k hk => ?_, fun _ h => h, fun _ h => h⟩ <;>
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
  refine ⟨fun k hk => ?_, fun k => ?_, fun k => ?_, fun k => ?_, fun k => ?_⟩ <;>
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

/-- What starting to bill owes the records: the store that follows covers the resource. -/
private theorem EffectOk.start {s : SystemState} {db : Db} {acked : Bool} {key : ResourceKey}
    {d : List AccountId} {order : OperationId} {rate : Rat} {fees : Nat} {posted : Bool}
    (hwf : StateWf s) (hd : mayDispatch current s key.1 = true) (hr : 0 < rate)
    (ha : (s.env.res key).status = .absent)
    (hsnap : SnapOk (s.env.setRes key (.start order rate s.env.now fees posted)) db)
    (hposted : acked = false → posted = false) (hrows : KeepsRows s.db db)
    (hnew : Covered db key) (hcov : ∀ k, Covered s.db k → Covered db k)
    (hinc : db.incident = s.db.incident) (hne : key.1 ∉ s.env.terminated) :
    EffectOk s { env := s.env.setRes key (.start order rate s.env.now fees posted)
                 db := db, dispatched := d } acked where
  snap := hsnap
  old := fun h => by rw [hposted h]; exact envMono_start hwf.world _ _ _ ha
  world := hwf.world.start hr hne (mayDispatch_configured hd)
  rows := hrows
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
      obtain ⟨⟨hr, hd, ha, hm, hno, _⟩, hcr, hne⟩ := hc
      dsimp only at h
      cases hb : bookCreateFees current s.db.books ⟨c.order, tid, m, key, setup, unit⟩ with
      | none => simp [hb] at h
      | some b =>
        simp only [hb, Option.map_some, Option.some.injEq] at h
        subst h
        generalize hrec : (⟨c.order, tid, m, key, setup, unit⟩ : ParkedCreate) = r at hb ⊢
        have hkey : r.key = key := by rw [← hrec]
        have hp := bookCreateFees_posted hwf.live.books hb
        rw [hkey] at hp
        generalize hdb : ({ s.db with
            books := b
            machineList := assocSet s.db.machineList m
              (freshRow r (.start c.order rate s.env.now r.fees acked) cur credit att)
            dispatched := c.order :: s.db.dispatched } : Db) = db
        have hl : db.machineList = assocSet s.db.machineList m
            (freshRow r (.start c.order rate s.env.now r.fees acked) cur credit att) := by
          rw [← hdb]
        have hs0 := hwf.live.mono (envMono_start hwf.world c.order rate r.fees ha)
        have hs1 : SnapOk (s.env.setRes key (.start c.order rate s.env.now r.fees false)) db := by
          refine hs0.addRow hm (by simpa only [freshRow, hkey] using hno) hl
            (Int.natCast_nonneg r.fees) (by subst hdb; simpa only [freshRow, hkey] using hp)
            (by subst hdb; rfl) ?_ (by subst hdb; rfl) rfl rfl ⟨Rat.le_of_lt hr, hcr⟩
          simp [freshRow, hkey, res_setRes, Resource.start]
        have hnew : db.machines m =
            some (freshRow r (.start c.order rate s.env.now r.fees acked) cur credit att) := by
          rw [machines_set hl]; simp
        refine .start hwf hd hr ha (hs1.recount (key := key)
            (r := .start c.order rate s.env.now r.fees acked) (fun k => ?_) rfl rfl ?_
            (fun _ _ _ _ => Nat.zero_le _) (fun _ => Nat.zero_le _) ?_) (fun h => h)
          (.add hm hl) (.inl ⟨m, _, hnew, hkey⟩) (fun k hk => covered_addRow hm hl
            (fun x hx => .inr (by subst hdb; exact hx)) (by subst hdb; rfl) hk)
          (by subst hdb; rfl) hne
        · simp only [res_setRes]; split <;> rfl
        · simp [res_setRes, Resource.start]
        · have h1 := feeComputed_nonneg hwf.live.books key
          have h2 := hp.fees key
          have h3 : db.books = b := by rw [← hdb]
          rw [h3]
          simp only [if_true] at h2
          simp only [Resource.start]
          split <;> omega
    · cases h

private theorem cmdAmbiguous_ok {s : SystemState} {eff : Effect} {acked : Bool} {tid : TenantId}
    {m : MachineId} {key : ResourceKey} {rate : Rat} {setup unit : Nat} {landed : Bool}
    (hwf : StateWf s) (h : cmdAmbiguous current s tid m key rate setup unit landed = some eff) :
    EffectOk s eff acked := by
  unfold cmdAmbiguous at h
  split at h
  · cases h
  · rename_i c _
    split at h
    · rename_i hc
      obtain ⟨⟨hr, hd, ha, _⟩, hne⟩ := hc
      simp only [current, ite_true, Option.some.injEq] at h
      subst h
      generalize hrec : (⟨c.order, tid, m, key, setup, unit⟩ : ParkedCreate) = r
      have hkey : r.key = key := by rw [← hrec]
      have hsnap : SnapOk s.env { s.db with
          unresolved := r :: s.db.unresolved, dispatched := c.order :: s.db.dispatched } :=
        hwf.live.frame₀ hwf.live.books rfl rfl rfl (fun _ h => h)
      have hcov : ∀ k, Covered s.db k → Covered { s.db with
          unresolved := r :: s.db.unresolved, dispatched := c.order :: s.db.dispatched } k :=
        fun k h => h.imp_right (fun h => h.imp_left
          (fun ⟨x, hx, hk⟩ => ⟨x, List.mem_cons_of_mem _ hx, hk⟩))
      cases landed with
      | true =>
        exact .start hwf hd hr ha (hsnap.mono (envMono_start hwf.world _ _ _ ha)) (fun _ => rfl)
          (.same rfl) (.inr (.inl ⟨r, List.mem_cons_self, hkey⟩)) hcov rfl (hne rfl)
      | false => exact .store hwf hsnap (.same rfl) (fun k _ => hcov k) rfl
    · cases h

private theorem parkedFor_some {db : Db} {order : OperationId} {r : ParkedCreate}
    (h : parkedFor db order = some r) : r ∈ db.unresolved ∧ r.order = order :=
  ⟨List.mem_of_find?_eq_some h, by simpa using List.find?_some h⟩

/-- An acknowledged posting settles fees; status, clocks and rate stand. -/
private theorem envMono_settle (e : Env) (key : ResourceKey) (n : Nat) :
    EnvMono e (e.setRes key ((e.res key).settle n false)) :=
  .of_res (fun k => by rw [res_setRes]; split <;> simp_all [Resource.settle])
    (fun _ h => h) (fun _ h => h)

private theorem settle_bill (e : Env) (key k : ResourceKey) (n : Nat) (p : Bool) :
    ((e.setRes key ((e.res key).settle n p)).res k).status = (e.res k).status := by
  rw [res_setRes]; split
  · rename_i he; rw [he]; rfl
  · rfl

private theorem cmdObserved_ok {s : SystemState} {eff : Effect} {acked : Bool} {order : OperationId}
    {cur : CurrencyId} {credit : Rat} {att : Nat} (hwf : StateWf s)
    (h : cmdObserved current s acked order cur credit att = some eff) : EffectOk s eff acked := by
  unfold cmdObserved at h
  split at h
  · cases h
  · rename_i r hr
    split at h
    · rename_i hc
      obtain ⟨hm, hcr, hst, _, hno⟩ := hc
      cases hb : bookCreateFees current s.db.books r with
      | none => simp [hb] at h
      | some b =>
        simp only [hb, Option.map_some, Option.some.injEq] at h
        subst h
        have hp := bookCreateFees_posted hwf.live.books hb
        have hl := hwf.live
        generalize hdb : ({ s.db with
            books := b
            machineList := assocSet s.db.machineList r.machine
              (freshRow r (s.env.res r.key) cur credit att)
            unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } : Db) = db
        have hml : db.machineList = assocSet s.db.machineList r.machine
            (freshRow r (s.env.res r.key) cur credit att) := by rw [← hdb]
        have hs1 : SnapOk s.env db :=
          hl.addRow hm hno hml (Int.natCast_nonneg r.fees) (by subst hdb; exact hp)
            (by subst hdb; rfl) ⟨hst, rfl, rfl⟩ (by subst hdb; rfl) rfl rfl
            ⟨Rat.le_of_lt (hwf.world.rated _ hst), hcr⟩
        have hfee : db.books.feeComputed r.key = s.db.books.feeComputed r.key + r.fees := by
          subst hdb; simpa using hp.fees r.key
        refine .of hwf (hs1.recount (key := r.key) (r := (s.env.res r.key).settle r.fees acked)
            (fun k => res_setRes _ _ _ _) rfl rfl ⟨rfl, rfl, rfl⟩ (fun m' x hx hk => ?_)
            (fun hu => ?_) ?_)
          (fun ha => by subst ha; exact envMono_settle _ _ _)
          (hwf.world.recount hst ⟨rfl, rfl, rfl, rfl⟩) (fun k hk => settle_bill _ _ _ _ _ ▸ hk)
          (.add hm hml) (fun k _ hk => covered_addRow hm hml (fun x hx => ?_)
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

private theorem cmdAbsent_ok {s : SystemState} {eff : Effect} {acked : Bool} {order : OperationId}
    (hwf : StateWf s) (h : cmdAbsent s acked order = some eff) : EffectOk s eff acked := by
  unfold cmdAbsent at h
  split at h
  · cases h
  · rename_i r hr
    dsimp only at h
    split at h
    · cases h
    · rename_i hnb
      have hcov : ∀ {b : Books} (k : ResourceKey), (s.env.res k).status = .billing →
          Covered s.db k → Covered { s.db with
            books := b
            unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } k := by
        intro b k hb hk
        refine hk.imp_right (Or.imp_left (fun ⟨x, hx, he⟩ => ⟨x, List.mem_filter.mpr ⟨hx, ?_⟩, he⟩))
        simp only [decide_eq_true_eq]
        rintro rfl
        exact hnb (he ▸ hb)
      split at h
      · rename_i hst
        cases h
        have hl := hwf.live
        have hp := bookAbsorbed_posted r hl.books
        have hpaid : (bookAbsorbed s.db.books r).customerDebited r.key =
            s.db.books.customerDebited r.key := by
          simp [Books.customerDebited, bookAbsorbed, sumPostings]
        have hs1 : SnapOk s.env { s.db with
            books := bookAbsorbed s.db.books r
            unresolved := s.db.unresolved.filter (fun x => decide (x ≠ r)) } :=
          hl.frame hp (Int.natCast_nonneg _) (fun hu => hpaid.trans (hl.unpaid _ hu)) rfl rfl
            (fun _ h => h)
        have habs : (s.env.res r.key).status ≠ .absent := by rw [hst.1]; decide
        refine .of hwf (hs1.recount (key := r.key) (r := (s.env.res r.key).settle r.fees acked)
            (fun k => res_setRes _ _ _ _) rfl rfl ⟨rfl, rfl, rfl⟩ (fun m' x hx hk => ?_)
            (fun hu => hs1.gapNoRow r.key hu) ?_)
          (fun ha => by subst ha; exact envMono_settle _ _ _)
          (hwf.world.recount habs ⟨rfl, rfl, rfl, rfl⟩) (fun k hk => settle_bill _ _ _ _ _ ▸ hk)
          (.same rfl) (fun k hk => hcov k (settle_bill _ _ _ _ _ ▸ hk)) (fun h => h)
          (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
        · have := hs1.gap m' x hx; rw [hk] at this; exact this
        · have := hl.fees r.key
          have := hp.fees r.key
          simp only [if_true] at this
          simp only [Resource.settle]
          split <;> omega
      · cases h
        exact .store hwf (hwf.live.frame₀ hwf.live.books rfl rfl rfl (fun _ h => h)) (.same rfl)
          (fun k => hcov k) rfl

private theorem cmdDismiss_ok {s : SystemState} {eff : Effect} {acked : Bool} {key : ResourceKey}
    (hwf : StateWf s) (h : cmdDismiss s key = some eff) : EffectOk s eff acked := by
  unfold cmdDismiss at h
  split at h
  · rename_i hnb
    cases h
    refine .store hwf (hwf.live.frame₀ hwf.live.books rfl rfl rfl (fun _ h => h)) (.same rfl)
      (fun k hb hk => ?_) rfl
    have hne : k ≠ key := fun he => hnb (he ▸ hb)
    exact hk.imp_right (Or.imp_right (fun h => List.mem_filter.mpr ⟨h, by simpa using hne⟩))
  · cases h

/-- A command that touches neither rows, books, records, statuses nor the incident. -/
private theorem aside_ok {s : SystemState} {acked : Bool} {db : Db} {d : List AccountId}
    (hwf : StateWf s) (hb : db.books = s.db.books) (hl : db.machineList = s.db.machineList)
    (hs : db.statusList = s.db.statusList) (hu : db.unresolved = s.db.unresolved)
    (hr : db.reports = s.db.reports) (hi : db.incident = s.db.incident)
    (ho : db.orders = s.db.orders) :
    EffectOk s { env := s.env, db := db, dispatched := d } acked :=
  .store hwf (hwf.live.frame₀ (hb ▸ hwf.live.books) (by rw [hb]) hl ho
      (fun _ h => by simpa only [Db.status, hs] using h)) (.same hl)
    (fun _ _ h => by simpa only [Covered, Db.Awaits, Db.machines, hl, hu, hr] using h) hi

private theorem cmdSweep_ok {s : SystemState} {eff : Effect} {acked : Bool} {m : MachineId}
    {eid : EpisodeId} (hwf : StateWf s) (h : cmdSweep current s m eid = some eff) :
    EffectOk s eff acked := by
  unfold cmdSweep at h
  split at h
  · split at h
    · cases h; exact aside_ok hwf rfl rfl rfl rfl rfl rfl rfl
    · cases h
  · cases h

private theorem cmdCancel_ok {s : SystemState} {eff : Effect} {acked : Bool} {eid : EpisodeId}
    (hwf : StateWf s) (h : cmdCancel current s eid = some eff) : EffectOk s eff acked := by
  unfold cmdCancel at h
  split at h
  · cases h
  · rename_i ep _
    split at h
    · cases h
    · rename_i mr hm
      split at h
      · cases h
        exact row_ok (mr' := { mr with fenced := true }) hwf hm rfl rfl rfl rfl
          (hwf.live.meter _ _ hm).2.1 Rat.le_refl (hwf.live.gone _ mr hm) rfl rfl rfl rfl rfl rfl rfl
      · cases h

private theorem cmdEpisode_ok {s : SystemState} {eff : Effect} {acked : Bool} {eid : EpisodeId}
    {ev : Tables.Event} (hwf : StateWf s) (h : cmdEpisode current s eid ev = some eff) :
    EffectOk s eff acked := by
  unfold cmdEpisode at h
  split at h
  · cases h
  · rename_i ep _
    split at h
    · cases h
    · rename_i mr hm
      dsimp only at h
      split at h
      · cases h
        exact row_ok (mr' := { mr with fenced := mr.fenced &&
            !(Tables.episodeStep Tables.currentRows ep.state ev).2 }) hwf hm rfl rfl rfl rfl
          (hwf.live.meter _ _ hm).2.1 Rat.le_refl (hwf.live.gone _ mr hm) rfl rfl rfl rfl rfl rfl rfl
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
      exact row_ok (mr' := { mr with gone := true, fenced := false }) hwf hm rfl rfl rfl rfl
        (hwf.live.meter _ _ hm).2.1 Rat.le_refl (fun _ => hst) rfl rfl rfl rfl rfl rfl rfl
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
    refine .store hwf (hwf.live.frame₀ hwf.live.books rfl rfl rfl (fun a ha => ?_)) (.same rfl)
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
      refine ⟨fun key => ?_, fun key => ?_, fun key hk => ?_, fun key hk => ?_, fun a ha => by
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
        fun key => ?_, fun key hb => ?_⟩ (fun key hb => (hnb key hb).1) (.same rfl)
      (fun _ _ h => h) (fun h => h) (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
    · have hm := hwf.live.mono hmono
      have hs := hm.frame₀ (db' := { s.db with statusList := s.db.statusList }) hm.books rfl rfl rfl
        (fun _ h => h)
      refine { hs with terminated := fun a ha => ?_ }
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
        .of_res (fun _ => rfl) (fun _ h => h) (fun _ h => h)
      refine .of hwf ?_ (fun _ => hmono) (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h))
        (fun _ h => h) (.same rfl) (fun _ _ h => h) (fun h => h)
        (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
      refine (hwf.live.mono hmono).frame₀ hwf.live.books rfl rfl rfl (fun a ha => ?_)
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
        pending := [] } := .of_res (fun _ => rfl) (fun _ h => h) (fun _ h => h)
    refine .of hwf ?_ (fun _ => hmono) (hwf.world.aside (fun _ => rfl) rfl rfl (fun a h => ?_))
      (fun _ h => h) (.same rfl) (fun _ _ h => h) (fun h => h)
      (fun inc' hi hc => ⟨inc', hi, hc, rfl⟩)
    · refine (hwf.live.mono hmono).frame₀ hwf.live.books rfl rfl rfl (fun a ha => ?_)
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
    (hr : db.reports = s.db.reports) (hor : db.orders = s.db.orders) :
    EffectOk s { env := s.env, db := db, dispatched := d } acked :=
  .of hwf (hwf.live.frame₀ (hb ▸ hwf.live.books) (by rw [hb]) hl hor
      (fun _ h => by simpa only [Db.status, hs] using h))
    (fun _ => .refl _) hwf.world (fun _ h => h) (.same hl)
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
        exact incident_ok hwf hi hc.1 (by exact hc.1) (by rfl) rfl rfl rfl rfl rfl rfl rfl
      · split at h
        · cases h
          exact incident_ok hwf hi hc.1 (by exact hc.1) (by rfl) rfl rfl rfl rfl rfl rfl rfl
        · cases h
          exact incident_ok hwf hi hc.1 (by exact hc.1) (by rfl) rfl rfl rfl rfl rfl rfl rfl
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
        exact incident_ok hwf hi hc.1 (by exact hc.1) (by rfl) rfl rfl rfl rfl rfl rfl rfl
      · split at h
        · cases h
          have hcov : ∀ k, Covered s.db k → Covered { s.db with
              incident := some { inc with secondPass := acc :: inc.secondPass }
              reports := unrecordedOn s acc ++ s.db.reports } k :=
            fun k h => h.imp_right (Or.imp_right (List.mem_append_right _))
          exact {
            snap := hwf.live.frame₀ hwf.live.books rfl rfl rfl (fun _ h => h)
            old := fun _ => .refl _
            world := hwf.world
            rows := .same rfl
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
    old := fun _ => .refl _
    world := hwf.world
    rows := .same rfl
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
  | enrolTenant tid => exact onBooks_ok hwf h (fun _ hb => bookEnrol_wf hbk hb)
  | deposit tid amount => exact onBooks_ok hwf h (fun _ hb => bookDeposit_wf hbk hb)
  | attributeDeposit src dst amount =>
    exact onBooks_ok hwf h (fun _ hb => bookAttribute_wf hbk hb)
  | takeSnapshot tid => exact onBooks_ok hwf h (fun _ hb => bookSnapshot_wf hbk hb)
  | openCommitment tid m order acc purpose amount => exact cmdOpen_ok hwf h
  | extendCommitment tid m amount =>
    simp only [applyCommand, cmdExtend] at h
    split at h
    · exact onBooks_ok hwf h (fun _ hb => bookExtend_wf hbk hb)
    · cases h
  | releaseCommitment tid m => exact onBooks_ok hwf h (fun _ hb => bookRelease_wf hbk hb)
  | postFee order amount => exact cmdFee_ok hwf h
  | meterMachine m dt => exact cmdMeter_ok hwf h
  | resetMeterPeriod m =>
    exact onRow_ok hwf h (fun _ _ hf => by cases hf; exact ⟨rfl, rfl, rfl, rfl, rfl, .inr rfl⟩)
  | provisionMachine tid m key cur rate credit att setup unit => exact cmdProvision_ok hwf h
  | ambiguousCreate tid m key rate setup unit landed => exact cmdAmbiguous_ok hwf h
  | resolveObserved order cur credit att => exact cmdObserved_ok hwf h
  | resolveAbsent order => exact cmdAbsent_ok hwf h
  | dismissReport key => exact cmdDismiss_ok hwf h
  | sweepExhausted m eid => exact cmdSweep_ok hwf h
  | dispatchCancellation eid => exact cmdCancel_ok hwf h
  | episodeEvent eid ev => exact cmdEpisode_ok hwf h
  | recordGone m => exact cmdGone_ok hwf h
  | releaseAttachment m =>
    refine onRow_ok hwf h (fun mr mr' hf => ?_)
    split at hf
    · cases hf
    · cases hf; exact ⟨rfl, rfl, rfl, rfl, rfl, .inl rfl⟩
  | recordUnreachable acc => exact cmdStatus_ok (by decide) hwf h
  | recordHealthy acc => exact cmdStatus_ok (by decide) hwf h
  | recordTerminated acc => exact cmdTerminated_ok hwf h
  | authRefusal acc => exact cmdRefusal_ok hwf h
  | replaceCredential acc cred => exact cmdReplace_ok hwf h
  | startParent op => cases h; exact aside_ok hwf rfl rfl rfl rfl rfl rfl rfl
  | resolveParent op => cases h; exact aside_ok hwf rfl rfl rfl rfl rfl rfl rfl
  | markStep => exact cmdMarkStep_ok hwf h
  | accountPass acc => exact cmdPass_ok hwf h
  | recordAttestation att =>
    obtain ⟨inc, inc', hi, ho, hf, he⟩ := onIncident_some h
    subst he
    split at hf
    · cases hf
      exact incident_ok hwf hi ho (by exact ho) (by rfl) rfl rfl rfl rfl rfl rfl rfl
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
  refine ⟨fun key => ?_, fun key => ?_, fun key h => ?_, fun key h => ?_, fun _ h => h,
    fun _ h => h⟩ <;> rw [res_elapse]
  · unfold Resource.elapse
    split
    · cases outage <;> simp <;> omega
    · omega
  · unfold Resource.elapse; split <;> (try dsimp only) <;> omega
  · unfold Resource.elapse; split <;> exact ⟨h, rfl, rfl⟩
  · rw [elapse_status]; exact h

private theorem EnvOk.elapse {e : Env} (h : EnvOk e) (dt : Nat) (outage : Bool)
    (priced : List CurrencyId) : EnvOk (e.elapse dt outage priced) := by
  refine ⟨fun key hk => ?_, fun key hb => ?_, fun key hk => ?_, fun key hk => ?_, fun key hb => ?_⟩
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

/-- The world moves and the history does not. -/
private theorem world_wf {s : SystemState} {e : Env} {d : List AccountId} (hwf : StateWf s)
    (hmono : EnvMono s.env e)
    (hbill : ∀ key, (e.res key).status = .billing → (s.env.res key).status = .billing)
    (hworld : EnvOk e) :
    StateWf { s with env := e, lastDispatches := d } where
  snaps := fun n hn => (hwf.snaps n hn).mono hmono
  acksRecord := hwf.acksRecord
  world := hworld
  rows := hwf.rows
  covered := fun key hb => hwf.covered key (hbill key hb)
  passed := fun inc hi hc key hk hb => hwf.passed inc hi hc key hk (hbill key hb)
  heldStopped := hwf.heldStopped

private theorem stepFailover_wf {s s' : SystemState} {req : Establishment} {outageSecs : Nat}
    {replica : WalHistory.Replica} {acked : Bool} (hwf : StateWf s)
    (h : stepFailover current s req outageSecs replica acked = some s') : StateWf s' := by
  have hmono : EnvMono s.env (outageEnv s.env outageSecs) := by
    have := envMono_elapse s.env outageSecs true []
    exact ⟨this.charged, this.fees, this.kept, this.stopped, this.terminated, this.issued⟩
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
      refine commit_wf (fun _ n hn => (hwf.snaps n hn).mono hmono) hwf.acksRecord hwf.rows
        (.of hwf (hwf.live.mono hmono) (fun _ => hmono) hworld hbill (.refl _) (fun _ _ h => h)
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
      refine commit_wf ?_ ?_ ?_ ?_ (fun _ => ⟨_, rfl, rfl⟩)
      · intro _ n hn
        obtain ⟨hle, hret⟩ := hn
        simp only [truncate, List.length_take] at hle hret ⊢
        rw [snapAt_take (by omega)]
        refine (hwf.snaps n ⟨by omega, fun ack ha hr => ?_⟩).mono hmono
        exact hret ack (List.mem_filter.mpr ⟨ha, by simpa using hkeep.2 ack ha hr⟩) hr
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
      · have hlive : (truncate s (outageEnv s.env outageSecs) replica.reportedEnd).db =
            snapAt s.base s.wal replica.reportedEnd := by
          simp only [SystemState.db, truncate, List.length_take, Nat.min_eq_left hkeep.1]
          exact snapAt_take (Nat.le_refl _)
        exact {
          snap := hsnap.frame₀ hsnap.books rfl rfl rfl (fun _ h => h)
          old := fun _ => .refl _
          world := hworld
          rows := by rw [hlive]; exact .same rfl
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
          (hok.old hack)) hwf.acksRecord hwf.rows hok (fun hr => by rw [hrun] at hr; cases hr)
        exact this
    · cases h
  | elapse dt priced =>
    cases h
    refine world_wf hwf (envMono_elapse _ _ _ _) (fun key hb => ?_) (hwf.world.elapse _ _ _)
    rw [res_elapse, elapse_status] at hb; exact hb
  | request acc =>
    simp only [step?] at h
    split at h
    · cases h
      exact world_wf hwf (.of_res (fun _ => rfl) (fun _ h => h) (fun _ h => h)) (fun _ h => h)
        (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h))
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
      refine world_wf hwf ⟨fun k => ?_, fun k => ?_, fun k hk => ?_, fun k hk => ?_, fun _ h => h,
          fun _ h => h⟩ (fun k hk => (hst k hk).2)
        ⟨fun k hk hs => ?_, fun k hs => ?_, fun k => ?_, fun k => ?_, fun k hs => ?_⟩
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
    · cases h
  | processRestart =>
    cases h
    exact world_wf hwf (.of_res (fun _ => rfl) (fun _ h => h) (fun _ h => h)) (fun _ h => h)
      (hwf.world.aside (fun _ => rfl) rfl rfl (fun _ h => h))
  | crashAndFailover req outageSecs replica acked => exact stepFailover_wf hwf h

/-- Every state reachable under `current` keeps the invariant. -/
theorem reach_wf {s : SystemState} (hr : Reach current s) : StateWf s := by
  induction hr with
  | init credentials rederivationSecs visibilitySecs =>
    have hdb : ∀ n, snapAt (SystemState.init credentials rederivationSecs visibilitySecs).base
        (SystemState.init credentials rederivationSecs visibilitySecs).wal n = .empty := by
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
          orders := fun _ h => by cases h }
      acksRecord := fun _ h => by cases h
      world := {
        ended := fun _ h => by cases h
        configured := fun _ h => by cases h
        idle := fun _ _ => rfl
        rated := fun _ h => absurd rfl h
        clock := fun _ h => by cases h }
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
  have hin := (reach_wf hr).live.orders _ (assocGet_mem ho)
  unfold Step at hStep
  simp only [step?, applyCommand, cmdOpen] at hStep
  split at hStep
  · split at hStep
    · cases hStep
    · rename_i hni
      have hne : order' ≠ order := fun he => hni (he ▸ hin)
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

private theorem observed_some {s s' : SystemState} {order : OperationId} {cur : CurrencyId}
    {credit : Rat} {att : Nat} {acked : Bool} {r : ParkedCreate}
    (hStep : Step current s (.exec (.resolveObserved order cur credit att) acked) s')
    (hr : parkedFor s.db order = some r) :
    ∃ b, bookCreateFees current s.db.books r = some b ∧ s'.db.books = b ∧
      s'.db.machines r.machine = some (freshRow r (s.env.res r.key) cur credit att) ∧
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
        · simp only [db_commit, Db.machines, assocGet_set_self]
        · simp [db_commit]
    · cases hStep
  · cases hStep

/-- `LDG-39`, resolved *observed* after the release: the parked setup fee and prepaid unit settle in
the resolution's own commit, both as operator deficiency. No tenant changes, even where a replacement
commitment is open for the same machine, and nothing stays parked. -/
@[req "LDG-39"]
theorem observed_after_release_is_operator_deficiency {s s' : SystemState} {order : OperationId}
    {cur : CurrencyId} {credit : Rat} {att : Nat} {acked : Bool} {r : ParkedCreate}
    {t : TenantState}
    (hStep : Step current s (.exec (.resolveObserved order cur credit att) acked) s')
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
    {cur : CurrencyId} {credit : Rat} {att : Nat} {acked : Bool} {r : ParkedCreate}
    {t : TenantState} {c : Commitment} (hreach : Reach current s)
    (hStep : Step current s (.exec (.resolveObserved order cur credit att) acked) s')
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

/-! ## Nothing bills unseen -/

theorem funded_iff {now : Nat} {b : Books} {m : MachineId} {mr : MachineRecord} :
    funded current now b m mr = true ↔ Funded now b m mr := by
  unfold funded Funded
  cases h : assocGet b.tenantList mr.tenant with
  | none => simp
  | some t => cases hc : t.commitments m <;> simp [hc, current]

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

/-- `LDG-33`: at a whole rate the date this module compares the clock with is
`Provisiond.Runway.runwayUntil`, derived at the meter's mark with nothing protected. -/
@[req "LDG-33"]
theorem runway_until_is_the_ldg33_derivation {mr : MachineRecord} {rate : Nat} (reserved : Nat)
    (h : mr.providerRate = (rate : Rat)) :
    mr.runwayUntil (reserved : Int) =
      Runway.runwayUntil Runway.current mr.mark none reserved 0 rate := by
  rw [Runway.runway_from_now_before_the_seed]
  simp only [MachineRecord.runwayUntil, h, floor_natDiv, Runway.runwaySeconds, Runway.usableSats,
    Nat.sub_zero]

/-- What active runway means in money: while a machine is covered by it, every second the provider
has charged since the meter last ran is already reserved in its own commitment. -/
@[req "LDG-33"]
theorem active_runway_pays_for_the_unmetered_time {s : SystemState} {m : MachineId}
    {mr : MachineRecord} {t : TenantState} {c : Commitment} (hr : Reach current s)
    (hm : s.db.machines m = some mr) (hLive : (s.env.res mr.key).status = .billing)
    (ht : s.db.tenants mr.tenant = some t) (hc : t.commitments m = some c)
    (hrun : c.Carries mr s.env.now) :
    mr.providerRate * (((s.env.res mr.key).billedSecs - mr.meteredSecs : Nat) : Rat) ≤
      (c.reserved : Rat) := by
  have hwf := reach_wf hr
  obtain ⟨habs, hrate, hfrom⟩ := hwf.live.row m mr hm
  have hclock := hwf.world.clock _ hLive
  have hpos : 0 < mr.providerRate := hrate ▸ hwf.world.rated _ habs
  have h0 := rat_intCast_nonneg ((hwf.live.books.tenantsWf _ t ht).reservedNonneg _ c hc)
  have hlt := hrun.2.2
  simp only [MachineRecord.runwayUntil, MachineRecord.mark, hfrom] at hlt
  generalize hq : (c.reserved : Rat) / mr.providerRate = q at hlt
  have hle : ((s.env.res mr.key).billedSecs - mr.meteredSecs : Nat) ≤ q.floor.toNat := by omega
  have hmul : mr.providerRate * q = (c.reserved : Rat) := by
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

/-- `LDG-16`: runway is a date, a machine's own commitment and its own account. Once the date is
reached, or where the open commitment belongs to another order or account, the resource is not
covered, whatever amount is still written there, and with no episode open the sweep takes it. -/
@[req "LDG-16"]
theorem expired_or_unrelated_runway_is_due_for_the_sweep {s : SystemState} {m : MachineId}
    {mr : MachineRecord} (hr : Reach current s) (hm : s.db.machines m = some mr)
    (hLive : (s.env.res mr.key).status = .billing)
    (hc : ∀ t c, s.db.tenants mr.tenant = some t → t.commitments m = some c →
      mr.runwayUntil c.reserved ≤ s.env.now ∨ c.order ≠ mr.order ∨ c.account ≠ mr.key.1)
    (he : openEpisodeOn s.db m = false) :
    ¬TrackedWithActiveRunway s mr.key ∧ SweepDue s mr.key := by
  have hl := (reach_wf hr).live
  have hnf : ¬Funded s.env.now s.db.books m mr := by
    rintro ⟨t, c, ht, hcm, h1, h2, h3⟩
    rcases hc t c ht hcm with h | h | h
    · omega
    · exact h h1
    · exact h h2
  refine ⟨?_, m, mr, hm, rfl, ?_, hnf, he⟩
  · rintro ⟨m', mr', hm', hk, hf⟩
    obtain rfl := hl.uniqueKey m' m mr' mr hm' hm hk
    rw [hm] at hm'; cases hm'
    exact hnf hf
  · cases hg : mr.gone with
    | false => rfl
    | true => have := hl.gone m mr hm hg; rw [hLive] at this; cases this

/-- Time alone ends runway. With no meter posting and nothing written to the store, the resource
stops being covered at the instant the date is reached. -/
@[req "LDG-16"]
theorem runway_expires_without_a_posting {s : SystemState} {m : MachineId} {mr : MachineRecord}
    {t : TenantState} {c : Commitment} {dt : Nat} {priced : List CurrencyId} (hr : Reach current s)
    (hm : s.db.machines m = some mr) (hLive : (s.env.res mr.key).status = .billing)
    (ht : s.db.tenants mr.tenant = some t) (hc : t.commitments m = some c)
    (hdate : mr.runwayUntil c.reserved ≤ s.env.now + dt) (he : openEpisodeOn s.db m = false) :
    ∃ s', Step current s (.elapse dt priced) s' ∧ s'.db = s.db ∧
      ¬TrackedWithActiveRunway s' mr.key ∧ SweepDue s' mr.key := by
  have hstep : Step current s (.elapse dt priced)
      { s with env := s.env.elapse dt false priced, lastDispatches := [] } := rfl
  refine ⟨_, hstep, rfl, expired_or_unrelated_runway_is_due_for_the_sweep (hr.step hstep) hm ?_ ?_ he⟩
  · dsimp only; rw [res_elapse, elapse_status]; exact hLive
  · intro t' c' ht' hc'
    have h1 : s.db.tenants mr.tenant = some t' := ht'
    rw [ht] at h1; cases h1
    rw [hc] at hc'; cases hc'
    exact .inl hdate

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
        refine .inr (.inr (.inl ⟨m, mr, hm, hk, ?_, hf, he⟩))
        cases hg : mr.gone with
        | false => rfl
        | true =>
          have := hwf.live.gone m mr hm hg
          rw [hk, hLive] at this
          cases this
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

/-- `SweepDue` is acted on: outside an incident the sweep is admitted on that machine under any
unused id, and it leaves an open episode. This is `OPS-48`'s "a later sweep may open a fresh
episode". -/
@[req "OPS-48"]
theorem sweep_opens_an_episode {s : SystemState} {key : ResourceKey} (hr : Reach current s)
    (hDue : SweepDue s key) (hNoAlarm : ¬IncidentAlarmActive s.db) :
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
  have hfb : funded current s.env.now s.db.books m mr = false := by
    cases h : funded current s.env.now s.db.books m mr with
    | false => rfl
    | true => exact absurd (funded_iff.mp h) hf
  refine ⟨commit s { env := s.env, db := { s.db with
    episodeList := assocSet s.db.episodeList eid { machine := m, state := .attempting } } } acked, by
    simp only [Step, step?, hrun, ite_true, applyCommand, cmdSweep, hm, hfresh, hg, hfb, he, hfro,
      and_self, Option.map_some], ?_⟩
  simp only [db_commit]
  exact .inl ⟨m, mr, hm, hk, openEpisode_set rfl⟩

/-- `OPS-48`'s abandoned row on a resource that may still be billing: the close is admitted, it is
permanent, the fence is cleared with it, and the resource is still not silent afterwards. -/
@[req "OPS-48"]
theorem abandoned_close_is_admitted_and_not_silent {s : SystemState} {eid : EpisodeId}
    {ep : EpisodeRecord} {mr : MachineRecord} (hr : Reach current s) (hrun : s.running = true)
    (hep : assocGet s.db.episodeList eid = some ep) (hst : ep.state = .uncertain)
    (hm : s.db.machines ep.machine = some mr) (acked dated : Bool) :
    ∃ s', Step current s (.exec (.episodeEvent eid (.resolved .abandoned dated)) acked) s' ∧
      assocGet s'.db.episodeList eid = some { ep with state := .closed .abandoned } ∧
      s'.db.machines ep.machine = some { mr with fenced := false } ∧
      ((s'.env.res mr.key).status = .billing →
        TrackedWithActiveRunway s' mr.key ∨ HasOpenEpisodeOrReconciliation s'.db mr.key ∨
        SweepDue s' mr.key ∨ IncidentAlarmActive s'.db) := by
  have hstep : Step current s (.exec (.episodeEvent eid (.resolved .abandoned dated)) acked)
      (commit s { env := s.env, db := { s.db with
        episodeList := assocSet s.db.episodeList eid { ep with state := .closed .abandoned }
        machineList := assocSet s.db.machineList ep.machine { mr with fenced := false } } } acked) := by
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
  exact hwf.rows (ack.index + 1) s.wal.length (by omega) (Nat.le_refl _) m mr hrow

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

/-- `OPS-41`: with an incident open, a cancellation that goes ahead found both ends of the grace
past: `grace_ends_at` on the wall clock, and one re-derivation interval of rate-present time in that
machine's currency. While either is short the worker "writes no new fence, makes no provider call". -/
@[req "OPS-41"]
theorem cancellation_waits_for_unspent_grace {s s' : SystemState} {eid : EpisodeId} {acked : Bool}
    {inc : RecoveryIncident}
    (hStep : Step current s (.exec (.dispatchCancellation eid) acked) s')
    (hi : s.db.incident = some inc) (ho : inc.closedAt = none) :
    ∃ ep mr, assocGet s.db.episodeList eid = some ep ∧ s.db.machines ep.machine = some mr ∧
      (∃ t, inc.graceEndsAt = some t ∧ t ≤ s.env.now) ∧ RateGraceSpent s inc mr.currency ∧
      s'.env = s.env ∧ s'.db.machineList =
        assocSet s.db.machineList ep.machine { mr with fenced := true } := by
  unfold Step at hStep
  simp only [step?, applyCommand, cmdCancel] at hStep
  split at hStep
  · split at hStep
    · cases hStep
    · rename_i ep hep
      split at hStep
      · cases hStep
      · rename_i mr hm
        split at hStep
        · rename_i hc
          simp only [Option.map_some, Option.some.injEq] at hStep
          subst hStep
          have h1 := hc.2.2.2.1
          have h2 := hc.2.2.2.2.1 rfl
          simp only [sweepFrozen, hi, ho, Option.isNone_none, Bool.true_and] at h1
          simp only [pausedGraceOver, hi, ho, Option.isSome_none, Bool.false_or,
            decide_eq_true_eq] at h2
          refine ⟨ep, mr, hep, hm, ?_, h2, rfl, by rw [db_commit]⟩
          cases hg : inc.graceEndsAt with
          | none => simp [hg] at h1
          | some t => simp only [hg, decide_eq_false_iff_not] at h1; exact ⟨t, rfl, by omega⟩
        · cases hStep
  · cases hStep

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
for a currency with a live unfenced machine", and a fence is no way round it. If a currency meets the
close's condition after a cancellation, it met it before: the cancellation's own fence never clears
the alarm. -/
@[req "STO-56"]
theorem cancellation_never_discharges_a_currency {s s' : SystemState} {eid : EpisodeId}
    {acked : Bool} {inc : RecoveryIncident} {cur : CurrencyId} (hr : Reach current s)
    (hStep : Step current s (.exec (.dispatchCancellation eid) acked) s')
    (hi : s.db.incident = some inc) (ho : inc.closedAt = none)
    (hd : CurrencyDischarged s' inc cur) : CurrencyDischarged s inc cur := by
  obtain ⟨ep, mr, _, hm, _, hspent, henv, hl⟩ := cancellation_waits_for_unspent_grace hStep hi ho
  rcases hd with h | h
  · left; simpa only [RateGraceSpent, henv] using h
  · by_cases hcur : mr.currency = cur
    · exact .inl (hcur ▸ hspent)
    · refine .inr (fun p hp hpc => h p ?_ hpc)
      rw [hl]
      refine mem_assocSet_of_ne hp (fun he => hcur ?_)
      have := mem_assocGet (reach_wf hr).live.noDupMachines (show (p.1, p.2) ∈ _ from hp)
      rw [he] at this
      have hm' : assocGet s.db.machineList ep.machine = some mr := hm
      rw [hm'] at this; cases this
      exact hpc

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
    | (try simp only [cmdOpen, cmdExtend, cmdFee, cmdMeter, cmdProvision, cmdAmbiguous, cmdObserved,
        cmdAbsent, cmdDismiss, cmdSweep, cmdCancel, cmdEpisode, cmdGone, cmdStatus, cmdTerminated,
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
  case dispatchCancellation =>
    unfold cmdCancel at h
    split at h
    · cases h
    · split at h
      · cases h
      · split at h
        · rename_i hc; cases h; cases List.mem_singleton.mp hd; exact hc.2.2.2.2.2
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
    | (try simp only [cmdOpen, cmdExtend, cmdFee, cmdMeter, cmdObserved, cmdAbsent, cmdDismiss,
        cmdSweep, cmdEpisode, cmdGone, cmdStatus, cmdTerminated, cmdRefusal, cmdReplace,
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
  (mayDispatch_current (dispatch_was_permitted hStep hd)).2 cred hc hStop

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
