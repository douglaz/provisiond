import Provisiond.PayFirstPilot
/-! The pilot's stop lever and the loss of its opt-in (`OVR-20`, `DOM-16`, `OPS-43`, `ADR-0054`).

Two switches and what each still lets through.

* The stop. `OVR-20` has the operator restart "with the provider account's `allow_orders` false",
  and `DOM-16` says "the descriptor (`PRV-44`) of an account whose flag is false does not declare
  that capability". `claim` is `OPS-43`'s step 3, which gates "using the descriptor the worker runs
  with". A queued create is refused there. A claimed one is past that step.
* The opt-in. `OVR-20` says "An invoice decided while `internal_pilot` is off MUST be recorded as
  refused". `capAtDispatch` reads the opt-in when the invoice is decided, and the decision itself
  is `Provisiond.PayFirstPilot.payable`.

`World` holds the two settings, the per-invoice cap and the creates. No event turns a setting back
on: `OVR-20` says "the pilot resumes only after the condition holds again and is recorded", which
is a new go-ahead and outside these events. A claimed create keeps going across the stop, as the
worst case `OVR-20` describes; `OPS-15`'s startup pass, which takes it out of the worker's hands
on a restart, is `Provisiond.Restore`'s and is not applied here. Each create has one invoice
decision (`PRV-51` step 6), and the order, the invoice request and the payer are outside the
module: `Provisiond.PayFirst` has the first two and `Provisiond.PayFirstPilot` the authorizations.

`suspended_authorization_never_submits` is stated over `Provisiond.PayFirstPilot`'s own events. -/

namespace Provisiond.PilotStop

/-- See `Provisiond.Witnesses` for the guard witnesses.

* `claimGatesOnDescriptor` (`OPS-43` step 3, `DOM-16`): the claim repeats the capability gate on
  the descriptor the worker runs with. Without it only admission tested the flag.
* `refuseWhileOptInOff` (`OVR-20`, 2026-12-18): the cap at dispatch is the opt-in's, read when the
  invoice is decided. Without it the cap the create was admitted under is carried forward. -/
structure Guards where
  claimGatesOnDescriptor : Bool
  refuseWhileOptInOff : Bool
  deriving DecidableEq, Repr

/-- The rules as they stand. One field per line: `ci.yml`'s controls flip one each. -/
@[req "OVR-20"]
def current : Guards := {
    claimGatesOnDescriptor := true,
    refuseWhileOptInOff := true }

/-- Where one create stands. `payable` carries the decoded invoice amount in millisatoshis. -/
inductive Phase
  | queued
  | claimed
  | refusedAtClaim
  | payable (msat : Nat)
  | refused
  deriving DecidableEq, Repr

/-- A create with the price it was admitted at and the terms its claim retained. The cap at
dispatch inside `terms` is not read: `capAtDispatch` supplies it at the decision. -/
structure Create where
  admission : PayFirstPilot.Price
  terms : PayFirstPilot.Terms
  phase : Phase
  deriving DecidableEq, Repr

/-- One provider account: `allow_orders`, `internal_pilot`, `max_invoice_sats` and its creates. -/
structure World where
  allowOrders : Bool
  internalPilot : Bool
  maxInvoiceSats : Nat
  creates : List Create
  deriving DecidableEq, Repr

/-- `DOM-16`: "the descriptor (`PRV-44`) of an account whose flag is false does not declare that
capability". -/
@[req "DOM-16"]
def declaresOrdering (w : World) : Bool := w.allowOrders

/-- `OPS-43`'s step 3 on one create. A queued create is claimed only where the descriptor declares
the ordering capability, and is otherwise refused before any provider request. -/
@[req "OPS-43"]
def claim (g : Guards) (w : World) (c : Create) : Create :=
  match c.phase with
  | .queued =>
    { c with phase :=
        if !g.claimGatesOnDescriptor || declaresOrdering w then .claimed else .refusedAtClaim }
  | _ => c

/-- The cap at dispatch. With the opt-in off there is none, which `PRV-51` refuses as "a missing
required basis or cap". -/
@[req "OVR-20"]
def capAtDispatch (g : Guards) (w : World) (c : Create) : Nat :=
  if w.internalPilot then w.maxInvoiceSats
  else if g.refuseWhileOptInOff then 0 else c.terms.capAtAdmission

/-- The terms the decision reads: the retained ones under the cap at dispatch. -/
def dispatchTerms (g : Guards) (w : World) (c : Create) : PayFirstPilot.Terms :=
  { c.terms with capAtDispatch := capAtDispatch g w c }

/-- The one invoice decision of a claimed create, by `Provisiond.PayFirstPilot.payable` under the
cap at dispatch. -/
@[req "OVR-20"]
def decideInvoice (g : Guards) (pg : PayFirstPilot.Guards) (w : World) (c : Create)
    (decodedMsat : Nat) : Create :=
  match c.phase with
  | .claimed =>
    { c with phase :=
        if PayFirstPilot.payable pg c.admission (dispatchTerms g w c) (some decodedMsat)
        then .payable decodedMsat else .refused }
  | _ => c

/-- Apply `f` to the create at one position. -/
def update (f : Create → Create) : Nat → List Create → List Create
  | _, [] => []
  | 0, c :: cs => f c :: cs
  | i + 1, c :: cs => c :: update f i cs

inductive Event
  /-- A create is admitted and queued. -/
  | admit (admission : PayFirstPilot.Price) (terms : PayFirstPilot.Terms)
  | claim (i : Nat)
  | decide (i decodedMsat : Nat)
  /-- The restart with `allow_orders` false. -/
  | stop
  /-- `internal_pilot` is turned off. -/
  | disable
  deriving DecidableEq, Repr

@[req "OVR-20"]
def step (g : Guards) (pg : PayFirstPilot.Guards) (w : World) : Event → World
  | .admit admission terms => { w with creates := w.creates ++ [⟨admission, terms, .queued⟩] }
  | .claim i => { w with creates := update (claim g w) i w.creates }
  | .decide i decodedMsat =>
    { w with creates := update (fun c => decideInvoice g pg w c decodedMsat) i w.creates }
  | .stop => { w with allowOrders := false }
  | .disable => { w with internalPilot := false }

@[req "OVR-20"]
def run (g : Guards) (pg : PayFirstPilot.Guards) (w : World) (events : List Event) : World :=
  events.foldl (step g pg) w

/-- What one create's payable invoice comes to, in millisatoshis. -/
def Create.payableMsat (c : Create) : Nat :=
  match c.phase with
  | .payable msat => msat
  | _ => 0

/-- What a claimed create can still make payable: the cap it was admitted under. -/
def Create.exposureMsat (c : Create) : Nat :=
  match c.phase with
  | .claimed => PayFirstPilot.exactMsat c.terms.capAtAdmission
  | _ => 0

/-- The payable invoices of an account, in millisatoshis. -/
@[req "OVR-20"]
def payableMsat (cs : List Create) : Nat := (cs.map Create.payableMsat).sum

/-- The residual exposure of an account: one admission cap for each create already claimed. -/
@[req "OVR-20"]
def exposureMsat (cs : List Create) : Nat := (cs.map Create.exposureMsat).sum

theorem sum_update_le (weight : Create → Nat) (f : Create → Create)
    (h : ∀ c, weight (f c) ≤ weight c) (i : Nat) (cs : List Create) :
    ((update f i cs).map weight).sum ≤ (cs.map weight).sum := by
  induction cs generalizing i with
  | nil => simp [update]
  | cons c cs ih =>
    cases i with
    | zero => simpa [update] using h c
    | succ i => simpa [update] using ih i

theorem sum_update_eq (weight : Create → Nat) (f : Create → Create)
    (h : ∀ c, weight (f c) = weight c) (i : Nat) (cs : List Create) :
    ((update f i cs).map weight).sum = (cs.map weight).sum := by
  induction cs generalizing i with
  | nil => simp [update]
  | cons c cs ih =>
    cases i with
    | zero => simp [update, h c]
    | succ i => simp [update, ih i]

/-- A payable decision is within the cap the create was admitted under, whatever the cap at
dispatch. -/
theorem decide_within_admission_cap (g : Guards) (pg : PayFirstPilot.Guards)
    (hc : pg.leastCap = true) (w : World) (c : Create) (decodedMsat : Nat) :
    (decideInvoice g pg w c decodedMsat).payableMsat + (decideInvoice g pg w c decodedMsat).exposureMsat ≤
      c.payableMsat + c.exposureMsat := by
  cases hphase : c.phase <;> simp only [decideInvoice, hphase, Nat.le_refl]
  cases hpay : PayFirstPilot.payable pg c.admission (dispatchTerms g w c) (some decodedMsat)
  · simp [Create.payableMsat, Create.exposureMsat]
  · have hlimit := PayFirstPilot.lower_cap_governs pg hc c.admission (dispatchTerms g w c)
    simp only [PayFirstPilot.payable, Bool.and_eq_true, decide_eq_true_eq] at hpay
    have hle := hpay.2
    have hcap : (dispatchTerms g w c).capAtAdmission = c.terms.capAtAdmission := rfl
    simp only [PayFirstPilot.exactMsat] at hlimit
    simp only [Create.payableMsat, Create.exposureMsat, hphase, PayFirstPilot.exactMsat, if_true]
    omega

/-- `OVR-20`: "a create still queued and unclaimed is refused at its claim". With `allow_orders`
false the claim refuses the queued create, and nothing decides an invoice for it afterwards. -/
@[req "OPS-43"]
theorem queued_create_refused_at_claim (g : Guards) (hg : g.claimGatesOnDescriptor = true)
    (pg : PayFirstPilot.Guards) (w : World) (hw : w.allowOrders = false) (c : Create)
    (hc : c.phase = .queued) :
    (claim g w c).phase = .refusedAtClaim ∧
      ∀ w' decodedMsat, decideInvoice g pg w' (claim g w c) decodedMsat = claim g w c := by
  simp [claim, decideInvoice, declaresOrdering, hc, hg, hw]

/-- `OVR-20`: "A create already claimed is not stopped by either step and can still send its
order, before or after the restart". The stop changes nothing for a claimed create: the claim has
nothing left to refuse, and its invoice is decided as it would have been. This is the residue the
stop leaves. -/
@[req "OVR-20"]
theorem claimed_create_can_still_order (g : Guards) (pg : PayFirstPilot.Guards) (w : World)
    (c : Create) (hc : c.phase = .claimed) (decodedMsat : Nat) :
    claim g (step g pg w .stop) c = c ∧
      decideInvoice g pg (step g pg w .stop) c decodedMsat =
        decideInvoice g pg w c decodedMsat := by
  simp [claim, decideInvoice, step, dispatchTerms, capAtDispatch, hc]

theorem step_keeps_opt_in_off (g : Guards) (pg : PayFirstPilot.Guards) (w : World) (e : Event)
    (h : w.internalPilot = false) : (step g pg w e).internalPilot = false := by
  cases e <;> simp [step, h]

theorem step_keeps_orders_off (g : Guards) (pg : PayFirstPilot.Guards) (w : World) (e : Event)
    (h : w.allowOrders = false) : (step g pg w e).allowOrders = false := by
  cases e <;> simp [step, h]

/-- `OVR-20`: "An invoice decided while `internal_pilot` is off MUST be recorded as refused". -/
@[req "OVR-20"]
theorem claimed_invoice_refused_while_opted_out (g : Guards) (hg : g.refuseWhileOptInOff = true)
    (pg : PayFirstPilot.Guards) (w : World) (hw : w.internalPilot = false) (c : Create)
    (hc : c.phase = .claimed) (decodedMsat : Nat) :
    (decideInvoice g pg w c decodedMsat).phase = .refused := by
  have hpay := PayFirstPilot.missing_cap_refuses_invoice pg c.admission
    (dispatchTerms g w c) (some decodedMsat)
    (Or.inr (by simp [dispatchTerms, capAtDispatch, hg, hw]))
  simp [decideInvoice, hc, hpay]

/-- `OVR-20`: "An invoice decided while `internal_pilot` is off MUST be recorded as refused".
Once the opt-in is off, no sequence of admissions, claims and decisions adds to the account's
payable invoices. -/
@[req "OVR-20"]
theorem no_new_payable_after_profile_loss (g : Guards) (hg : g.refuseWhileOptInOff = true)
    (pg : PayFirstPilot.Guards) (events : List Event) (w : World)
    (hw : w.internalPilot = false) :
    payableMsat (run g pg w events).creates = payableMsat w.creates := by
  induction events generalizing w with
  | nil => rfl
  | cons e rest ih =>
    have hstep : payableMsat (step g pg w e).creates = payableMsat w.creates := by
      cases e with
      | admit admission terms => simp [step, payableMsat, Create.payableMsat]
      | claim i =>
        apply sum_update_eq
        intro c
        cases hphase : c.phase <;> simp only [claim, hphase, Create.payableMsat]
        by_cases hcond : (!g.claimGatesOnDescriptor || declaresOrdering w) = true <;> simp [hcond]
      | decide i decodedMsat =>
        apply sum_update_eq
        intro c
        have hrefused := PayFirstPilot.missing_cap_refuses_invoice pg c.admission
          (dispatchTerms g w c) (some decodedMsat)
          (Or.inr (by simp [dispatchTerms, capAtDispatch, hg, hw]))
        cases hphase : c.phase <;>
          simp [decideInvoice, hphase, hrefused, Create.payableMsat]
      | stop => rfl
      | disable => rfl
    exact (ih (step g pg w e) (step_keeps_opt_in_off g pg w e hw)).trans hstep

/-- `OVR-20`: "A suspended authorization requires fresh approval before use." After the opt-in
is disabled and for as long as it stays off, no payer event changes any authorization: each is
suspended or already in flight, none is approved again and none is submitted. -/
@[req "OVR-20"]
theorem suspended_authorization_never_submits (pg : PayFirstPilot.Guards)
    (hg : pg.disableSuspends = true) (p : PayFirstPilot.Pilot)
    (events : List PayFirstPilot.Event) (hoff : ∀ e ∈ events, e ≠ .enable) :
    (PayFirstPilot.run pg (PayFirstPilot.step pg p .disable) events).authorizations =
      p.authorizations.map PayFirstPilot.suspend := by
  have hidem : ∀ l : List PayFirstPilot.Authorization,
      (l.map PayFirstPilot.suspend).map PayFirstPilot.suspend = l.map PayFirstPilot.suspend := by
    intro l
    rw [List.map_map]
    apply List.map_congr_left
    intro a _
    simp only [Function.comp, PayFirstPilot.suspend]
    split <;> simp_all
  suffices key : ∀ (events : List PayFirstPilot.Event) (q : PayFirstPilot.Pilot),
      (∀ e ∈ events, e ≠ .enable) → q.internalPilot = false →
      q.authorizations = p.authorizations.map PayFirstPilot.suspend →
      (PayFirstPilot.run pg q events).authorizations =
        p.authorizations.map PayFirstPilot.suspend by
    exact key events _ hoff (by simp [PayFirstPilot.step])
      (PayFirstPilot.disable_suspends_every_unsubmitted pg hg p).1
  intro events
  induction events with
  | nil => intro q _ _ ha; exact ha
  | cons e rest ih =>
    intro q hne hq ha
    have hrest : ∀ e ∈ rest, e ≠ .enable := fun e he => hne e (List.mem_cons_of_mem _ he)
    have hstep : (PayFirstPilot.step pg q e).internalPilot = false ∧
        (PayFirstPilot.step pg q e).authorizations =
          p.authorizations.map PayFirstPilot.suspend := by
      cases e with
      | enable => exact absurd rfl (hne _ List.mem_cons_self)
      | disable =>
        refine ⟨rfl, ?_⟩
        simp only [PayFirstPilot.step, ha, hidem]
        split <;> rfl
      | loseAdmission => exact ⟨hq, by simp only [PayFirstPilot.step, ha, hidem]⟩
      | regainAdmission => exact ⟨hq, ha⟩
      | approve operation hash =>
        have hadm : q.admitted = false := by simp [PayFirstPilot.Pilot.admitted, hq]
        rw [PayFirstPilot.no_approval_unless_admitted pg q hadm]
        exact ⟨hq, ha⟩
      | submit operation hash =>
        have hnone : q.dispatchable = [] := by
          simp only [PayFirstPilot.Pilot.dispatchable, ha]
          exact PayFirstPilot.none_approved_after_suspension _ _
        simp only [PayFirstPilot.step, hnone, List.any_nil, Bool.false_eq_true, if_false]
        exact ⟨hq, ha⟩
    exact ih _ hrest hstep.1 hstep.2

/-- After the restart with `allow_orders` false, whatever is admitted, claimed and decided, the
account's payable invoices grow by no more than its residual exposure at the stop: one admission
cap for each create that was already claimed. `ADR-0054` says "the invoices that can still become
payable belong to creates claimed before it, one invoice each, each within the cap its create was
admitted under". -/
@[req "OVR-20"]
theorem spend_after_stop_is_bounded (g : Guards) (hg : g.claimGatesOnDescriptor = true)
    (pg : PayFirstPilot.Guards) (hc : pg.leastCap = true) (events : List Event) (w : World)
    (hw : w.allowOrders = false) :
    payableMsat (run g pg w events).creates ≤ payableMsat w.creates + exposureMsat w.creates := by
  have total : ∀ cs : List Create,
      (cs.map fun c => c.payableMsat + c.exposureMsat).sum = payableMsat cs + exposureMsat cs := by
    intro cs
    induction cs with
    | nil => rfl
    | cons c cs ih =>
      simp only [payableMsat, exposureMsat, List.map_cons, List.sum_cons] at ih ⊢
      omega
  suffices key : ∀ (events : List Event) (w : World), w.allowOrders = false →
      payableMsat (run g pg w events).creates + exposureMsat (run g pg w events).creates ≤
        payableMsat w.creates + exposureMsat w.creates by
    exact Nat.le_trans (Nat.le_add_right _ _) (key events w hw)
  intro events
  induction events with
  | nil => intro w _; exact Nat.le_refl _
  | cons e rest ih =>
    intro w hw
    have hstep : payableMsat (step g pg w e).creates + exposureMsat (step g pg w e).creates ≤
        payableMsat w.creates + exposureMsat w.creates := by
      rw [← total, ← total]
      cases e with
      | admit admission terms => simp [step, Create.payableMsat, Create.exposureMsat]
      | claim i =>
        apply sum_update_le
        intro c
        cases hphase : c.phase <;>
          simp [claim, hphase, declaresOrdering, hg, hw, Create.payableMsat, Create.exposureMsat]
      | decide i decodedMsat =>
        apply sum_update_le
        exact fun c => decide_within_admission_cap g pg hc w c decodedMsat
      | stop => exact Nat.le_refl _
      | disable => exact Nat.le_refl _
    exact Nat.le_trans (ih (step g pg w e) (step_keeps_orders_off g pg w e hw)) hstep

end Provisiond.PilotStop
