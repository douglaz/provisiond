import Provisiond.Admission
/-! A small arithmetic interpretation of `LDG-75`, not an accounting lifecycle model.
Each input leg is one account/currency balance already derived from records. The caller supplies
current rates, currency-wide cost completeness and the stress amount over valued currencies.
This model proves neither invoice/month/void derivation, close-write persistence, provider truth,
asset eligibility nor snapshot consistency. Unrated legs carry `none`;
the caller must propagate any open outage to every leg of its currency.
The completeness bit connects to `Provisiond.Admission.nextHalt`. Headroom is over supplied
valued terms only; it does not assure an incomplete pool or reserve a draw. Later sections hold
pay-first order coverage over one supplied UTC month and `LDG-76`'s forward stress term, whose
declaration, margin, haircut and share of the customer balances are inputs. -/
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

/-! ### The forward stress term

`LDG-76`: the satoshi loses 15% of its value in the provider currency, so a cost of X satoshis
becomes X / 0.85, which is X × 20 / 17. Which balances a leg is assigned, its lowest margin and
the haircut in force are inputs. Amounts are naturals, so no term is below zero by its type. -/

/-- One declared or undeclared account/currency. `assigned` is the satoshis of customer balances
`LDG-76` assigns to it. -/
structure StressLeg where
  payable : Leg
  assigned : Nat
  marginBps : Nat
  haircutBps : Nat
  btcPriced : Bool
  declared : Bool
  deriving DecidableEq, Repr

/-- The stressed cost of one satoshi of current cost, as numerator and denominator. -/
@[req "LDG-76"]
def stressNum (btcPriced : Bool) : Nat := if btcPriced then 1 else 20

@[req "LDG-76"]
def stressDen (btcPriced : Bool) : Nat := if btcPriced then 1 else 17

/-- Division rounded up. -/
def ceilDiv (a b : Nat) : Nat := (a + b - 1) / b

/-- The extra cost of a positive native payable at the stressed rate, rounded up once. -/
@[req "LDG-76"]
def payableStress (btcPriced : Bool) (balance : Int) (r : Rate) : Nat :=
  ceilDiv (balance.toNat * r.satsNumerator * (stressNum btcPriced - stressDen btcPriced))
    ((r.denominatorPred + 1) * stressDen btcPriced)

/-- The excess over the assigned balances of the stressed provider cost they can buy. Undoing the
margin and the haircut turns a customer price back into provider cost; the rate cancels. -/
@[req "LDG-76"]
def balanceStress (btcPriced : Bool) (assigned marginBps haircutBps : Nat) : Nat :=
  ceilDiv (assigned * (10000 * 10000 * stressNum btcPriced))
    ((10000 + marginBps) * (10000 + haircutBps) * stressDen btcPriced) - assigned

/-- An undeclared, unrated or cost-incomplete leg adds nothing. -/
@[req "LDG-76"]
def StressLeg.stress (l : StressLeg) : Nat :=
  if !l.declared || !l.payable.costComplete then 0 else
  match l.payable.rate with
  | none => 0
  | some r => payableStress l.btcPriced l.payable.balance r +
      balanceStress l.btcPriced l.assigned l.marginBps l.haircutBps

@[req "LDG-76"]
def stressSats (legs : List StressLeg) : Nat := (legs.map StressLeg.stress).sum

/-- The check is complete only when every leg is declared and valued. -/
@[req "LDG-76"]
def stressComplete (legs : List StressLeg) : Bool :=
  legs.all fun l => l.declared && l.payable.isValued

theorem le_ceilDiv_mul (a b : Nat) (hb : 0 < b) : a ≤ ceilDiv a b * b := by
  have h := Nat.div_add_mod (a + b - 1) b
  have hm := Nat.mod_lt (a + b - 1) hb
  unfold ceilDiv
  rw [Nat.mul_comm]
  omega

theorem ceilDiv_mono {a a' : Nat} (b : Nat) (h : a ≤ a') : ceilDiv a b ≤ ceilDiv a' b :=
  Nat.div_le_div_right (by omega)

theorem ceilDiv_mul_le (a n d : Nat) (hd : 0 < d) (h : n ≤ d) : ceilDiv (a * n) d ≤ a := by
  unfold ceilDiv
  apply Nat.le_of_lt_succ
  rw [Nat.div_lt_iff_lt_mul hd, Nat.succ_mul]
  have := Nat.mul_le_mul_left a h
  omega

theorem stressDen_pos (b : Bool) : 0 < stressDen b := by cases b <;> decide

/-- The payable part grows with the payable. -/
@[req "LDG-76"]
theorem payableStress_mono (b : Bool) (r : Rate) {x y : Int} (h : x ≤ y) :
    payableStress b x r ≤ payableStress b y r := by
  apply ceilDiv_mono
  exact Nat.mul_le_mul_right _ (Nat.mul_le_mul_right _ (by omega))

/-- A credit adds no stress. -/
@[req "LDG-76"]
theorem a_credit_adds_no_stress (b : Bool) (n : Nat) (r : Rate) :
    payableStress b (-(Int.ofNat n)) r = 0 := by
  have hp : 0 < (r.denominatorPred + 1) * stressDen b :=
    Nat.mul_pos (Nat.succ_pos _) (stressDen_pos b)
  have hz : (-(Int.ofNat n)).toNat = 0 := by simp
  unfold payableStress ceilDiv
  rw [hz, Nat.zero_mul, Nat.zero_mul]
  exact Nat.div_eq_of_lt (by omega)

/-- The balance part grows with the balance, rounding included. -/
@[req "LDG-76"]
theorem balanceStress_mono (b : Bool) (m h : Nat) {x y : Nat} (hxy : x ≤ y) :
    balanceStress b x m h ≤ balanceStress b y m h := by
  have hd : 0 < (10000 + m) * (10000 + h) * stressDen b :=
    Nat.mul_pos (Nat.mul_pos (by omega) (by omega)) (stressDen_pos b)
  unfold balanceStress
  generalize (10000 + m) * (10000 + h) * stressDen b = d at hd ⊢
  generalize 10000 * 10000 * stressNum b = n
  induction hxy with
  | refl => exact Nat.le_refl _
  | @step y _ ih =>
    refine Nat.le_trans ih ?_
    by_cases hn : n ≤ d
    · have := ceilDiv_mul_le y n d hd hn
      omega
    · have hs : ceilDiv (y * n) d + 1 ≤ ceilDiv ((y + 1) * n) d := by
        unfold ceilDiv
        rw [← Nat.add_div_right _ hd]
        apply Nat.div_le_div_right
        rw [Nat.succ_mul]
        omega
      change ceilDiv (y * n) d - y ≤ ceilDiv ((y + 1) * n) d - (y + 1)
      omega

/-- `LDG-76`: a price in BTC has no currency stress, whatever the payable, balance, margin and
haircut. -/
@[req "LDG-76"]
theorem btc_price_has_no_stress (balance : Int) (r : Rate) (assigned m h : Nat) :
    payableStress true balance r = 0 ∧ balanceStress true assigned m h = 0 := by
  constructor
  · have hp : 0 < (r.denominatorPred + 1) * stressDen true :=
      Nat.mul_pos (Nat.succ_pos _) (stressDen_pos true)
    unfold payableStress ceilDiv
    rw [show stressNum true - stressDen true = 0 from rfl, Nat.mul_zero]
    exact Nat.div_eq_of_lt (by omega)
  · have hle : 10000 * 10000 * stressNum true ≤ (10000 + m) * (10000 + h) * stressDen true := by
      simpa [stressNum, stressDen] using
        Nat.mul_le_mul (Nat.le_add_right 10000 m) (Nat.le_add_right 10000 h)
    have hd : 0 < (10000 + m) * (10000 + h) * stressDen true :=
      Nat.mul_pos (Nat.mul_pos (by omega) (by omega)) (stressDen_pos true)
    have := ceilDiv_mul_le assigned _ _ hd hle
    unfold balanceStress
    omega

/-- Rounding never lowers the requirement: each part covers its exact value. The first covers the
payable's exact extra cost, and the second, with the balances themselves, their exact stressed
provider cost. -/
@[req "LDG-76"]
theorem rounding_never_lowers_the_stress (b : Bool) (balance : Int) (r : Rate) (a m h : Nat) :
    balance.toNat * r.satsNumerator * (stressNum b - stressDen b) ≤
        payableStress b balance r * ((r.denominatorPred + 1) * stressDen b) ∧
      a * (10000 * 10000 * stressNum b) ≤
        (a + balanceStress b a m h) * ((10000 + m) * (10000 + h) * stressDen b) := by
  have hd : 0 < (10000 + m) * (10000 + h) * stressDen b :=
    Nat.mul_pos (Nat.mul_pos (by omega) (by omega)) (stressDen_pos b)
  refine ⟨le_ceilDiv_mul _ _ (Nat.mul_pos (Nat.succ_pos _) (stressDen_pos b)), ?_⟩
  refine Nat.le_trans (le_ceilDiv_mul _ _ hd) (Nat.mul_le_mul_right _ ?_)
  unfold balanceStress
  omega

/-- An undeclared leg adds nothing, and a passing check that holds one keeps a halt. -/
@[req "LDG-76"]
theorem undeclared_adds_nothing_and_keeps_halt (g : Admission.Guards)
    (h : g.completeCheckToLift = true) (l : StressLeg) (hl : l.declared = false)
    (legs : List StressLeg) :
    l.stress = 0 ∧ Admission.nextHalt g true (stressComplete (l :: legs)) false = true := by
  simp [StressLeg.stress, Admission.nextHalt, stressComplete, hl, h]

/-- `LDG-76`'s worked example at one satoshi per minor unit, and the same leg with a zero margin
for a setup fee. Dividing by 0.85 is not multiplying by 1.15, which would give 30,000 for the
payable. -/
@[req "LDG-76"]
theorem worked_example :
    payableStress false 200000 ⟨1, 0⟩ = 35295 ∧
    balanceStress false 1000000 1000 500 = 18590 ∧
    required 1000000
      (stressSats [⟨⟨200000, some ⟨1, 0⟩, true⟩, 1000000, 1000, 500, false, true⟩])
      [⟨200000, some ⟨1, 0⟩, true⟩] = 1253885 ∧
    balanceStress false 1000000 0 500 = 120449 := by decide +kernel

end Provisiond.Payables
