import Provisiond.Cleanup
import Provisiond.PilotStop
/-! Startup convergence (`OPS-15`, `ADR-0057`): after a start, a create waits until an `OPS-32` pass
begun by this process completes on its provider account.

Each provider account has its `Provisiond.Cleanup` world, which a pass sweeps, and its
`Provisiond.PilotStop` world, which holds its creates and the claim's own refusals.
`Account.passComplete` is the process's memory of a complete pass. `Event.start` clears it on every
account: `OPS-15` says "every start begins with every account waiting". The guard is
`Guards.createsWaitForPass`; without it a claim reads `PilotStop` alone. Theorems that need it take
it as a hypothesis, and `Provisiond.Witnesses` holds the pair.

Assumed, not proved: every `Event.pass` is a pass this process began, so an earlier engine's pass
never appears as an event. No theorem here covers the pacing of passes, or `OPS-43`'s whole claim
sequence: a claim is `PilotStop`'s, which models its refusals only in part.

One engine. What the model omits: a second or superseded engine, whose claim `OPS-50` refuses
(`Provisiond.Claim.superseded_never_commits`); `OPS-15`'s pass over `running` rows and the recovery
steps (`Provisiond.Restore`); every operation that is not a create, none of which waits; `PRV-41`'s
authentication stop, under which no pass begins; a create admitted while its account waits, which waits too, since `claimable` reads
the account and not the create; `API-58`'s and `API-63`'s settlement of a waiting create; and the startup summary,
which writes nothing. -/

namespace Provisiond.Startup

open Reconcile (ProviderAccount)

/-- `createsWaitForPass`: `OPS-15`, 2026-12-20 (`ADR-0057`), "the engine MUST NOT claim a create
naming that account". `false` is the claim as it stood until then. -/
structure Guards where
  createsWaitForPass : Bool
  deriving DecidableEq, Repr

/-- The rule as it stands. One field per line: `ci.yml`'s control flips it. -/
@[req "OPS-15"]
def current : Guards := {
    createsWaitForPass := true }

/-- The rules of the modules this one composes. -/
structure Rules where
  cleanup   : Cleanup.Guards
  reconcile : Reconcile.Params
  stop      : PilotStop.Guards
  pilot     : PayFirstPilot.Guards

structure Account where
  cleanup      : Cleanup.World
  orders       : PilotStop.World
  /-- A pass begun by this process has completed. Process memory, not a column. -/
  passComplete : Bool
  deriving DecidableEq, Repr

abbrev World := ProviderAccount → Account

inductive Event
  | start
  /-- One `OPS-32` pass on account `a`, as `Cleanup.Event.pass` takes it. -/
  | pass (a : ProviderAccount) (complete : Bool) (seen : List Cleanup.Resource) (listed : Bool)
      (answer : Reconcile.Answer)
  /-- The claim of the create at position `i` on account `a`. -/
  | claim (a : ProviderAccount) (i : Nat)
  deriving DecidableEq, Repr

/-- The claim may select a create on this account. -/
@[req "OPS-6"]
def claimable (g : Guards) (x : Account) : Bool := !g.createsWaitForPass || x.passComplete

@[req "OPS-15"]
def step (g : Guards) (r : Rules) (w : World) : Event → World
  | .start => fun b => { w b with passComplete := false }
  | .pass a complete seen listed answer => fun b =>
    if b = a then
      { w b with cleanup := Cleanup.step r.cleanup r.reconcile (w b).cleanup
                   (.pass complete seen listed answer),
                 passComplete := (w b).passComplete || complete }
    else w b
  | .claim a i => fun b =>
    if b = a ∧ claimable g (w b) = true then
      { w b with orders := PilotStop.step r.stop r.pilot (w b).orders (.claim i) }
    else w b

def run (g : Guards) (r : Rules) (w : World) (evs : List Event) : World :=
  evs.foldl (step g r) w

/-- The event is a complete pass on `a`. -/
def completes (a : ProviderAccount) : Event → Bool
  | .pass b complete _ _ _ => decide (b = a) && complete
  | _ => false

/-- The event is on account `a`. -/
def onAccount (a : ProviderAccount) : Event → Bool
  | .start => false
  | .pass b _ _ _ _ => decide (b = a)
  | .claim b _ => decide (b = a)

/-- A waiting account's creates are untouched, and it keeps waiting, through every sequence of
events with no complete pass on it. -/
theorem waits_until_complete (g : Guards) (hg : g.createsWaitForPass = true) (r : Rules)
    (a : ProviderAccount) (evs : List Event) (w : World) (hw : (w a).passComplete = false)
    (hev : ∀ e ∈ evs, completes a e = false) :
    (run g r w evs a).orders = (w a).orders ∧ (run g r w evs a).passComplete = false := by
  induction evs generalizing w with
  | nil => exact ⟨rfl, hw⟩
  | cons e rest ih =>
    have hstep : (step g r w e a).orders = (w a).orders ∧
        (step g r w e a).passComplete = false := by
      have he := hev e List.mem_cons_self
      cases e with
      | start => exact ⟨rfl, rfl⟩
      | pass b complete seen listed answer =>
        by_cases h : a = b
        · subst h
          simp only [completes, decide_true, Bool.true_and] at he
          simp [step, hw, he]
        · simp [step, h, hw]
      | claim b i => simp [step, claimable, hg, hw]
    have := ih (step g r w e) hstep.2 fun e he => hev e (List.mem_cons_of_mem _ he)
    exact ⟨this.1.trans hstep.1, this.2⟩

/-- `OPS-15`: "Until an `OPS-32` pass that this process began has completed on an account, the
engine MUST NOT claim a create naming that account". From a start, whatever happens short of a
complete pass on `a`, no create on `a` is claimable and no claim moves one. When a pass on `a` then
completes, every listed key that the store binds to the operation its tag names is queued for
deletion where that operation has settled and produced no machine still provisioning
(`Cleanup.complete_pass_enqueues_every_owned_survivor`). `Cleanup.settledOrVanished` also admits a
vanished row, but a key bound by `Cleanup.storedOwner` has its row, so only a settled one arises. The
hypothesis `hg` is needed: without it a create is claimed while such a key is unqueued, which
`create_claimed_before_the_pass` shows. -/
@[req "OPS-15"]
theorem startup_converges_owned_state (g : Guards) (hg : g.createsWaitForPass = true) (r : Rules)
    (w : World) (a : ProviderAccount) (evs : List Event)
    (hev : ∀ e ∈ evs, completes a e = false) :
    let before := run g r w (.start :: evs)
    claimable g (before a) = false ∧
    (before a).orders = (w a).orders ∧
    (∀ i, (step g r before (.claim a i) a).orders = (w a).orders) ∧
    ∀ (seen : List Cleanup.Resource) (listed : Bool) (answer : Reconcile.Answer)
      (k : Cleanup.Key) (o : Cleanup.OperationId), k.tag = some o →
      .key k ∈ (before a).cleanup.provider →
      Cleanup.storedOwner (before a).cleanup.store o k = true →
      Cleanup.settledOrVanished (before a).cleanup.store o = true →
      Cleanup.producedProvisioning (before a).cleanup.store o = false →
      .key k ∈ (step g r before (.pass a true seen listed answer) a).cleanup.queued := by
  intro before
  have hwait := waits_until_complete g hg r a evs (step g r w .start) rfl hev
  have horders : (before a).orders = (w a).orders := hwait.1
  have hpass : (before a).passComplete = false := hwait.2
  refine ⟨by simp [claimable, hg, hpass], horders, ?_, ?_⟩
  · intro i
    simp [step, claimable, hg, hpass, horders]
  · intro seen listed answer k o ht hp howner hset hprov
    simpa [step] using Cleanup.complete_pass_enqueues_every_owned_survivor r.cleanup r.reconcile
      (before a).cleanup seen listed answer k o ht hp howner hset hprov

/-- `OPS-15`: "A pass that fails or yields to `rate_limited` ends nothing". An interrupted pass on a
waiting account proves nothing about it (`Cleanup.incomplete_pass_proves_nothing`) and a claim
after it still moves no create. The hypotheses `hc` and `h1` are that theorem's. -/
@[req "OPS-15"]
theorem incomplete_pass_ends_no_wait (g : Guards) (hg : g.createsWaitForPass = true) (r : Rules)
    (hc : r.cleanup.completePassDeletes = true) (h1 : r.reconcile.completePassOnly = true)
    (w : World) (a : ProviderAccount) (hw : (w a).passComplete = false)
    (seen : List Cleanup.Resource) (listed : Bool) (answer : Reconcile.Answer) (i : Nat) :
    let after := step g r w (.pass a false seen listed answer)
    (after a).cleanup.knowledge.knowledge = (w a).cleanup.knowledge.knowledge ∧
      (after a).cleanup.queued = [] ∧ (after a).cleanup.provider = (w a).cleanup.provider ∧
      (step g r after (.claim a i) a).orders = (w a).orders := by
  have h := Cleanup.incomplete_pass_proves_nothing r.cleanup hc r.reconcile h1 (w a).cleanup
    seen listed answer []
  refine ⟨?_, ?_, ?_, ?_⟩
  · simpa [step] using h.1
  · simpa [step, Cleanup.run] using h.2.2.1
  · simpa [step, Cleanup.run] using h.2.2.2.1
  · simp [step, claimable, hg, hw]

/-- `OPS-15`: "Creates naming that account, and nothing else". Whatever passes and claims run on
account `a`, complete or not, account `b` is unchanged. The hypothesis `hb` assumes that `b`'s own
pass has completed; its claim is then `PilotStop`'s, whether or not `a` still waits. -/
@[req "OPS-15"]
theorem one_account_wait_leaves_others_claimable (g : Guards) (r : Rules) (w : World)
    (a b : ProviderAccount) (hab : a ≠ b) (evs : List Event)
    (hev : ∀ e ∈ evs, onAccount a e = true) (hb : (w b).passComplete = true) (i : Nat) :
    run g r w evs b = w b ∧
      (step g r (run g r w evs) (.claim b i) b).orders =
        PilotStop.step r.stop r.pilot (w b).orders (.claim i) := by
  have hsame : run g r w evs b = w b := by
    clear hb
    induction evs generalizing w with
    | nil => rfl
    | cons e rest ih =>
      have hstep : step g r w e b = w b := by
        have he := hev e List.mem_cons_self
        cases e with
        | start => simp [onAccount] at he
        | pass c complete seen listed answer =>
          have hc : c = a := by simpa [onAccount] using he
          simp [step, hc, Ne.symm hab]
        | claim c j =>
          have hc : c = a := by simpa [onAccount] using he
          simp [step, hc, Ne.symm hab]
      exact (ih (step g r w e) fun e he => hev e (List.mem_cons_of_mem _ he)).trans hstep
  exact ⟨hsame, by simp [step, claimable, hsame, hb]⟩

/-- `OPS-15`: "A completed pass clears the startup wait and no other condition". Whatever the guard
and the state, a claim either moves nothing or is `PilotStop`'s own claim, so the wait admits no
create that claim refuses. -/
@[req "OPS-15"]
theorem wait_only_adds_to_the_claim (g : Guards) (r : Rules) (w : World) (a : ProviderAccount)
    (i : Nat) :
    (step g r w (.claim a i) a).orders = (w a).orders ∨
      (step g r w (.claim a i) a).orders =
        PilotStop.step r.stop r.pilot (w a).orders (.claim i) := by
  by_cases h : claimable g (w a) = true
  · exact Or.inr (by simp [step, h])
  · exact Or.inl (by simp [step, h])

end Provisiond.Startup
