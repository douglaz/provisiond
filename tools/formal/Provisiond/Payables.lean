import Provisiond.Admission
/-! A small arithmetic interpretation of `LDG-75`, not an accounting lifecycle model.
Each input leg is one account/currency balance already derived from records. The caller supplies
current rates, currency-wide cost completeness and the stress amount over valued currencies.
This model proves neither invoice/month/void derivation, close-write persistence, provider truth,
asset eligibility, snapshot consistency nor the stress calculation. Unrated legs carry `none`;
the caller must propagate any open outage to every leg of its currency and omit its stress.
The completeness bit connects to `Provisiond.Admission.nextHalt`. Headroom is over supplied
valued terms only; it does not assure an incomplete pool or reserve a draw. Its last section
holds pay-first order coverage over one supplied UTC month. -/
namespace Provisiond.Payables

structure Rate where
  satsNumerator : Nat
  denominatorPred : Nat
  deriving DecidableEq, Repr

structure Leg where
  balance : Int
  rate : Option Rate
  costComplete : Bool
  deriving DecidableEq, Repr

@[req "LDG-40"]
def Leg.isValued (leg : Leg) : Bool := leg.costComplete && leg.rate.isSome

@[req "LDG-40"]
def complete (legs : List Leg) : Bool := legs.all Leg.isValued

/-- `LDG-75`: floor per account/currency before valuing, and round the valuation up.
The rate denominator is positive by representation. -/
@[req "LDG-75"]
def valued (leg : Leg) : Nat :=
  if !leg.costComplete then 0 else
  match leg.rate with
  | none => 0
  | some r =>
    let d := r.denominatorPred + 1
    (leg.balance.toNat * r.satsNumerator + d - 1) / d

@[req "LDG-75"]
def required (float stress : Nat) (legs : List Leg) : Nat :=
  float + (legs.map valued).sum + stress

@[req "LDG-75"]
def covered (held float stress : Nat) (legs : List Leg) : Bool :=
  required float stress legs ≤ held

@[req "LDG-75"]
def headroom (held float stress : Nat) (legs : List Leg) : Nat :=
  held - required float stress legs

@[req "LDG-40"]
theorem unrated_is_omitted (b : Int) (c : Bool) : valued ⟨b, none, c⟩ = 0 := by
  cases c <;> rfl

@[req "LDG-40"]
theorem open_cost_is_omitted (b : Int) (r : Rate) : valued ⟨b, some r, false⟩ = 0 := rfl

@[req "LDG-40"]
theorem open_cost_keeps_halt (g : Admission.Guards) (h : g.completeCheckToLift = true)
    (b : Int) (r : Rate) :
    Admission.nextHalt g true (complete [⟨b, some r, false⟩]) false = true := by
  simp [Admission.nextHalt, complete, Leg.isValued, h]

@[req "LDG-75"]
theorem a_credit_is_not_an_asset (n : Nat) (r : Rate) :
    valued ⟨-(Int.ofNat n), some r, true⟩ = 0 := by
  simp [valued, Nat.div_eq_of_lt (Nat.lt_succ_self r.denominatorPred)]

@[req "LDG-75"]
theorem headroom_preserves_coverage (held float stress draw : Nat) (legs : List Leg)
    (hc : covered held float stress legs = true)
    (hd : draw ≤ headroom held float stress legs) :
    covered (held - draw) float stress legs = true := by
  simp [covered] at *
  unfold headroom at hd
  omega

@[req "LDG-75"]
theorem separate_floors_witness :
    required 0 0 [⟨-100, some ⟨1, 0⟩, true⟩, ⟨60, some ⟨1, 0⟩, true⟩] = 60 := by decide

@[req "LDG-75"]
theorem pay_record_draw_witness :
    covered 140 100 20 [⟨60, some ⟨1, 0⟩, true⟩] = false ∧
    covered 140 100 20 [⟨0, some ⟨1, 0⟩, true⟩] = true := by decide

/-! ### Pay-first order coverage

`LDG-75`: "A confirmed full payment discharges that invoice and removes only that order's
matched first-unit and setup cost from uncovered accrual. This pair contributes zero to B and
supplies no month coverage."

One `Month` is one uncovered UTC month (`LDG-68`) of one account/currency: the pay-first orders
whose matched cost falls in it, each with its order identifier, its matched first-unit and
setup cost in native minor units and whether a confirmed full payment has discharged it, beside
the other recorded costs of that month. Which cost matches which order is `STO-61`'s retained
attribution. Month membership, cost attribution and payment confirmation are inputs. -/

/-- See `Provisiond.Witnesses` for the guard witness.

* `orderScopedPayFirstDischarge` (`LDG-75`): a confirmed full payment discharges its own order
  and "supplies no month coverage". -/
structure Guards where
  orderScopedPayFirstDischarge : Bool
  deriving DecidableEq, Repr

/-- The rule as it stands. One field per line: `ci.yml`'s control flips it. -/
@[req "LDG-75"]
def current : Guards := {
    orderScopedPayFirstDischarge := true }

structure Order where
  id : Nat
  firstUnit : Nat
  setupFee : Nat
  discharged : Bool
  deriving DecidableEq, Repr

structure Month where
  orders : List Order
  charges : List Nat
  deriving DecidableEq, Repr

/-- One cost line of a month's accrual: a pay-first order's matched cost or another charge. -/
inductive Line
  | order (id amount : Nat)
  | charge (amount : Nat)
  deriving DecidableEq, Repr

def Line.orderId : Line → Option Nat
  | .order id _ => some id
  | .charge _ => none

def Line.amount : Line → Nat
  | .order _ amount => amount
  | .charge amount => amount

def Order.line (o : Order) : Line := .order o.id (o.firstUnit + o.setupFee)

/-- The lines a month still accrues. Order-scoped, an order leaves when its own payment
discharges it. Without the guard, any discharged order is taken to cover the whole month. -/
@[req "LDG-75"]
def accrued (g : Guards) (m : Month) : List Line :=
  if !g.orderScopedPayFirstDischarge && m.orders.any (·.discharged) then []
  else (m.orders.filter (!·.discharged)).map Order.line ++ m.charges.map Line.charge

@[req "LDG-75"]
def uncovered (g : Guards) (m : Month) : Nat := ((accrued g m).map Line.amount).sum

/-- A confirmed full payment on the pay-first order `id`. -/
@[req "LDG-75"]
def confirmFullPayment (m : Month) (id : Nat) : Month :=
  { m with orders := m.orders.map fun o => if o.id = id then { o with discharged := true } else o }

/-- Confirming the same order's full payment twice leaves the same month state. -/
@[req "LDG-75"]
theorem confirmFullPayment_idempotent (m : Month) (id : Nat) :
    confirmFullPayment (confirmFullPayment m id) id = confirmFullPayment m id := by
  simp only [confirmFullPayment, List.map_map]
  congr 1
  apply List.map_congr_left
  intro o _
  by_cases h : o.id = id <;> simp [h]

/-- `LDG-75`: "A confirmed full payment discharges that invoice and removes only that order's
matched first-unit and setup cost from uncovered accrual." What the month accrues after the
payment is what it accrued before, less the lines of the paid order: every other unpaid order
and every other charge of the month stays, and the uncovered amount falls by exactly the paid
order's cost still accrued. -/
@[req "LDG-75"]
theorem payment_discharges_only_its_order (g : Guards) (h : g.orderScopedPayFirstDischarge = true)
    (m : Month) (id : Nat) :
    accrued g (confirmFullPayment m id) = (accrued g m).filter (·.orderId != some id) ∧
    uncovered g (confirmFullPayment m id) +
        (((accrued g m).filter (·.orderId == some id)).map Line.amount).sum =
      uncovered g m := by
  have hacc : accrued g (confirmFullPayment m id) = (accrued g m).filter (·.orderId != some id) := by
    simp only [accrued, confirmFullPayment, h, Bool.not_true, Bool.false_and, Bool.false_eq_true,
      if_false]
    rw [List.filter_append]
    congr 1
    · induction m.orders with
      | nil => rfl
      | cons o rest ih =>
        by_cases hi : o.id = id <;> cases hd : o.discharged <;>
          simp_all [Order.line, Line.orderId]
    · rw [List.filter_map]
      simp only [Function.comp_def, Line.orderId]
      rw [(List.filter_eq_self (p := fun _ => (none : Option Nat) != some id)).mpr fun _ _ => rfl]
  refine ⟨hacc, ?_⟩
  simp only [uncovered, hacc]
  generalize accrued g m = ls
  induction ls with
  | nil => rfl
  | cons l rest ih =>
    by_cases hl : l.orderId = some id <;> simp [hl] at ih ⊢ <;> omega

end Provisiond.Payables
