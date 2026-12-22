import Provisiond.Req
import Provisiond.Types
import Provisiond.Meter

/-! Multi-tenant double-entry solvency, provider-world tracking, synchronous-standby crash/failover
conservation, and recovery-incident close attestation (`LDG-9`, `LDG-31`, `LDG-35`, `LDG-38`,
`OPS-48`, `PRV-41`, `STO-7`, `STO-47`, `STO-54`, `STO-56`, `ADR-0023`, `ADR-0045`, `ADR-0048`,
`ADR-0058`).

This module unifies four safety layers over multiple tenants, multiple provider accounts, and
arbitrary sequences of deposits, cross-tenant attributions, commitment opens/releases, metered
debits composed with `Provisiond.Meter`, provider resource tracking, `OPS-48` cancellation
episodes, crash/failover recovery incidents, and `STO-56` operator close gates:

1. `multi_tenant_ledger_conservation` (`LDG-9`, with `LDG-31` clamp/pairing companion): every
   tenant keeps nonnegative commitments and `available = ledgerSum - sumReserved`, and across all
   tenants `totalDeposits - totalPostedDebits = sumAllTenantBalances` even under cross-tenant
   correction pairs and clamped operator deficiencies (`LDG-66`).
2. `no_silent_zombie_billing` (`OPS-48`, with `STO-56` recovery companion): every provider resource
   currently `.billing` is tracked with active runway, holds an open episode or unresolved
   reconciliation record, or sits on a halted account / active recovery incident alarm.
3. `bounded_operator_exposure_under_crash_failover` (`LDG-35`, with `STO-7` synchronous-standby
   companion): under synchronous standby commits and healthy provider accounts, unbilled provider
   cost stays within `providerRate * (maxOutageSecs + reconcileWindowSecs) + 1`, where the final
   satoshi comes directly from `Provisiond.Meter` rounding-credit bounds in `[0, 1)`.
4. `recovery_close_requires_valid_attestation` (`STO-56`, with `PRV-41` auth-halt companion):
   closing recovery on a `terminated` account requires a valid, non-empty incident-keyed
   attestation, and closing recovery on an `authHalted` account never dispatches to the provider.

Every guard is carried as a field of `Guards` (`ADR-0025`). Disabling any single guard admits an
executable counterexample in `Provisiond.Witnesses` violating the corresponding theorem.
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

theorem assocGet_map_val [DecidableEq K] (g : V → V) (l : List (K × V)) (k : K) :
    assocGet (l.map (fun p => (p.1, g p.2))) k = (assocGet l k).map g := by
  induction l with
  | nil => simp [assocGet]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    by_cases h : k = k0
    · subst h; simp [assocGet]
    · simp [assocGet, h, ih]

theorem noDupKeys_map_val [DecidableEq K] (g : V → V) (l : List (K × V)) (hnd : NoDupKeys l) :
    NoDupKeys (l.map (fun p => (p.1, g p.2))) := by
  induction l with
  | nil => simp [NoDupKeys]
  | cons p rest ih =>
    rcases p with ⟨k0, v0⟩
    rcases hnd with ⟨habs, hrest⟩
    simp only [List.map_cons, NoDupKeys]
    refine ⟨?_, ih hrest⟩
    rw [assocGet_map_val, habs]
    rfl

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

/-! ## Domain types -/

structure AccountId where
  n : Nat
  deriving DecidableEq, Repr

structure ProviderId where
  n : Nat
  deriving DecidableEq, Repr

/-- Provider account health (`STO-47`, `SEC-46`, `PRV-41`). -/
inductive AccountState
  | healthy
  | unreachable
  | authHalted
  | terminated
  deriving DecidableEq, Repr

/-- External provider billing state (`OPS-32`, `OPS-48`). -/
inductive ProviderResourceStatus
  | absent
  | billing
  | stopped
  deriving DecidableEq, Repr

/-- Episode lifecycle state (`OPS-48`, `DOM-31`). -/
inductive EpisodeStatus
  | attempting
  | uncertain
  | stalled
  | scheduled
  | closed
  deriving DecidableEq, Repr

/-- Per-machine reserved commitment (`LDG-9`, `LDG-31`, `LDG-32`). -/
structure Commitment where
  reserved : Int
  deriving DecidableEq, Repr

/-- Per-tenant accounting state (`LDG-9`, `LDG-31`, `LDG-35`). -/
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

/-- Tracked machine state joining ledger accounting, `Provisiond.Meter` rounding credit, and
crash/failover exposure bounds (`LDG-31`, `LDG-35`, `LDG-38`, `OPS-48`). -/
structure MachineRecord where
  tenant               : TenantId
  account              : AccountId
  providerId           : ProviderId
  providerRate         : Rat
  providerBilledSecs   : Nat
  meteredSecs          : Nat
  roundingCredit       : Rat
  postedTotal          : Int
  outageElapsedSecs    : Nat
  reconcileElapsedSecs : Nat
  activeRunway         : Bool
  deriving DecidableEq, Repr

/-- Cancellation or remediation episode (`OPS-48`). -/
structure EpisodeRecord where
  account    : AccountId
  providerId : ProviderId
  machine    : Option MachineId
  status     : EpisodeStatus
  deriving DecidableEq, Repr

/-- Open reconciliation record for an ambiguous provider order (`OPS-27`, `OPS-33`). -/
structure ReconciliationRecord where
  account    : AccountId
  providerId : ProviderId
  resolved   : Bool
  deriving DecidableEq, Repr

/-- Incident-keyed attestation for closing recovery on a previously terminated account
(`STO-56`, `ADR-0058`). -/
structure Attestation where
  account     : AccountId
  incidentId  : Nat
  evidenceRef : String
  valid       : Bool
  deriving DecidableEq, Repr

def Attestation.nonEmpty (att : Attestation) : Bool :=
  !att.evidenceRef.isEmpty

/-- Target of an operator recovery-close action (`STO-56`). -/
structure RecoveryCloseTarget where
  incidentId : Nat
  account    : AccountId
  deriving DecidableEq, Repr

/-- Open recovery incident record (`STO-54`, `STO-56`, `ADR-0023`, `ADR-0048`). -/
structure RecoveryIncident where
  incidentId          : Nat
  alarmActive         : Bool
  secondPassCompleted : List AccountId
  closedAccounts      : List AccountId
  deriving DecidableEq, Repr

/-- Guard switches isolating every safety mechanism proved by this module (`ADR-0025`). -/
structure Guards where
  /-- `LDG-31`: debit clamps at the commitment remaining balance; excess becomes operator
  deficiency rather than driving reserved negative. -/
  clampAtCommitment : Bool
  /-- `LDG-35`: commitment open authorizes against live serialized available balance rather than
  a stale transaction snapshot. -/
  serializedAuth : Bool
  /-- `OPS-48` / `STO-56`: ambiguous provider creates always record an unresolved reconciliation
  entry before billing can proceed untracked. -/
  trackProviderOrders : Bool
  /-- `STO-7` / `ADR-0023` / `ADR-0045`: synchronous standby commits prevent crash/failover from
  rewinding acknowledged meter postings or exceeding the outage bound. -/
  syncCommitFailover : Bool
  /-- `STO-56` / `ADR-0058`: closing recovery on a terminated account requires a valid, non-empty
  incident-keyed attestation and no untracked billing work. -/
  requireTerminatedAttestation : Bool
  /-- `PRV-41` / `STO-56`: an auth-halted account refuses provider dispatches during recovery
  close. -/
  haltDispatchOnAuthFailure : Bool
  deriving DecidableEq, Repr

/-- All solvency, tracking, failover, and recovery guards enabled. -/
@[req "LDG-9"]
def current : Guards :=
  { clampAtCommitment := true
    serializedAuth := true
    trackProviderOrders := true
    syncCommitFailover := true
    requireTerminatedAttestation := true
    haltDispatchOnAuthFailure := true }

/-- Unified multi-tenant, multi-account system state. -/
structure SystemState where
  tenantList          : List (TenantId × TenantState)
  totalDeposits       : Int
  totalPostedDebits   : Int
  operatorDeficiency  : Int
  machineList         : List (MachineId × MachineRecord)
  accountList         : List (AccountId × AccountState)
  providerList        : List ((AccountId × ProviderId) × ProviderResourceStatus)
  episodeList         : List (EpisodeId × EpisodeRecord)
  reconcileList       : List ((AccountId × ProviderId) × ReconciliationRecord)
  recoveryIncident    : Option RecoveryIncident
  syncCommitEnabled   : Bool
  maxOutageSecs       : Nat
  reconcileWindowSecs : Nat
  lastDispatches      : List AccountId
  deriving DecidableEq, Repr

def SystemState.init (maxOutageSecs reconcileWindowSecs : Nat)
    (syncCommit : Bool := true) : SystemState :=
  { tenantList := []
    totalDeposits := 0
    totalPostedDebits := 0
    operatorDeficiency := 0
    machineList := []
    accountList := []
    providerList := []
    episodeList := []
    reconcileList := []
    recoveryIncident := none
    syncCommitEnabled := syncCommit
    maxOutageSecs := maxOutageSecs
    reconcileWindowSecs := reconcileWindowSecs
    lastDispatches := [] }

def SystemState.tenants (s : SystemState) (tid : TenantId) : Option TenantState :=
  assocGet s.tenantList tid

def SystemState.machines (s : SystemState) (m : MachineId) : Option MachineRecord :=
  assocGet s.machineList m

def SystemState.accounts (s : SystemState) (acc : AccountId) : AccountState :=
  (assocGet s.accountList acc).getD .healthy

def SystemState.providerWorld (s : SystemState) (ap : AccountId × ProviderId) :
    ProviderResourceStatus :=
  (assocGet s.providerList ap).getD .absent

/-- Total ledger balance across all enrolled tenants (`LDG-9`). -/
@[req "LDG-9"]
def sumAllTenantBalances (s : SystemState) : Int :=
  assocSum (fun t => t.ledgerSum) s.tenantList

/-- Deployment synchronous-standby commit policy (`STO-7`, `ADR-0023`, `ADR-0045`). -/
def SyncCommitPolicy (s : SystemState) : Prop :=
  s.syncCommitEnabled = true

/-- Unbilled provider cost on machine `m`: exact provider-clock accrual minus cumulative posted
billing (`LDG-35`, `LDG-38`). -/
@[req "LDG-35"]
def unbilledProviderCost (s : SystemState) (m : MachineId) : Rat :=
  match s.machines m with
  | none => 0
  | some mr => mr.providerRate * (mr.providerBilledSecs : Rat) - (mr.postedTotal : Rat)

/-- A provider resource is tracked by a machine record with active runway. -/
def TrackedWithActiveRunway (s : SystemState) (acc : AccountId) (pid : ProviderId) : Prop :=
  ∃ m mr, s.machines m = some mr ∧ mr.account = acc ∧ mr.providerId = pid ∧
    mr.activeRunway = true

/-- A provider resource has an open cancellation episode or unresolved reconciliation record. -/
def HasOpenEpisodeOrReconciliation (s : SystemState) (acc : AccountId) (pid : ProviderId) : Prop :=
  (∃ eid ep, assocGet s.episodeList eid = some ep ∧ ep.account = acc ∧ ep.providerId = pid ∧
    ep.status ≠ .closed) ∨
  (∃ rr, assocGet s.reconcileList (acc, pid) = some rr ∧ rr.resolved = false)

/-- Either the provider account is non-healthy (halted/unreachable/terminated) or a recovery
incident alarm is currently active (`STO-56`, `PRV-41`). -/
def AccountHaltedOrIncidentAlarmActive (s : SystemState) (acc : AccountId) : Prop :=
  s.accounts acc ≠ .healthy ∨ ∃ inc, s.recoveryIncident = some inc ∧ inc.alarmActive = true

/-- The most recent transition dispatched a request to provider account `acc` (`PRV-41`). -/
def DispatchedToProvider (s : SystemState) (acc : AccountId) : Prop :=
  acc ∈ s.lastDispatches

/-! ## Decidable coverage checks used at recovery close -/

/-- Decidable check that `(acc, pid)` is covered by active runway, an open episode, an unresolved
reconciliation record, or a non-healthy account status. -/
def resourceCoveredBool (s : SystemState) (acc : AccountId) (pid : ProviderId) : Bool :=
  s.machineList.any (fun p =>
    p.2.account == acc && p.2.providerId == pid && p.2.activeRunway) ||
  s.episodeList.any (fun p =>
    p.2.account == acc && p.2.providerId == pid && p.2.status != .closed) ||
  (match assocGet s.reconcileList (acc, pid) with
   | some rr => !rr.resolved
   | none => false) ||
  (s.accounts acc != .healthy)

/-- Decidable check that every `.billing` resource in `s.providerList` is covered without relying
on the recovery-incident alarm. -/
def allBillingCovered (s : SystemState) : Bool :=
  s.providerList.all (fun p =>
    p.2 != .billing || resourceCoveredBool s p.1.1 p.1.2)

/-- Decidable check that account `acc` has no untracked `.billing` resource (outstanding work). -/
def accountHasNoUntrackedBilling (s : SystemState) (acc : AccountId) : Bool :=
  s.providerList.all (fun p =>
    p.1.1 != acc || p.2 != .billing ||
    s.machineList.any (fun mp =>
      mp.2.account == acc && mp.2.providerId == p.1.2 && mp.2.activeRunway) ||
    s.episodeList.any (fun ep =>
      ep.2.account == acc && ep.2.providerId == p.1.2 && ep.2.status != .closed) ||
    (match assocGet s.reconcileList (acc, p.1.2) with
     | some rr => !rr.resolved
     | none => false))

/-! ## Events and transition function -/

inductive Event
  | enrolTenant (tid : TenantId)
  | deposit (tid : TenantId) (amount : Int)
  | attributeDeposit (src dst : TenantId) (amount : Int)
  | takeSnapshot (tid : TenantId)
  | openCommitment (tid : TenantId) (m : MachineId) (amount : Int)
  | releaseCommitment (tid : TenantId) (m : MachineId)
  | provisionMachine (tid : TenantId) (m : MachineId) (acc : AccountId) (pid : ProviderId)
      (rate initCredit : Rat)
  | ambiguousProviderCreate (acc : AccountId) (pid : ProviderId)
  | providerTick (m : MachineId) (dt : Nat)
  | meterMachine (m : MachineId) (dt : Nat)
  | resetMeterPeriod (m : MachineId)
  | exhaustRunway (m : MachineId) (eid : EpisodeId)
  | episodeTransition (eid : EpisodeId) (newStatus : EpisodeStatus)
  | providerStop (acc : AccountId) (pid : ProviderId)
  | resolveReconciliation (acc : AccountId) (pid : ProviderId) (eid : EpisodeId)
  | setAccountStatus (acc : AccountId) (status : AccountState)
  | crashAndFailover (incidentId outageSecs lostMeterSecs : Nat) (lostPosted : Int)
  | completeSecondPass (acc : AccountId)
  | operatorClose (ep : RecoveryCloseTarget) (att : Attestation)
  deriving DecidableEq, Repr

def stepEnrol (s : SystemState) (tid : TenantId) : Option SystemState :=
  match s.tenants tid with
  | some _ => none
  | none =>
    let fresh : TenantState :=
      { ledgerSum := 0, available := 0, snapshotAvailable := 0, commitmentList := [] }
    some { s with tenantList := assocSet s.tenantList tid fresh, lastDispatches := [] }

def stepDeposit (s : SystemState) (tid : TenantId) (amount : Int) : Option SystemState :=
  if amount < 0 then none
  else
    match s.tenants tid with
    | none => none
    | some t =>
      let t' := { t with ledgerSum := t.ledgerSum + amount, available := t.available + amount }
      some { s with
        tenantList := assocSet s.tenantList tid t'
        totalDeposits := s.totalDeposits + amount
        lastDispatches := [] }

def stepAttribute (s : SystemState) (src dst : TenantId) (amount : Int) : Option SystemState :=
  if src = dst then none
  else if amount < 0 then none
  else
    match s.tenants src, s.tenants dst with
    | some tSrc, some tDst =>
      if amount ≤ tSrc.available then
        let tSrc' := { tSrc with
          ledgerSum := tSrc.ledgerSum - amount
          available := tSrc.available - amount }
        let tDst' := { tDst with
          ledgerSum := tDst.ledgerSum + amount
          available := tDst.available + amount }
        let ts1 := assocSet s.tenantList src tSrc'
        let ts2 := assocSet ts1 dst tDst'
        some { s with tenantList := ts2, lastDispatches := [] }
      else none
    | _, _ => none

def stepSnapshot (s : SystemState) (tid : TenantId) : Option SystemState :=
  match s.tenants tid with
  | none => none
  | some t =>
    let t' := { t with snapshotAvailable := t.available }
    some { s with tenantList := assocSet s.tenantList tid t', lastDispatches := [] }

def stepOpen (g : Guards) (s : SystemState) (tid : TenantId) (m : MachineId) (amount : Int) :
    Option SystemState :=
  if amount < 0 then none
  else
    match s.tenants tid with
    | none => none
    | some t =>
      match t.commitments m with
      | some _ => none
      | none =>
        let authBal := if g.serializedAuth then t.available else t.snapshotAvailable
        if amount ≤ authBal then
          let t' := { t with
            available := t.available - amount
            commitmentList := assocSet t.commitmentList m { reserved := amount } }
          some { s with tenantList := assocSet s.tenantList tid t', lastDispatches := [] }
        else none

def stepRelease (s : SystemState) (tid : TenantId) (m : MachineId) : Option SystemState :=
  match s.tenants tid with
  | none => none
  | some t =>
    match t.commitments m with
    | none => none
    | some c =>
      let t' := { t with
        available := t.available + c.reserved
        commitmentList := assocErase t.commitmentList m }
      some { s with tenantList := assocSet s.tenantList tid t', lastDispatches := [] }

def stepProvision (s : SystemState) (tid : TenantId) (m : MachineId) (acc : AccountId)
    (pid : ProviderId) (rate initCredit : Rat) : Option SystemState :=
  if decide (0 ≤ rate) && decide (0 ≤ initCredit) && decide (initCredit < 1) then
    if s.accounts acc != .healthy then none
    else if s.providerWorld (acc, pid) != .absent then none
    else
      match s.tenants tid, s.machines m with
      | some t, none =>
        match t.commitments m with
        | none => none
        | some _ =>
          let mr : MachineRecord :=
            { tenant := tid
              account := acc
              providerId := pid
              providerRate := rate
              providerBilledSecs := 0
              meteredSecs := 0
              roundingCredit := initCredit
              postedTotal := 0
              outageElapsedSecs := 0
              reconcileElapsedSecs := 0
              activeRunway := true }
          some { s with
            machineList := assocSet s.machineList m mr
            providerList := assocSet s.providerList (acc, pid) .billing
            lastDispatches := [acc] }
      | _, _ => none
  else none

def stepAmbiguousCreate (g : Guards) (s : SystemState) (acc : AccountId) (pid : ProviderId) :
    Option SystemState :=
  if s.accounts acc != .healthy then none
  else if s.providerWorld (acc, pid) != .absent then none
  else
    let plist' := assocSet s.providerList (acc, pid) .billing
    let rlist' :=
      if g.trackProviderOrders then
        assocSet s.reconcileList (acc, pid) { account := acc, providerId := pid, resolved := false }
      else s.reconcileList
    some { s with providerList := plist', reconcileList := rlist', lastDispatches := [acc] }

def stepProviderTick (s : SystemState) (m : MachineId) (dt : Nat) : Option SystemState :=
  match s.machines m with
  | none => none
  | some mr =>
    if s.accounts mr.account = .healthy &&
        !(decide (mr.reconcileElapsedSecs + dt ≤ s.reconcileWindowSecs)) then
      none
    else
      let mr' := { mr with
        providerBilledSecs := mr.providerBilledSecs + dt
        reconcileElapsedSecs := mr.reconcileElapsedSecs + dt }
      some { s with machineList := assocSet s.machineList m mr', lastDispatches := [] }

def stepMeter (g : Guards) (s : SystemState) (m : MachineId) (dt : Nat) : Option SystemState :=
  match s.machines m with
  | none => none
  | some mr =>
    if dt ≤ mr.providerBilledSecs - mr.meteredSecs then
      match s.tenants mr.tenant with
      | none => none
      | some t =>
        match t.commitments m with
        | none => none
        | some c =>
          let exact : Rat := mr.providerRate * (dt : Rat)
          let posted : Int := Provisiond.Meter.postedDebit exact mr.roundingCredit
          let nextR : Rat := Provisiond.Meter.nextCredit exact mr.roundingCredit
          let customerDebit : Int :=
            if g.clampAtCommitment then min posted c.reserved else posted
          let deficiency : Int := posted - customerDebit
          let c' : Commitment := { reserved := c.reserved - customerDebit }
          let t' : TenantState :=
            { t with
              ledgerSum := t.ledgerSum - customerDebit
              commitmentList := assocSet t.commitmentList m c' }
          let remReconcile := mr.reconcileElapsedSecs - dt
          let overflow := dt - mr.reconcileElapsedSecs
          let remOutage := mr.outageElapsedSecs - overflow
          let mr' : MachineRecord :=
            { mr with
              meteredSecs := mr.meteredSecs + dt
              roundingCredit := nextR
              postedTotal := mr.postedTotal + posted
              outageElapsedSecs := remOutage
              reconcileElapsedSecs := remReconcile }
          some { s with
            tenantList := assocSet s.tenantList mr.tenant t'
            totalPostedDebits := s.totalPostedDebits + customerDebit
            operatorDeficiency := s.operatorDeficiency + deficiency
            machineList := assocSet s.machineList m mr'
            lastDispatches := [] }
    else none

def stepResetPeriod (s : SystemState) (m : MachineId) : Option SystemState :=
  match s.machines m with
  | none => none
  | some mr =>
    let mr' := { mr with roundingCredit := 0 }
    some { s with machineList := assocSet s.machineList m mr', lastDispatches := [] }

def stepExhaust (s : SystemState) (m : MachineId) (eid : EpisodeId) : Option SystemState :=
  match s.machines m, assocGet s.episodeList eid with
  | some mr, none =>
    let mr' := { mr with activeRunway := false }
    let ep : EpisodeRecord :=
      { account := mr.account
        providerId := mr.providerId
        machine := some m
        status := .attempting }
    some { s with
      machineList := assocSet s.machineList m mr'
      episodeList := assocSet s.episodeList eid ep
      lastDispatches := [] }
  | _, _ => none

def episodeCanClose (s : SystemState) (ep : EpisodeRecord) : Bool :=
  (s.providerWorld (ep.account, ep.providerId) != .billing) ||
  (match ep.machine with
   | some m =>
     match s.machines m with
     | some mr =>
       mr.account == ep.account && mr.providerId == ep.providerId && mr.activeRunway
     | none => false
   | none => false)

def stepEpisode (s : SystemState) (eid : EpisodeId) (newStatus : EpisodeStatus) :
    Option SystemState :=
  match assocGet s.episodeList eid with
  | none => none
  | some ep =>
    if ep.status = .closed then none
    else if newStatus = .closed then
      if episodeCanClose s ep then
        let ep' := { ep with status := .closed }
        some { s with episodeList := assocSet s.episodeList eid ep', lastDispatches := [] }
      else none
    else
      let ep' := { ep with status := newStatus }
      some { s with episodeList := assocSet s.episodeList eid ep', lastDispatches := [] }

def stepProviderStop (s : SystemState) (acc : AccountId) (pid : ProviderId) : Option SystemState :=
  some { s with
    providerList := assocSet s.providerList (acc, pid) .stopped
    lastDispatches := [] }

def stepResolveRec (s : SystemState) (acc : AccountId) (pid : ProviderId) (eid : EpisodeId) :
    Option SystemState :=
  match assocGet s.reconcileList (acc, pid) with
  | none => none
  | some rr =>
    if rr.resolved then none
    else if s.providerWorld (acc, pid) != .billing then
      let rr' := { rr with resolved := true }
      some { s with
        reconcileList := assocSet s.reconcileList (acc, pid) rr'
        lastDispatches := [] }
    else
      match assocGet s.episodeList eid with
      | some _ => none
      | none =>
        let rr' := { rr with resolved := true }
        let ep : EpisodeRecord :=
          { account := acc, providerId := pid, machine := none, status := .attempting }
        some { s with
          reconcileList := assocSet s.reconcileList (acc, pid) rr'
          episodeList := assocSet s.episodeList eid ep
          lastDispatches := [] }

def stepSetAccountStatus (s : SystemState) (acc : AccountId) (status : AccountState) :
    Option SystemState :=
  if status = .healthy then none
  else if s.accounts acc = .terminated then none
  else
    some { s with accountList := assocSet s.accountList acc status, lastDispatches := [] }

def addOutage (outageSecs : Nat) (mr : MachineRecord) : MachineRecord :=
  { mr with
    providerBilledSecs := mr.providerBilledSecs + outageSecs
    outageElapsedSecs := mr.outageElapsedSecs + outageSecs }

def rewindAsync (outageSecs lostMeterSecs : Nat) (lostPosted : Int)
    (mr : MachineRecord) : MachineRecord :=
  { mr with
    providerBilledSecs := mr.providerBilledSecs + outageSecs
    meteredSecs := mr.meteredSecs - lostMeterSecs
    postedTotal := mr.postedTotal - lostPosted
    outageElapsedSecs := mr.outageElapsedSecs + outageSecs }

def stepCrashFailover (g : Guards) (s : SystemState)
    (incidentId outageSecs lostMeterSecs : Nat) (lostPosted : Int) : Option SystemState :=
  let inc : RecoveryIncident :=
    { incidentId := incidentId
      alarmActive := true
      secondPassCompleted := []
      closedAccounts := [] }
  if g.syncCommitFailover && s.syncCommitEnabled then
    if lostMeterSecs = 0 && lostPosted = 0 &&
        s.machineList.all (fun p =>
          s.accounts p.2.account != .healthy ||
          p.2.outageElapsedSecs + outageSecs ≤ s.maxOutageSecs) then
      let mlist' := s.machineList.map (fun p => (p.1, addOutage outageSecs p.2))
      some { s with
        machineList := mlist'
        recoveryIncident := some inc
        lastDispatches := [] }
    else none
  else
    let mlist' := s.machineList.map (fun p => (p.1, rewindAsync outageSecs lostMeterSecs lostPosted p.2))
    some { s with
      machineList := mlist'
      recoveryIncident := some inc
      lastDispatches := [] }

def stepCompleteSecondPass (s : SystemState) (acc : AccountId) : Option SystemState :=
  match s.recoveryIncident with
  | none => none
  | some inc =>
    if s.accounts acc != .healthy then none
    else if !accountHasNoUntrackedBilling s acc then none
    else
      let inc' := { inc with secondPassCompleted := acc :: inc.secondPassCompleted }
      some { s with recoveryIncident := some inc', lastDispatches := [acc] }

def stepOperatorClose (g : Guards) (s : SystemState)
    (ep : RecoveryCloseTarget) (att : Attestation) : Option SystemState :=
  match s.recoveryIncident with
  | none => none
  | some inc =>
    if inc.incidentId != ep.incidentId then none
    else
      match s.accounts ep.account with
      | .terminated =>
        let attOk :=
          (!g.requireTerminatedAttestation) ||
          (att.valid && att.nonEmpty && att.account == ep.account &&
           att.incidentId == ep.incidentId && accountHasNoUntrackedBilling s ep.account)
        if attOk then
          let alarm' := if allBillingCovered s then false else inc.alarmActive
          let inc' := { inc with
            closedAccounts := ep.account :: inc.closedAccounts
            alarmActive := alarm' }
          some { s with recoveryIncident := some inc', lastDispatches := [] }
        else none
      | .authHalted =>
        if g.haltDispatchOnAuthFailure then none
        else some { s with lastDispatches := [ep.account] }
      | .healthy =>
        if inc.secondPassCompleted.contains ep.account && allBillingCovered s then
          let inc' := { inc with
            closedAccounts := ep.account :: inc.closedAccounts
            alarmActive := false }
          some { s with recoveryIncident := some inc', lastDispatches := [] }
        else none
      | .unreachable => none

/-- Single transition step under guard configuration `g`. -/
def step? (g : Guards) (s : SystemState) : Event → Option SystemState
  | .enrolTenant tid => stepEnrol s tid
  | .deposit tid amount => stepDeposit s tid amount
  | .attributeDeposit src dst amount => stepAttribute s src dst amount
  | .takeSnapshot tid => stepSnapshot s tid
  | .openCommitment tid m amount => stepOpen g s tid m amount
  | .releaseCommitment tid m => stepRelease s tid m
  | .provisionMachine tid m acc pid rate initCredit =>
      stepProvision s tid m acc pid rate initCredit
  | .ambiguousProviderCreate acc pid => stepAmbiguousCreate g s acc pid
  | .providerTick m dt => stepProviderTick s m dt
  | .meterMachine m dt => stepMeter g s m dt
  | .resetMeterPeriod m => stepResetPeriod s m
  | .exhaustRunway m eid => stepExhaust s m eid
  | .episodeTransition eid newStatus => stepEpisode s eid newStatus
  | .providerStop acc pid => stepProviderStop s acc pid
  | .resolveReconciliation acc pid eid => stepResolveRec s acc pid eid
  | .setAccountStatus acc status => stepSetAccountStatus s acc status
  | .crashAndFailover incId outage lostM lostP =>
      stepCrashFailover g s incId outage lostM lostP
  | .completeSecondPass acc => stepCompleteSecondPass s acc
  | .operatorClose ep att => stepOperatorClose g s ep att

/-- Relational view of one admissible transition step. -/
def Step (g : Guards) (s : SystemState) (ev : Event) (s' : SystemState) : Prop :=
  step? g s ev = some s'

/-- Execute a finite sequence of events, stopping on the first refused event. -/
def run? (g : Guards) (s : SystemState) : List Event → Option SystemState
  | [] => some s
  | ev :: evs => (step? g s ev).bind (fun s' => run? g s' evs)

/-- Reachability from any valid initial state under guard configuration `g`. -/
inductive Reach (g : Guards) : SystemState → Prop
  | init (maxOutageSecs reconcileWindowSecs : Nat) (syncCommit : Bool) :
      Reach g (SystemState.init maxOutageSecs reconcileWindowSecs syncCommit)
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

/-! ## Well-formedness invariants -/

structure TenantWf (t : TenantState) : Prop where
  noDupCommitments : NoDupKeys t.commitmentList
  reservedNonneg   : ∀ m c, t.commitments m = some c → 0 ≤ c.reserved
  availableEq      : t.available = t.ledgerSum - sumReserved t.commitmentList
  availableNonneg  : 0 ≤ t.available

structure MachineWf (sync : Bool) (accFn : AccountId → AccountState)
    (maxOutage recWin : Nat) (mr : MachineRecord) : Prop where
  rateNonneg      : 0 ≤ mr.providerRate
  creditNonneg    : 0 ≤ mr.roundingCredit
  creditLtOne     : mr.roundingCredit < 1
  meteredLeBilled : mr.meteredSecs ≤ mr.providerBilledSecs
  meterBound      :
    sync = true →
    mr.providerRate * (mr.meteredSecs : Rat) - (mr.postedTotal : Rat) + mr.roundingCredit ≤ 1
  healthyWindow   :
    sync = true →
    accFn mr.account = .healthy →
    mr.outageElapsedSecs ≤ maxOutage ∧
    mr.reconcileElapsedSecs ≤ recWin ∧
    mr.providerBilledSecs - mr.meteredSecs ≤ mr.outageElapsedSecs + mr.reconcileElapsedSecs

structure StateWf (s : SystemState) : Prop where
  noDupTenants    : NoDupKeys s.tenantList
  noDupMachines   : NoDupKeys s.machineList
  noDupAccounts   : NoDupKeys s.accountList
  noDupProviders  : NoDupKeys s.providerList
  noDupEpisodes   : NoDupKeys s.episodeList
  noDupReconciles : NoDupKeys s.reconcileList
  tenantsWf       : ∀ tid t, s.tenants tid = some t → TenantWf t
  globalBalance   : s.totalDeposits - s.totalPostedDebits = sumAllTenantBalances s
  machinesWf      : ∀ m mr, s.machines m = some mr →
    MachineWf s.syncCommitEnabled s.accounts s.maxOutageSecs s.reconcileWindowSecs mr
  noZombieBilling : ∀ acc pid, s.providerWorld (acc, pid) = .billing →
    TrackedWithActiveRunway s acc pid ∨ HasOpenEpisodeOrReconciliation s acc pid ∨
    AccountHaltedOrIncidentAlarmActive s acc

/-! ## Arithmetic helpers for `Rat` -/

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

private theorem rat_sub_natCast {a b : Nat} (h : b ≤ a) :
    ((a - b : Nat) : Rat) = (a : Rat) - (b : Rat) := by
  have heq : a = (a - b) + b := by omega
  have hcast : (a : Rat) = ((a - b : Nat) : Rat) + (b : Rat) := by
    conv => lhs; rw [heq]
    exact rat_natCast_add (a - b) b
  grind

/-! ## Decidable coverage soundness -/

private theorem resourceCoveredBool_sound {s : SystemState} (hwf : StateWf s)
    {acc : AccountId} {pid : ProviderId}
    (hcov : resourceCoveredBool s acc pid = true) :
    TrackedWithActiveRunway s acc pid ∨ HasOpenEpisodeOrReconciliation s acc pid ∨
    s.accounts acc ≠ .healthy := by
  unfold resourceCoveredBool at hcov
  simp only [Bool.or_eq_true] at hcov
  rcases hcov with ((hm | he) | hr) | ha
  · left
    rw [List.any_eq_true] at hm
    rcases hm with ⟨⟨m, mr⟩, hmem, hcond⟩
    simp only [Bool.and_eq_true, beq_iff_eq] at hcond
    rcases hcond with ⟨⟨hacc, hpid⟩, hrun⟩
    exact ⟨m, mr, mem_assocGet hwf.noDupMachines hmem, hacc, hpid, hrun⟩
  · right; left; left
    rw [List.any_eq_true] at he
    rcases he with ⟨⟨eid, ep⟩, hmem, hcond⟩
    simp only [Bool.and_eq_true, beq_iff_eq, bne_iff_ne, ne_eq] at hcond
    rcases hcond with ⟨⟨hacc, hpid⟩, hst⟩
    exact ⟨eid, ep, mem_assocGet hwf.noDupEpisodes hmem, hacc, hpid, hst⟩
  · right; left; right
    cases hrec : assocGet s.reconcileList (acc, pid) with
    | none => simp [hrec] at hr
    | some rr =>
      rw [hrec] at hr
      simp only [Bool.not_eq_true'] at hr
      exact ⟨rr, rfl, hr⟩
  · right; right
    simp only [bne_iff_ne, ne_eq] at ha
    exact ha

private theorem allBillingCovered_sound {s : SystemState} (hwf : StateWf s)
    (hall : allBillingCovered s = true) {acc : AccountId} {pid : ProviderId}
    (hbill : s.providerWorld (acc, pid) = .billing) :
    TrackedWithActiveRunway s acc pid ∨ HasOpenEpisodeOrReconciliation s acc pid ∨
    s.accounts acc ≠ .healthy := by
  unfold SystemState.providerWorld at hbill
  cases hp : assocGet s.providerList (acc, pid) with
  | none => simp [hp] at hbill
  | some st =>
    simp only [hp, Option.getD_some] at hbill
    subst hbill
    have hmem := assocGet_mem hp
    unfold allBillingCovered at hall
    rw [List.all_eq_true] at hall
    have hitem := hall ((acc, pid), .billing) hmem
    simp only [Bool.or_eq_true, bne_self_eq_false, Bool.false_eq_true, false_or] at hitem
    exact resourceCoveredBool_sound hwf hitem

/-! ## Per-handler preservation lemmas -/

private theorem stateWf_init (maxOutage reconcileWindow : Nat) (syncCommit : Bool) :
    StateWf (SystemState.init maxOutage reconcileWindow syncCommit) := by
  refine ⟨trivial, trivial, trivial, trivial, trivial, trivial, ?_, ?_, ?_, ?_⟩
  · intro tid t h; simp [SystemState.init, SystemState.tenants, assocGet] at h
  · simp [SystemState.init, sumAllTenantBalances, assocSum]
  · intro m mr h; simp [SystemState.init, SystemState.machines, assocGet] at h
  · intro acc pid h; simp [SystemState.init, SystemState.providerWorld, assocGet] at h

private theorem preserve_enrol {s s' : SystemState} {tid : TenantId}
    (hwf : StateWf s) (h : stepEnrol s tid = some s') : StateWf s' := by
  unfold stepEnrol at h
  cases ht : s.tenants tid with
  | some _ => simp [ht] at h
  | none =>
    simp only [ht, Option.some.injEq] at h
    subst h
    refine ⟨noDupKeys_set _ _ _ hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts,
            hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles, ?_, ?_,
            hwf.machinesWf, hwf.noZombieBilling⟩
    · intro tid' t' hget
      by_cases heq : tid' = tid
      · subst heq
        simp only [SystemState.tenants, assocGet_set_self, Option.some.injEq] at hget
        subst hget
        refine ⟨trivial, ?_, ?_, ?_⟩
        · intro m c hc; simp [TenantState.commitments, assocGet] at hc
        · simp [sumReserved, assocSum]
        · dsimp only; omega
      · simp only [SystemState.tenants, assocGet_set_other _ _ _ _ heq] at hget
        exact hwf.tenantsWf tid' t' hget
    · dsimp only [sumAllTenantBalances]
      rw [assocSum_set_none _ _ _ _ ht]
      have hgb := hwf.globalBalance
      dsimp only [sumAllTenantBalances] at hgb
      dsimp only
      omega

private theorem preserve_deposit {s s' : SystemState} {tid : TenantId} {amount : Int}
    (hwf : StateWf s) (h : stepDeposit s tid amount = some s') : StateWf s' := by
  unfold stepDeposit at h
  split at h
  · cases h
  · rename_i hge
    cases ht : s.tenants tid with
    | none => simp [ht] at h
    | some t =>
      simp only [ht, Option.some.injEq] at h
      subst h
      have htwf := hwf.tenantsWf tid t ht
      refine ⟨noDupKeys_set _ _ _ hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts,
              hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles, ?_, ?_,
              hwf.machinesWf, hwf.noZombieBilling⟩
      · intro tid' t' hget
        by_cases heq : tid' = tid
        · subst heq
          simp only [SystemState.tenants, assocGet_set_self, Option.some.injEq] at hget
          subst hget
          refine ⟨htwf.noDupCommitments, htwf.reservedNonneg, ?_, ?_⟩
          · dsimp only; have := htwf.availableEq; omega
          · dsimp only; have := htwf.availableNonneg; omega
        · simp only [SystemState.tenants, assocGet_set_other _ _ _ _ heq] at hget
          exact hwf.tenantsWf tid' t' hget
      · dsimp only [sumAllTenantBalances]
        rw [assocSum_set_some _ _ _ _ _ hwf.noDupTenants ht]
        have hgb := hwf.globalBalance
        dsimp only [sumAllTenantBalances] at hgb
        dsimp only
        omega

private theorem preserve_attribute {s s' : SystemState} {src dst : TenantId} {amount : Int}
    (hwf : StateWf s) (h : stepAttribute s src dst amount = some s') : StateWf s' := by
  unfold stepAttribute at h
  split at h
  · cases h
  · rename_i hne
    split at h
    · cases h
    · rename_i hge
      cases hsrc : s.tenants src with
      | none => simp [hsrc] at h
      | some tSrc =>
        cases hdst : s.tenants dst with
        | none => simp [hsrc, hdst] at h
        | some tDst =>
          simp only [hsrc, hdst] at h
          split at h
          · rename_i hle
            simp only [Option.some.injEq] at h
            subst h
            have hwfSrc := hwf.tenantsWf src tSrc hsrc
            have hwfDst := hwf.tenantsWf dst tDst hdst
            let tSrc' := { tSrc with
              ledgerSum := tSrc.ledgerSum - amount
              available := tSrc.available - amount }
            let tDst' := { tDst with
              ledgerSum := tDst.ledgerSum + amount
              available := tDst.available + amount }
            have hnd1 := noDupKeys_set s.tenantList src tSrc' hwf.noDupTenants
            have hnd2 := noDupKeys_set (assocSet s.tenantList src tSrc') dst tDst' hnd1
            have hdst1 : assocGet (assocSet s.tenantList src tSrc') dst = some tDst := by
              rw [assocGet_set_other _ _ _ _ (Ne.symm hne)]
              exact hdst
            refine ⟨hnd2, hwf.noDupMachines, hwf.noDupAccounts, hwf.noDupProviders,
                    hwf.noDupEpisodes, hwf.noDupReconciles, ?_, ?_,
                    hwf.machinesWf, hwf.noZombieBilling⟩
            · intro tid' t' hget
              by_cases hd : tid' = dst
              · subst hd
                simp only [SystemState.tenants, assocGet_set_self, Option.some.injEq] at hget
                subst hget
                refine ⟨hwfDst.noDupCommitments, hwfDst.reservedNonneg, ?_, ?_⟩
                · dsimp only; have := hwfDst.availableEq; omega
                · dsimp only; have := hwfDst.availableNonneg; omega
              · simp only [SystemState.tenants, assocGet_set_other _ _ _ _ hd] at hget
                by_cases hs : tid' = src
                · subst hs
                  simp only [assocGet_set_self, Option.some.injEq] at hget
                  subst hget
                  refine ⟨hwfSrc.noDupCommitments, hwfSrc.reservedNonneg, ?_, ?_⟩
                  · dsimp only; have := hwfSrc.availableEq; omega
                  · dsimp only; omega
                · rw [assocGet_set_other _ _ _ _ hs] at hget
                  exact hwf.tenantsWf tid' t' hget
            · dsimp only [sumAllTenantBalances]
              rw [assocSum_set_some _ _ _ _ _ hnd1 hdst1]
              rw [assocSum_set_some _ _ _ _ _ hwf.noDupTenants hsrc]
              have hgb := hwf.globalBalance
              dsimp only [sumAllTenantBalances] at hgb
              dsimp only [tSrc', tDst']
              omega
          · cases h

private theorem preserve_snapshot {s s' : SystemState} {tid : TenantId}
    (hwf : StateWf s) (h : stepSnapshot s tid = some s') : StateWf s' := by
  unfold stepSnapshot at h
  cases ht : s.tenants tid with
  | none => simp [ht] at h
  | some t =>
    simp only [ht, Option.some.injEq] at h
    subst h
    have htwf := hwf.tenantsWf tid t ht
    refine ⟨noDupKeys_set _ _ _ hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts,
            hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles, ?_, ?_,
            hwf.machinesWf, hwf.noZombieBilling⟩
    · intro tid' t' hget
      by_cases heq : tid' = tid
      · subst heq
        simp only [SystemState.tenants, assocGet_set_self, Option.some.injEq] at hget
        subst hget
        exact ⟨htwf.noDupCommitments, htwf.reservedNonneg, htwf.availableEq, htwf.availableNonneg⟩
      · simp only [SystemState.tenants, assocGet_set_other _ _ _ _ heq] at hget
        exact hwf.tenantsWf tid' t' hget
    · dsimp only [sumAllTenantBalances]
      rw [assocSum_set_some _ _ _ _ _ hwf.noDupTenants ht]
      have hgb := hwf.globalBalance
      dsimp only [sumAllTenantBalances] at hgb
      dsimp only
      omega

private theorem preserve_open {s s' : SystemState} {tid : TenantId} {m : MachineId} {amount : Int}
    (hwf : StateWf s) (h : stepOpen current s tid m amount = some s') : StateWf s' := by
  unfold stepOpen at h
  split at h
  · cases h
  · rename_i hge
    have hnn : 0 ≤ amount := by omega
    cases ht : s.tenants tid with
    | none => simp [ht] at h
    | some t =>
      simp only [ht] at h
      cases hc : t.commitments m with
      | some _ => simp [hc] at h
      | none =>
        simp only [hc, current, ite_true] at h
        split at h
        · rename_i hle
          simp only [Option.some.injEq] at h
          subst h
          have htwf := hwf.tenantsWf tid t ht
          refine ⟨noDupKeys_set _ _ _ hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts,
                  hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles, ?_, ?_,
                  hwf.machinesWf, hwf.noZombieBilling⟩
          · intro tid' t' hget
            by_cases heq : tid' = tid
            · subst heq
              simp only [SystemState.tenants, assocGet_set_self, Option.some.injEq] at hget
              subst hget
              refine ⟨noDupKeys_set _ _ _ htwf.noDupCommitments, ?_, ?_, ?_⟩
              · intro m' c' hm'
                by_cases hm : m' = m
                · subst hm
                  simp only [TenantState.commitments, assocGet_set_self, Option.some.injEq] at hm'
                  subst hm'
                  exact hnn
                · simp only [TenantState.commitments, assocGet_set_other _ _ _ _ hm] at hm'
                  exact htwf.reservedNonneg m' c' hm'
              · dsimp only [sumReserved]
                rw [assocSum_set_none _ _ _ _ hc]
                have := htwf.availableEq
                dsimp only [sumReserved] at this
                dsimp only
                omega
              · dsimp only; omega
            · simp only [SystemState.tenants, assocGet_set_other _ _ _ _ heq] at hget
              exact hwf.tenantsWf tid' t' hget
          · dsimp only [sumAllTenantBalances]
            rw [assocSum_set_some _ _ _ _ _ hwf.noDupTenants ht]
            have hgb := hwf.globalBalance
            dsimp only [sumAllTenantBalances] at hgb
            dsimp only
            omega
        · cases h

private theorem preserve_release {s s' : SystemState} {tid : TenantId} {m : MachineId}
    (hwf : StateWf s) (h : stepRelease s tid m = some s') : StateWf s' := by
  unfold stepRelease at h
  cases ht : s.tenants tid with
  | none => simp [ht] at h
  | some t =>
    simp only [ht] at h
    cases hc : t.commitments m with
    | none => simp [hc] at h
    | some c =>
      simp only [hc, Option.some.injEq] at h
      subst h
      have htwf := hwf.tenantsWf tid t ht
      have hc0 := htwf.reservedNonneg m c hc
      refine ⟨noDupKeys_set _ _ _ hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts,
              hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles, ?_, ?_,
              hwf.machinesWf, hwf.noZombieBilling⟩
      · intro tid' t' hget
        by_cases heq : tid' = tid
        · subst heq
          simp only [SystemState.tenants, assocGet_set_self, Option.some.injEq] at hget
          subst hget
          refine ⟨noDupKeys_erase _ _ htwf.noDupCommitments, ?_, ?_, ?_⟩
          · intro m' c' hm'
            by_cases hm : m' = m
            · subst hm
              simp only [TenantState.commitments] at hm'
              rw [assocGet_erase_self _ _ htwf.noDupCommitments] at hm'
              cases hm'
            · simp only [TenantState.commitments, assocGet_erase_other _ _ _ hm] at hm'
              exact htwf.reservedNonneg m' c' hm'
          · dsimp only [sumReserved]
            rw [assocSum_erase_some _ _ _ _ htwf.noDupCommitments hc]
            have := htwf.availableEq
            dsimp only [sumReserved] at this
            omega
          · dsimp only; have := htwf.availableNonneg; omega
        · simp only [SystemState.tenants, assocGet_set_other _ _ _ _ heq] at hget
          exact hwf.tenantsWf tid' t' hget
      · dsimp only [sumAllTenantBalances]
        rw [assocSum_set_some _ _ _ _ _ hwf.noDupTenants ht]
        have hgb := hwf.globalBalance
        dsimp only [sumAllTenantBalances] at hgb
        dsimp only
        omega

private theorem preserve_provision {s s' : SystemState} {tid : TenantId} {m : MachineId}
    {acc : AccountId} {pid : ProviderId} {rate initCredit : Rat}
    (hwf : StateWf s) (h : stepProvision s tid m acc pid rate initCredit = some s') :
    StateWf s' := by
  unfold stepProvision at h
  split at h
  · rename_i hrat
    simp only [Bool.and_eq_true, decide_eq_true_eq] at hrat
    rcases hrat with ⟨⟨hr0, hc0⟩, hc1⟩
    split at h
    · cases h
    · split at h
      · cases h
      · cases ht : s.tenants tid with
        | none => simp [ht] at h
        | some t =>
          cases hm : s.machines m with
          | some _ => simp [ht, hm] at h
          | none =>
            simp only [ht, hm] at h
            cases hc : t.commitments m with
            | none => simp [hc] at h
            | some c =>
              simp only [hc, Option.some.injEq] at h
              subst h
              refine ⟨hwf.noDupTenants, noDupKeys_set _ _ _ hwf.noDupMachines, hwf.noDupAccounts,
                      noDupKeys_set _ _ _ hwf.noDupProviders, hwf.noDupEpisodes,
                      hwf.noDupReconciles, hwf.tenantsWf, hwf.globalBalance, ?_, ?_⟩
              · intro m' mr' hget
                by_cases hmeq : m' = m
                · subst hmeq
                  simp only [SystemState.machines, assocGet_set_self, Option.some.injEq] at hget
                  subst hget
                  refine ⟨hr0, hc0, hc1, Nat.le_refl 0, ?_, ?_⟩
                  · intro _
                    change rate * ((0 : Nat) : Rat) - ((0 : Int) : Rat) + initCredit ≤ 1
                    have h0 : ((0 : Nat) : Rat) = 0 := rfl
                    have hi0 : ((0 : Int) : Rat) = 0 := rfl
                    rw [h0, hi0]
                    grind
                  · intro _ _; exact ⟨Nat.zero_le _, Nat.zero_le _, Nat.le_refl 0⟩
                · simp only [SystemState.machines, assocGet_set_other _ _ _ _ hmeq] at hget
                  exact hwf.machinesWf m' mr' hget
              · intro acc' pid' hbill
                by_cases hap : (acc', pid') = (acc, pid)
                · rcases Prod.mk.inj hap with ⟨rfl, rfl⟩
                  left
                  exact ⟨m, _, assocGet_set_self _ _ _, rfl, rfl, rfl⟩
                · simp only [SystemState.providerWorld, assocGet_set_other _ _ _ _ hap] at hbill
                  rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
                  · left
                    rcases htrk with ⟨m', mr', hm', h1, h2, h3⟩
                    have hne : m' ≠ m := by
                      intro heq; subst heq; rw [hm] at hm'; cases hm'
                    exact ⟨m', mr', by rw [SystemState.machines, assocGet_set_other _ _ _ _ hne]; exact hm', h1, h2, h3⟩
                  · right; left; exact hep
                  · right; right; exact halm
  · cases h

private theorem preserve_ambiguousCreate {s s' : SystemState} {acc : AccountId} {pid : ProviderId}
    (hwf : StateWf s) (h : stepAmbiguousCreate current s acc pid = some s') : StateWf s' := by
  unfold stepAmbiguousCreate at h
  split at h
  · cases h
  · split at h
    · cases h
    · simp only [current, ite_true, Option.some.injEq] at h
      subst h
      refine ⟨hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts,
              noDupKeys_set _ _ _ hwf.noDupProviders, hwf.noDupEpisodes,
              noDupKeys_set _ _ _ hwf.noDupReconciles, hwf.tenantsWf, hwf.globalBalance,
              hwf.machinesWf, ?_⟩
      intro acc' pid' hbill
      by_cases hap : (acc', pid') = (acc, pid)
      · rcases Prod.mk.inj hap with ⟨rfl, rfl⟩
        right; left; right
        exact ⟨_, assocGet_set_self _ _ _, rfl⟩
      · simp only [SystemState.providerWorld, assocGet_set_other _ _ _ _ hap] at hbill
        rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
        · left; exact htrk
        · right; left
          rcases hep with he | ⟨rr, hrr, hres⟩
          · left; exact he
          · right
            exact ⟨rr, by rw [assocGet_set_other _ _ _ _ hap]; exact hrr, hres⟩
        · right; right; exact halm

private theorem preserve_providerTick {s s' : SystemState} {m : MachineId} {dt : Nat}
    (hwf : StateWf s) (h : stepProviderTick s m dt = some s') : StateWf s' := by
  unfold stepProviderTick at h
  cases hm : s.machines m with
  | none => simp [hm] at h
  | some mr =>
    simp only [hm] at h
    split at h
    · cases h
    · rename_i hnot
      simp only [Option.some.injEq] at h
      subst h
      have hmwf := hwf.machinesWf m mr hm
      refine ⟨hwf.noDupTenants, noDupKeys_set _ _ _ hwf.noDupMachines, hwf.noDupAccounts,
              hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles, hwf.tenantsWf,
              hwf.globalBalance, ?_, ?_⟩
      · intro m' mr' hget
        by_cases hmeq : m' = m
        · subst hmeq
          simp only [SystemState.machines, assocGet_set_self, Option.some.injEq] at hget
          subst hget
          refine ⟨hmwf.rateNonneg, hmwf.creditNonneg, hmwf.creditLtOne,
                  by dsimp only; have := hmwf.meteredLeBilled; omega, hmwf.meterBound, ?_⟩
          intro hsync hacc
          change s.syncCommitEnabled = true at hsync
          change s.accounts mr.account = .healthy at hacc
          have ⟨ho, hr, hdiff⟩ := hmwf.healthyWindow hsync hacc
          have hok' : mr.reconcileElapsedSecs + dt ≤ s.reconcileWindowSecs := by
            by_cases hle : mr.reconcileElapsedSecs + dt ≤ s.reconcileWindowSecs
            · exact hle
            · exfalso; apply hnot
              simp [hacc, hle]
          dsimp only
          have := hmwf.meteredLeBilled
          exact ⟨ho, hok', by omega⟩
        · simp only [SystemState.machines, assocGet_set_other _ _ _ _ hmeq] at hget
          exact hwf.machinesWf m' mr' hget
      · intro acc' pid' hbill
        rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
        · left
          rcases htrk with ⟨m', mr', hm', h1, h2, h3⟩
          by_cases hmeq : m' = m
          · subst hmeq
            rw [hm] at hm'; cases hm'
            exact ⟨m', _, assocGet_set_self _ _ _, h1, h2, h3⟩
          · exact ⟨m', mr', by rw [SystemState.machines, assocGet_set_other _ _ _ _ hmeq]; exact hm', h1, h2, h3⟩
        · right; left; exact hep
        · right; right; exact halm

private theorem preserve_meter {s s' : SystemState} {m : MachineId} {dt : Nat}
    (hwf : StateWf s) (h : stepMeter current s m dt = some s') : StateWf s' := by
  unfold stepMeter at h
  cases hm : s.machines m with
  | none => simp [hm] at h
  | some mr =>
    simp only [hm] at h
    split at h
    · rename_i hdt
      cases ht : s.tenants mr.tenant with
      | none => simp [ht] at h
      | some t =>
        simp only [ht] at h
        cases hc : t.commitments m with
        | none => simp [hc] at h
        | some c =>
          simp only [hc, current, ite_true, Option.some.injEq] at h
          subst h
          have hmwf := hwf.machinesWf m mr hm
          have htwf := hwf.tenantsWf mr.tenant t ht
          have hc0 := htwf.reservedNonneg m c hc
          let exact : Rat := mr.providerRate * (dt : Rat)
          let posted : Int := Provisiond.Meter.postedDebit exact mr.roundingCredit
          let nextR : Rat := Provisiond.Meter.nextCredit exact mr.roundingCredit
          have hexact0 : 0 ≤ exact := Rat.mul_nonneg hmwf.rateNonneg (rat_natCast_nonneg dt)
          have hposted0 : 0 ≤ posted :=
            Provisiond.Meter.postedDebit_nonneg exact mr.roundingCredit hexact0 hmwf.creditLtOne
          refine ⟨noDupKeys_set _ _ _ hwf.noDupTenants, noDupKeys_set _ _ _ hwf.noDupMachines,
                  hwf.noDupAccounts, hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles,
                  ?_, ?_, ?_, ?_⟩
          · intro tid' t' hget
            by_cases hteq : tid' = mr.tenant
            · subst hteq
              simp only [SystemState.tenants, assocGet_set_self, Option.some.injEq] at hget
              subst hget
              refine ⟨noDupKeys_set _ _ _ htwf.noDupCommitments, ?_, ?_, htwf.availableNonneg⟩
              · intro m' c' hm'
                by_cases hmeq : m' = m
                · subst hmeq
                  simp only [TenantState.commitments, assocGet_set_self, Option.some.injEq] at hm'
                  subst hm'
                  change 0 ≤ c.reserved - min posted c.reserved
                  omega
                · simp only [TenantState.commitments, assocGet_set_other _ _ _ _ hmeq] at hm'
                  exact htwf.reservedNonneg m' c' hm'
              · dsimp only [sumReserved]
                rw [assocSum_set_some _ _ _ _ _ htwf.noDupCommitments hc]
                have := htwf.availableEq
                dsimp only [sumReserved] at this
                dsimp only
                omega
            · simp only [SystemState.tenants, assocGet_set_other _ _ _ _ hteq] at hget
              exact hwf.tenantsWf tid' t' hget
          · dsimp only [sumAllTenantBalances]
            rw [assocSum_set_some _ _ _ _ _ hwf.noDupTenants ht]
            have hgb := hwf.globalBalance
            dsimp only [sumAllTenantBalances] at hgb
            dsimp only
            omega
          · intro m' mr' hget
            by_cases hmeq : m' = m
            · subst hmeq
              simp only [SystemState.machines, assocGet_set_self, Option.some.injEq] at hget
              subst hget
              refine ⟨hmwf.rateNonneg,
                      Provisiond.Meter.nextCredit_nonneg exact mr.roundingCredit,
                      Provisiond.Meter.nextCredit_lt_one exact mr.roundingCredit,
                      by dsimp only; have := hmwf.meteredLeBilled; omega, ?_, ?_⟩
              · intro hsync
                have hmb := hmwf.meterBound hsync
                have hcast := rat_natCast_add mr.meteredSecs dt
                have hint : ((mr.postedTotal + posted : Int) : Rat) =
                    (mr.postedTotal : Rat) + (posted : Rat) :=
                  Rat.intCast_add mr.postedTotal posted
                change mr.providerRate * ((mr.meteredSecs + dt : Nat) : Rat) -
                    ((mr.postedTotal + posted : Int) : Rat) + nextR ≤ 1
                rw [hcast, hint]
                have hnr : nextR = mr.roundingCredit + (posted : Rat) - exact := rfl
                rw [hnr]
                have hex : exact = mr.providerRate * (dt : Rat) := rfl
                rw [hex]
                grind
              · intro hsync hacc
                have ⟨ho, hr, hdiff⟩ := hmwf.healthyWindow hsync hacc
                have := hmwf.meteredLeBilled
                dsimp only
                exact ⟨by omega, by omega, by omega⟩
            · simp only [SystemState.machines, assocGet_set_other _ _ _ _ hmeq] at hget
              exact hwf.machinesWf m' mr' hget
          · intro acc' pid' hbill
            rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
            · left
              rcases htrk with ⟨m', mr', hm', h1, h2, h3⟩
              by_cases hmeq : m' = m
              · subst hmeq
                rw [hm] at hm'; cases hm'
                exact ⟨m', _, assocGet_set_self _ _ _, h1, h2, h3⟩
              · exact ⟨m', mr', by rw [SystemState.machines, assocGet_set_other _ _ _ _ hmeq]; exact hm', h1, h2, h3⟩
            · right; left; exact hep
            · right; right; exact halm
    · cases h

private theorem preserve_resetPeriod {s s' : SystemState} {m : MachineId}
    (hwf : StateWf s) (h : stepResetPeriod s m = some s') : StateWf s' := by
  unfold stepResetPeriod at h
  cases hm : s.machines m with
  | none => simp [hm] at h
  | some mr =>
    simp only [hm, Option.some.injEq] at h
    subst h
    have hmwf := hwf.machinesWf m mr hm
    refine ⟨hwf.noDupTenants, noDupKeys_set _ _ _ hwf.noDupMachines, hwf.noDupAccounts,
            hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles, hwf.tenantsWf,
            hwf.globalBalance, ?_, ?_⟩
    · intro m' mr' hget
      by_cases hmeq : m' = m
      · subst hmeq
        simp only [SystemState.machines, assocGet_set_self, Option.some.injEq] at hget
        subst hget
        refine ⟨hmwf.rateNonneg, by change (0 : Rat) ≤ 0; decide,
                by change (0 : Rat) < 1; decide, hmwf.meteredLeBilled, ?_, hmwf.healthyWindow⟩
        intro hsync
        have hmb := hmwf.meterBound hsync
        have hc0 := hmwf.creditNonneg
        dsimp only
        grind
      · simp only [SystemState.machines, assocGet_set_other _ _ _ _ hmeq] at hget
        exact hwf.machinesWf m' mr' hget
    · intro acc' pid' hbill
      rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
      · left
        rcases htrk with ⟨m', mr', hm', h1, h2, h3⟩
        by_cases hmeq : m' = m
        · subst hmeq
          rw [hm] at hm'; cases hm'
          exact ⟨m', _, assocGet_set_self _ _ _, h1, h2, h3⟩
        · exact ⟨m', mr', by rw [SystemState.machines, assocGet_set_other _ _ _ _ hmeq]; exact hm', h1, h2, h3⟩
      · right; left; exact hep
      · right; right; exact halm

private theorem preserve_exhaust {s s' : SystemState} {m : MachineId} {eid : EpisodeId}
    (hwf : StateWf s) (h : stepExhaust s m eid = some s') : StateWf s' := by
  unfold stepExhaust at h
  cases hm : s.machines m with
  | none => simp [hm] at h
  | some mr =>
    cases he : assocGet s.episodeList eid with
    | some _ => simp [hm, he] at h
    | none =>
      simp only [hm, he, Option.some.injEq] at h
      subst h
      have hmwf := hwf.machinesWf m mr hm
      refine ⟨hwf.noDupTenants, noDupKeys_set _ _ _ hwf.noDupMachines, hwf.noDupAccounts,
              hwf.noDupProviders, noDupKeys_set _ _ _ hwf.noDupEpisodes, hwf.noDupReconciles,
              hwf.tenantsWf, hwf.globalBalance, ?_, ?_⟩
      · intro m' mr' hget
        by_cases hmeq : m' = m
        · subst hmeq
          simp only [SystemState.machines, assocGet_set_self, Option.some.injEq] at hget
          subst hget
          exact ⟨hmwf.rateNonneg, hmwf.creditNonneg, hmwf.creditLtOne, hmwf.meteredLeBilled,
                 hmwf.meterBound, hmwf.healthyWindow⟩
        · simp only [SystemState.machines, assocGet_set_other _ _ _ _ hmeq] at hget
          exact hwf.machinesWf m' mr' hget
      · intro acc' pid' hbill
        by_cases hap : acc' = mr.account ∧ pid' = mr.providerId
        · rcases hap with ⟨rfl, rfl⟩
          right; left; left
          exact ⟨eid, _, assocGet_set_self _ _ _, rfl, rfl, fun hcl => EpisodeStatus.noConfusion hcl⟩
        · rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
          · left
            rcases htrk with ⟨m', mr', hm', h1, h2, h3⟩
            have hne : m' ≠ m := by
              intro hmeq; subst hmeq; rw [hm] at hm'; cases hm'; exact hap ⟨h1.symm, h2.symm⟩
            exact ⟨m', mr', by rw [SystemState.machines, assocGet_set_other _ _ _ _ hne]; exact hm', h1, h2, h3⟩
          · right; left
            rcases hep with ⟨eid', ep', he', h1, h2, h3⟩ | hrr
            · left
              have hne : eid' ≠ eid := by
                intro heq; subst heq; rw [he] at he'; cases he'
              exact ⟨eid', ep', by rw [assocGet_set_other _ _ _ _ hne]; exact he', h1, h2, h3⟩
            · right; exact hrr
          · right; right; exact halm

private theorem preserve_episode {s s' : SystemState} {eid : EpisodeId} {newStatus : EpisodeStatus}
    (hwf : StateWf s) (h : stepEpisode s eid newStatus = some s') : StateWf s' := by
  unfold stepEpisode at h
  cases he : assocGet s.episodeList eid with
  | none => simp [he] at h
  | some ep =>
    simp only [he] at h
    by_cases hepCl : ep.status = .closed
    · simp [hepCl] at h
    · simp only [hepCl, ite_false] at h
      by_cases hcl : newStatus = .closed
      · simp only [hcl, ite_true] at h
        by_cases hok : episodeCanClose s ep = true
        · simp only [hok, ite_true, Option.some.injEq] at h
          subst h
          refine ⟨hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts, hwf.noDupProviders,
                  noDupKeys_set _ _ _ hwf.noDupEpisodes, hwf.noDupReconciles, hwf.tenantsWf,
                  hwf.globalBalance, hwf.machinesWf, ?_⟩
          intro acc' pid' hbill
          rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
          · left; exact htrk
          · rcases hep with ⟨eid', ep', he', h1, h2, h3⟩ | hrr
            · by_cases heq : eid' = eid
              · subst heq
                rw [he] at he'; cases he'
                unfold episodeCanClose at hok
                simp only [Bool.or_eq_true, bne_iff_ne, ne_eq] at hok
                rcases hok with hnb | hmok
                · rw [h1, h2] at hnb; exact absurd hbill hnb
                · cases hmach : ep.machine with
                  | none => simp [hmach] at hmok
                  | some m =>
                    rw [hmach] at hmok
                    dsimp only at hmok
                    cases hgetm : s.machines m with
                    | none => simp [hgetm] at hmok
                    | some mr =>
                      rw [hgetm] at hmok
                      dsimp only at hmok
                      simp only [Bool.and_eq_true, beq_iff_eq] at hmok
                      rcases hmok with ⟨⟨ha, hp⟩, hrun⟩
                      left
                      exact ⟨m, mr, hgetm, ha.trans h1, hp.trans h2, hrun⟩
              · right; left; left
                exact ⟨eid', ep', by rw [assocGet_set_other _ _ _ _ heq]; exact he', h1, h2, h3⟩
            · right; left; right; exact hrr
          · right; right; exact halm
        · simp [hok] at h
      · simp only [hcl, ite_false, Option.some.injEq] at h
        subst h
        refine ⟨hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts, hwf.noDupProviders,
                noDupKeys_set _ _ _ hwf.noDupEpisodes, hwf.noDupReconciles, hwf.tenantsWf,
                hwf.globalBalance, hwf.machinesWf, ?_⟩
        intro acc' pid' hbill
        rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
        · left; exact htrk
        · rcases hep with ⟨eid', ep', he', h1, h2, h3⟩ | hrr
          · by_cases heq : eid' = eid
            · subst heq
              rw [he] at he'; cases he'
              right; left; left
              exact ⟨eid', { ep with status := newStatus }, assocGet_set_self _ _ _, h1, h2, hcl⟩
            · right; left; left
              exact ⟨eid', ep', by rw [assocGet_set_other _ _ _ _ heq]; exact he', h1, h2, h3⟩
          · right; left; right; exact hrr
        · right; right; exact halm

private theorem preserve_providerStop {s s' : SystemState} {acc : AccountId} {pid : ProviderId}
    (hwf : StateWf s) (h : stepProviderStop s acc pid = some s') : StateWf s' := by
  unfold stepProviderStop at h
  simp only [Option.some.injEq] at h
  subst h
  refine ⟨hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts,
          noDupKeys_set _ _ _ hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles,
          hwf.tenantsWf, hwf.globalBalance, hwf.machinesWf, ?_⟩
  intro acc' pid' hbill
  by_cases hap : (acc', pid') = (acc, pid)
  · rcases Prod.mk.inj hap with ⟨rfl, rfl⟩
    simp [SystemState.providerWorld, assocGet_set_self] at hbill
  · simp only [SystemState.providerWorld, assocGet_set_other _ _ _ _ hap] at hbill
    exact hwf.noZombieBilling acc' pid' hbill

private theorem preserve_resolveRec {s s' : SystemState} {acc : AccountId} {pid : ProviderId}
    {eid : EpisodeId} (hwf : StateWf s) (h : stepResolveRec s acc pid eid = some s') :
    StateWf s' := by
  unfold stepResolveRec at h
  cases hrr : assocGet s.reconcileList (acc, pid) with
  | none => simp [hrr] at h
  | some rr =>
    simp only [hrr] at h
    split at h
    · cases h
    · split at h
      · rename_i hnb
        simp only [Option.some.injEq] at h
        subst h
        refine ⟨hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts, hwf.noDupProviders,
                hwf.noDupEpisodes, noDupKeys_set _ _ _ hwf.noDupReconciles, hwf.tenantsWf,
                hwf.globalBalance, hwf.machinesWf, ?_⟩
        intro acc' pid' hbill
        have hap : (acc', pid') ≠ (acc, pid) := by
          intro heq
          rcases Prod.mk.inj heq with ⟨rfl, rfl⟩
          simp only [bne_iff_ne, ne_eq] at hnb
          exact hnb hbill
        rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
        · left; exact htrk
        · right; left
          rcases hep with he | ⟨rr', hrr', hres'⟩
          · left; exact he
          · right
            exact ⟨rr', by rw [assocGet_set_other _ _ _ _ hap]; exact hrr', hres'⟩
        · right; right; exact halm
      · cases he : assocGet s.episodeList eid with
        | some _ => simp [he] at h
        | none =>
          simp only [he, Option.some.injEq] at h
          subst h
          refine ⟨hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts, hwf.noDupProviders,
                  noDupKeys_set _ _ _ hwf.noDupEpisodes, noDupKeys_set _ _ _ hwf.noDupReconciles,
                  hwf.tenantsWf, hwf.globalBalance, hwf.machinesWf, ?_⟩
          intro acc' pid' hbill
          by_cases hap : (acc', pid') = (acc, pid)
          · rcases Prod.mk.inj hap with ⟨rfl, rfl⟩
            right; left; left
            exact ⟨eid, _, assocGet_set_self _ _ _, rfl, rfl, fun hcl => EpisodeStatus.noConfusion hcl⟩
          · rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
            · left; exact htrk
            · right; left
              rcases hep with ⟨eid', ep', he', h1, h2, h3⟩ | ⟨rr', hrr', hres'⟩
              · left
                have hne : eid' ≠ eid := by
                  intro heq; subst heq; rw [he] at he'; cases he'
                exact ⟨eid', ep', by rw [assocGet_set_other _ _ _ _ hne]; exact he', h1, h2, h3⟩
              · right
                exact ⟨rr', by rw [assocGet_set_other _ _ _ _ hap]; exact hrr', hres'⟩
            · right; right; exact halm

private theorem preserve_setAccountStatus {s s' : SystemState} {acc : AccountId}
    {status : AccountState} (hwf : StateWf s)
    (h : stepSetAccountStatus s acc status = some s') : StateWf s' := by
  unfold stepSetAccountStatus at h
  split at h
  · cases h
  · rename_i hnh
    split at h
    · cases h
    · simp only [Option.some.injEq] at h
      subst h
      refine ⟨hwf.noDupTenants, hwf.noDupMachines, noDupKeys_set _ _ _ hwf.noDupAccounts,
              hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles, hwf.tenantsWf,
              hwf.globalBalance, ?_, ?_⟩
      · intro m mr hm
        have hmwf := hwf.machinesWf m mr hm
        refine ⟨hmwf.rateNonneg, hmwf.creditNonneg, hmwf.creditLtOne, hmwf.meteredLeBilled,
                hmwf.meterBound, ?_⟩
        intro hsync hacc
        by_cases heq : mr.account = acc
        · subst heq
          simp only [SystemState.accounts, assocGet_set_self, Option.getD_some] at hacc
          exact absurd hacc hnh
        · simp only [SystemState.accounts, assocGet_set_other _ _ _ _ heq] at hacc
          exact hmwf.healthyWindow hsync hacc
      · intro acc' pid' hbill
        by_cases heq : acc' = acc
        · subst heq
          right; right; left
          simp only [SystemState.accounts, assocGet_set_self, Option.getD_some]
          exact hnh
        · rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
          · left; exact htrk
          · right; left; exact hep
          · right; right
            rcases halm with ha | hi
            · left
              simp only [SystemState.accounts, assocGet_set_other _ _ _ _ heq]
              exact ha
            · right; exact hi

private theorem preserve_crashFailover {s s' : SystemState}
    {incId outage lostM : Nat} {lostP : Int}
    (hwf : StateWf s) (h : stepCrashFailover current s incId outage lostM lostP = some s') :
    StateWf s' := by
  unfold stepCrashFailover at h
  by_cases hsync : s.syncCommitEnabled = true
  · simp only [current, hsync, Bool.and_self, ite_true] at h
    split at h
    · rename_i hcond
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hcond
      rcases hcond with ⟨⟨hlm, hlp⟩, hall⟩
      simp only [Option.some.injEq] at h
      subst h
      refine ⟨hwf.noDupTenants,
              noDupKeys_map_val (addOutage outage) s.machineList hwf.noDupMachines,
              hwf.noDupAccounts, hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles,
              hwf.tenantsWf, hwf.globalBalance, ?_, ?_⟩
      · intro m mr' hget
        dsimp only [SystemState.machines] at hget
        rw [assocGet_map_val] at hget
        cases hm : assocGet s.machineList m with
        | none => simp [hm] at hget
        | some mr =>
          rw [hm] at hget
          simp only [Option.map_some, Option.some.injEq] at hget
          subst hget
          have hmwf := hwf.machinesWf m mr hm
          refine ⟨hmwf.rateNonneg, hmwf.creditNonneg, hmwf.creditLtOne,
                  by dsimp only [addOutage]; have := hmwf.meteredLeBilled; omega,
                  fun _ => hmwf.meterBound hsync, ?_⟩
          intro _ hacc
          change s.accounts mr.account = .healthy at hacc
          have ⟨ho, hr, hdiff⟩ := hmwf.healthyWindow hsync hacc
          rw [List.all_eq_true] at hall
          have hitem := hall (m, mr) (assocGet_mem hm)
          simp only [Bool.or_eq_true, bne_iff_ne, ne_eq, decide_eq_true_eq] at hitem
          have hout : mr.outageElapsedSecs + outage ≤ s.maxOutageSecs := by
            rcases hitem with hne | hle
            · exact absurd hacc hne
            · exact hle
          dsimp only [addOutage]
          have := hmwf.meteredLeBilled
          exact ⟨hout, hr, by omega⟩
      · intro acc' pid' _
        right; right; right
        exact ⟨_, rfl, rfl⟩
    · cases h
  · simp only [current, hsync, Bool.and_false, Bool.false_eq_true, ite_false, Option.some.injEq] at h
    subst h
    refine ⟨hwf.noDupTenants,
            noDupKeys_map_val (rewindAsync outage lostM lostP) s.machineList hwf.noDupMachines,
            hwf.noDupAccounts, hwf.noDupProviders, hwf.noDupEpisodes, hwf.noDupReconciles,
            hwf.tenantsWf, hwf.globalBalance, ?_, ?_⟩
    · intro m mr' hget
      dsimp only [SystemState.machines] at hget
      rw [assocGet_map_val] at hget
      cases hm : assocGet s.machineList m with
      | none => simp [hm] at hget
      | some mr =>
        rw [hm] at hget
        simp only [Option.map_some, Option.some.injEq] at hget
        subst hget
        have hmwf := hwf.machinesWf m mr hm
        refine ⟨hmwf.rateNonneg, hmwf.creditNonneg, hmwf.creditLtOne,
                by dsimp only [rewindAsync]; have := hmwf.meteredLeBilled; omega,
                fun hs => Bool.noConfusion hs,
                fun hs => Bool.noConfusion hs⟩
    · intro acc' pid' _
      right; right; right
      exact ⟨_, rfl, rfl⟩

private theorem preserve_completeSecondPass {s s' : SystemState} {acc : AccountId}
    (hwf : StateWf s) (h : stepCompleteSecondPass s acc = some s') : StateWf s' := by
  unfold stepCompleteSecondPass at h
  cases hinc : s.recoveryIncident with
  | none => simp [hinc] at h
  | some inc =>
    simp only [hinc] at h
    split at h
    · cases h
    · split at h
      · cases h
      · simp only [Option.some.injEq] at h
        subst h
        refine ⟨hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts, hwf.noDupProviders,
                hwf.noDupEpisodes, hwf.noDupReconciles, hwf.tenantsWf, hwf.globalBalance,
                hwf.machinesWf, ?_⟩
        intro acc' pid' hbill
        rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
        · left; exact htrk
        · right; left; exact hep
        · right; right
          rcases halm with ha | ⟨inc0, h0, ha0⟩
          · left; exact ha
          · right
            rw [hinc] at h0; cases h0
            exact ⟨_, rfl, ha0⟩

private theorem preserve_operatorClose {s s' : SystemState} {ep : RecoveryCloseTarget}
    {att : Attestation} (hwf : StateWf s)
    (h : stepOperatorClose current s ep att = some s') : StateWf s' := by
  unfold stepOperatorClose at h
  cases hinc : s.recoveryIncident with
  | none => simp [hinc] at h
  | some inc =>
    simp only [hinc] at h
    split at h
    · cases h
    · cases hacc : s.accounts ep.account with
      | terminated =>
        simp only [hacc] at h
        split at h
        · simp only [Option.some.injEq] at h
          subst h
          refine ⟨hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts, hwf.noDupProviders,
                  hwf.noDupEpisodes, hwf.noDupReconciles, hwf.tenantsWf, hwf.globalBalance,
                  hwf.machinesWf, ?_⟩
          intro acc' pid' hbill
          by_cases hall : allBillingCovered s = true
          · rcases allBillingCovered_sound hwf hall hbill with htrk | hep | ha
            · left; exact htrk
            · right; left; exact hep
            · right; right; left; exact ha
          · rcases hwf.noZombieBilling acc' pid' hbill with htrk | hep | halm
            · left; exact htrk
            · right; left; exact hep
            · right; right
              rcases halm with ha | ⟨inc0, h0, ha0⟩
              · left; exact ha
              · right
                rw [hinc] at h0; cases h0
                exact ⟨_, rfl, by simp [hall, ha0]⟩
        · cases h
      | authHalted =>
        simp [hacc, current] at h
      | healthy =>
        simp only [hacc] at h
        split at h
        · rename_i hcond
          simp only [Bool.and_eq_true] at hcond
          simp only [Option.some.injEq] at h
          subst h
          refine ⟨hwf.noDupTenants, hwf.noDupMachines, hwf.noDupAccounts, hwf.noDupProviders,
                  hwf.noDupEpisodes, hwf.noDupReconciles, hwf.tenantsWf, hwf.globalBalance,
                  hwf.machinesWf, ?_⟩
          intro acc' pid' hbill
          rcases allBillingCovered_sound hwf hcond.2 hbill with htrk | hep | ha
          · left; exact htrk
          · right; left; exact hep
          · right; right; left; exact ha
        · cases h
      | unreachable =>
        simp [hacc] at h

private theorem step_preserves_wf {s s' : SystemState} {ev : Event}
    (hwf : StateWf s) (hstep : Step current s ev s') : StateWf s' := by
  cases ev with
  | enrolTenant tid => exact preserve_enrol hwf hstep
  | deposit tid amount => exact preserve_deposit hwf hstep
  | attributeDeposit src dst amount => exact preserve_attribute hwf hstep
  | takeSnapshot tid => exact preserve_snapshot hwf hstep
  | openCommitment tid m amount => exact preserve_open hwf hstep
  | releaseCommitment tid m => exact preserve_release hwf hstep
  | provisionMachine tid m acc pid rate initCredit => exact preserve_provision hwf hstep
  | ambiguousProviderCreate acc pid => exact preserve_ambiguousCreate hwf hstep
  | providerTick m dt => exact preserve_providerTick hwf hstep
  | meterMachine m dt => exact preserve_meter hwf hstep
  | resetMeterPeriod m => exact preserve_resetPeriod hwf hstep
  | exhaustRunway m eid => exact preserve_exhaust hwf hstep
  | episodeTransition eid newStatus => exact preserve_episode hwf hstep
  | providerStop acc pid => exact preserve_providerStop hwf hstep
  | resolveReconciliation acc pid eid => exact preserve_resolveRec hwf hstep
  | setAccountStatus acc status => exact preserve_setAccountStatus hwf hstep
  | crashAndFailover incId outage lostM lostP => exact preserve_crashFailover hwf hstep
  | completeSecondPass acc => exact preserve_completeSecondPass hwf hstep
  | operatorClose ep att => exact preserve_operatorClose hwf hstep

/-- Every state reachable under `current` satisfies the unified solvency invariant. -/
theorem reach_wf {s : SystemState} (hr : Reach current s) : StateWf s := by
  induction hr with
  | init maxOutage reconcileWindow syncCommit =>
    exact stateWf_init maxOutage reconcileWindow syncCommit
  | step _ hstep ih =>
    exact step_preserves_wf ih hstep

/-! ## Core solvency, tracking, exposure, and recovery theorems -/

/-- `LDG-9` and `LDG-31`: across every reachable multi-tenant state, every tenant commitment is
nonnegative, every tenant available balance equals its ledger sum minus reserved commitments, and
total deposits minus total posted debits equals the sum of all tenant balances. -/
@[req "LDG-9"]
theorem multi_tenant_ledger_conservation {s : SystemState} (hr : Reach current s) :
    (∀ tid t, s.tenants tid = some t →
      (∀ m c, t.commitments m = some c → 0 ≤ c.reserved) ∧
      t.available = t.ledgerSum - sumReserved t.commitmentList) ∧
    s.totalDeposits - s.totalPostedDebits = sumAllTenantBalances s := by
  have hwf := reach_wf hr
  refine ⟨?_, hwf.globalBalance⟩
  intro tid t ht
  have htwf := hwf.tenantsWf tid t ht
  exact ⟨htwf.reservedNonneg, htwf.availableEq⟩

/-- `LDG-31` companion: every reachable tenant commitment remains nonnegative and every tenant
retains a nonnegative available floor under clamped metering and serialized opens. -/
@[req "LDG-31"]
theorem multi_tenant_clamping_and_solvency_floor {s : SystemState} (hr : Reach current s) :
    ∀ tid t, s.tenants tid = some t →
      (∀ m c, t.commitments m = some c → 0 ≤ c.reserved) ∧ 0 ≤ t.available := by
  have hwf := reach_wf hr
  intro tid t ht
  have htwf := hwf.tenantsWf tid t ht
  exact ⟨htwf.reservedNonneg, htwf.availableNonneg⟩

/-- `OPS-48` and `STO-56`: no provider resource can bill silently in any reachable state; every
billing resource is tracked with active runway, carries an open episode or unresolved
reconciliation record, or belongs to a halted account / active recovery incident alarm. -/
@[req "OPS-48"]
theorem no_silent_zombie_billing {s : SystemState} (hr : Reach current s)
    (hLive : s.providerWorld (acc, pid) = .billing) :
    TrackedWithActiveRunway s acc pid ∨ HasOpenEpisodeOrReconciliation s acc pid ∨
    AccountHaltedOrIncidentAlarmActive s acc :=
  (reach_wf hr).noZombieBilling acc pid hLive

/-- `STO-56` companion: once a recovery incident alarm is cleared on a healthy account, every
billing resource on that account must be tracked with active runway or hold an open episode or
reconciliation record. -/
@[req "STO-56"]
theorem no_silent_zombie_billing_after_recovery_close {s : SystemState} (hr : Reach current s)
    (hLive : s.providerWorld (acc, pid) = .billing)
    (hHealthy : s.accounts acc = .healthy)
    (hNoAlarm : ∀ inc, s.recoveryIncident = some inc → inc.alarmActive = false) :
    TrackedWithActiveRunway s acc pid ∨ HasOpenEpisodeOrReconciliation s acc pid := by
  rcases no_silent_zombie_billing hr hLive with htrk | hep | halm
  · exact Or.inl htrk
  · exact Or.inr hep
  · rcases halm with hnh | ⟨inc, hinc, hal⟩
    · exact absurd hHealthy hnh
    · have := hNoAlarm inc hinc
      rw [hal] at this
      cases this

/-- `LDG-35`: under synchronous standby commits and a healthy provider account, unbilled provider
cost on any tracked machine is bounded by `providerRate * (maxOutageSecs + reconcileWindowSecs) + 1`,
where the `+ 1` satoshi bound comes from `Provisiond.Meter` rounding-credit conservation. -/
@[req "LDG-35"]
theorem bounded_operator_exposure_under_crash_failover {s : SystemState}
    (hr : Reach current s) (hSync : SyncCommitPolicy s)
    (hm : s.machines m = some mr) (hHealthy : s.accounts mr.account = .healthy) :
    unbilledProviderCost s m ≤
      mr.providerRate * ((s.maxOutageSecs + s.reconcileWindowSecs : Nat) : Rat) + 1 := by
  have hmwf := (reach_wf hr).machinesWf m mr hm
  have ⟨ho, hrec, hdiff⟩ := hmwf.healthyWindow hSync hHealthy
  have hmb := hmwf.meterBound hSync
  have hgap : mr.providerBilledSecs - mr.meteredSecs ≤ s.maxOutageSecs + s.reconcileWindowSecs := by
    omega
  have hgapRat : ((mr.providerBilledSecs - mr.meteredSecs : Nat) : Rat) ≤
      ((s.maxOutageSecs + s.reconcileWindowSecs : Nat) : Rat) :=
    rat_natCast_mono hgap
  have hmul : mr.providerRate * ((mr.providerBilledSecs - mr.meteredSecs : Nat) : Rat) ≤
      mr.providerRate * ((s.maxOutageSecs + s.reconcileWindowSecs : Nat) : Rat) :=
    rat_mul_le_mul_of_nonneg_left hmwf.rateNonneg hgapRat
  have hsub := rat_sub_natCast hmwf.meteredLeBilled
  have hc0 := hmwf.creditNonneg
  unfold unbilledProviderCost
  rw [hm]
  dsimp only
  have hdecomp : mr.providerRate * (mr.providerBilledSecs : Rat) - (mr.postedTotal : Rat) =
      mr.providerRate * ((mr.providerBilledSecs - mr.meteredSecs : Nat) : Rat) +
      (mr.providerRate * (mr.meteredSecs : Rat) - (mr.postedTotal : Rat)) := by
    rw [hsub]; grind
  rw [hdecomp]
  grind

/-- `STO-7` companion: under synchronous standby commits, a crash/failover step never rewinds
acknowledged meter postings (`meteredSecs` and `postedTotal` are preserved). -/
@[req "STO-7"]
theorem sync_failover_preserves_metered_commits {s s' : SystemState}
    (hSync : SyncCommitPolicy s)
    (hStep : Step current s (.crashAndFailover incId outage lostM lostP) s')
    (hm : s.machines m = some mr) :
    ∃ mr', s'.machines m = some mr' ∧
      mr'.meteredSecs = mr.meteredSecs ∧ mr'.postedTotal = mr.postedTotal := by
  unfold SyncCommitPolicy at hSync
  unfold Step step? stepCrashFailover at hStep
  simp only [current, hSync, Bool.and_self, ite_true] at hStep
  split at hStep
  · simp only [Option.some.injEq] at hStep
    subst hStep
    refine ⟨addOutage outage mr, ?_, rfl, rfl⟩
    dsimp only [SystemState.machines] at hm ⊢
    rw [assocGet_map_val (addOutage outage) s.machineList m, hm]
    rfl
  · cases hStep

/-- `STO-56`: closing recovery on a `terminated` account requires a valid, non-empty incident-keyed
attestation, and closing recovery on an `authHalted` account never dispatches to the provider. -/
@[req "STO-56"]
theorem recovery_close_requires_valid_attestation
    (hStep : Step current s (.operatorClose ep att) s') :
    (s.accounts ep.account = .terminated → att.valid = true ∧ att.nonEmpty = true) ∧
    (s.accounts ep.account = .authHalted → ¬DispatchedToProvider s' ep.account) := by
  unfold Step step? stepOperatorClose at hStep
  cases hinc : s.recoveryIncident with
  | none => simp [hinc] at hStep
  | some inc =>
    simp only [hinc] at hStep
    split at hStep
    · cases hStep
    · constructor
      · intro hterm
        simp only [hterm, current, Bool.not_true, Bool.false_or] at hStep
        split at hStep
        · rename_i hatt
          simp only [Bool.and_eq_true] at hatt
          exact ⟨hatt.1.1.1.1, hatt.1.1.1.2⟩
        · cases hStep
      · intro hauth
        simp [hauth, current] at hStep

/-- `PRV-41` companion: an `authHalted` account never receives a provider dispatch on any
`current`-guarded recovery-close or second-pass step. -/
@[req "PRV-41"]
theorem auth_halted_refuses_recovery_dispatch
    (hAuth : s.accounts acc = .authHalted) :
    (∀ ep att s', ep.account = acc → Step current s (.operatorClose ep att) s' →
      ¬DispatchedToProvider s' acc) ∧
    (∀ s', ¬Step current s (.completeSecondPass acc) s') := by
  constructor
  · intro ep att s' heq hStep
    subst heq
    exact (recovery_close_requires_valid_attestation hStep).2 hAuth
  · intro s' hStep
    unfold Step step? stepCompleteSecondPass at hStep
    cases hinc : s.recoveryIncident with
    | none => simp [hinc] at hStep
    | some inc => simp [hinc, hAuth] at hStep

/-- Run a finite trace and evaluate a decidable predicate on the resulting state. -/
def runSatisfies (g : Guards) (s0 : SystemState) (evs : List Event)
    (p : SystemState → Bool) : Bool :=
  match run? g s0 evs with
  | none => false
  | some s => p s

theorem runSatisfies_sound {g : Guards} {s0 : SystemState} {evs : List Event}
    {p : SystemState → Bool} (hr0 : Reach g s0)
    (hok : runSatisfies g s0 evs p = true) :
    ∃ s, run? g s0 evs = some s ∧ Reach g s ∧ p s = true := by
  unfold runSatisfies at hok
  cases hrun : run? g s0 evs with
  | none => simp [hrun] at hok
  | some s =>
    rw [hrun] at hok
    exact ⟨s, rfl, reach_of_run? hr0 hrun, hok⟩

/-- Run a prefix trace, verify `ev` is refused under `current`, and verify `ev` succeeds under
`gStep` satisfying `p`. -/
def stepRefusedThenAdmitted (gPre gStep : Guards) (s0 : SystemState)
    (pre : List Event) (ev : Event)
    (p : SystemState → SystemState → Bool) : Bool :=
  match run? gPre s0 pre with
  | none => false
  | some s =>
    match step? current s ev, step? gStep s ev with
    | none, some s' => p s s'
    | _, _ => false

theorem stepRefusedThenAdmitted_sound {gPre gStep : Guards} {s0 : SystemState}
    {pre : List Event} {ev : Event} {p : SystemState → SystemState → Bool}
    (hok : stepRefusedThenAdmitted gPre gStep s0 pre ev p = true) :
    ∃ s s', run? gPre s0 pre = some s ∧
      step? current s ev = none ∧ Step gStep s ev s' ∧ p s s' = true := by
  unfold stepRefusedThenAdmitted at hok
  cases hpre : run? gPre s0 pre with
  | none => simp [hpre] at hok
  | some s =>
    rw [hpre] at hok
    dsimp only at hok
    cases hcur : step? current s ev with
    | some _ => simp [hcur] at hok
    | none =>
      cases hst : step? gStep s ev with
      | none => simp [hcur, hst] at hok
      | some s' =>
        simp only [hcur, hst] at hok
        exact ⟨s, s', rfl, hcur, hst, hok⟩

end Provisiond.Solvency
