import Provisiond.Rate
/-! Pay-first pilot arithmetic and state transitions (`OVR-20`, `PRV-51`, `ADR-0052`, `ADR-0053`).
The sections share `Guards`.

* Invoice ceiling (`PRV-51` step 3). The decoded amount is an input to `payable`.
* Payer authorization (`OVR-20`, `PRV-51`). The events act on a list of authorizations.
  `PRV-51` says the payer "pays only on an external authorization naming that operation and hash".
* Unit identity and rate window (`LDG-4`, `LDG-40`, `LDG-58`). `customerRate` uses
  `Provisiond.Rate.atPass`.
* Late valuation (`LDG-39`, `STO-61`). `valuePayment` reads a retained `Record`.
* Traffic terms (`PRV-13b`, `OPS-43`). The functions take provider-local day ordinals, as in
  `Provisiond.Admission`, and the result of the live allowance gate as inputs.

The declarations cover arithmetic and event sequences. Invoice decoding, provider behaviour, and
serialization with the payer and rail sit outside those declarations.

`AGENTS.md` says "A claim about what another requirement says carries that requirement's
own words." -/

namespace Provisiond.PayFirstPilot

/-- See `Provisiond.Witnesses` for the guard witnesses.

* `roundOnce`, `claimRecheckedPrice`, `leastCap` (`PRV-51` step 3, `ADR-0053`)
* `disableSuspends` (`OVR-20`, `pv-siil`)
* `btcUnitIdentity` (`LDG-4`)
* `pilotRateOutsideWindow` (`OVR-20`, `ADR-0053`)
* `capFallback` (`LDG-39`)
* `inputsSurviveRetention` (`STO-61`, `pv-rpv0`)
* `termsInForce` (`PRV-13b`, `ADR-0053`) -/
structure Guards where
  roundOnce : Bool
  claimRecheckedPrice : Bool
  leastCap : Bool
  disableSuspends : Bool
  btcUnitIdentity : Bool
  pilotRateOutsideWindow : Bool
  capFallback : Bool
  inputsSurviveRetention : Bool
  termsInForce : Bool
  deriving DecidableEq, Repr

@[req "OVR-20"]
def current : Guards := {
    roundOnce := true,
    claimRecheckedPrice := true,
    leastCap := true,
    disableSuspends := true,
    btcUnitIdentity := true,
    pilotRateOutsideWindow := true,
    capFallback := true,
    inputsSurviveRetention := true,
    termsInForce := true }

/-! ## Rounding up, once -/

/-- A quotient rounded up. A zero divisor yields zero. -/
def ceilDiv (a d : Nat) : Nat := (a + d - 1) / d

theorem ceilDiv_zero (d : Nat) : ceilDiv 0 d = 0 := by
  rcases Nat.eq_zero_or_pos d with rfl | hd
  · simp [ceilDiv]
  · exact Nat.div_eq_of_lt (by omega)

theorem le_ceilDiv_mul (x d : Nat) (hd : 0 < d) : x ≤ ceilDiv x d * d := by
  unfold ceilDiv
  have h := Nat.lt_div_mul_add (a := x + d - 1) hd
  omega

theorem ceilDiv_mul_lt (x d : Nat) (hd : 0 < d) : ceilDiv x d * d < x + d := by
  unfold ceilDiv
  have h := Nat.div_mul_le_self (x + d - 1) d
  omega

theorem ceilDiv_le (x d k : Nat) (h : x ≤ k * d) : ceilDiv x d ≤ k := by
  rcases Nat.eq_zero_or_pos d with rfl | hd
  · simp [ceilDiv]
  · unfold ceilDiv
    apply Nat.le_of_lt_succ
    rw [Nat.div_lt_iff_lt_mul hd, Nat.succ_mul]
    omega

theorem le_ceilDiv (x d k : Nat) (hd : 0 < d) (h : k * d ≤ x) : k ≤ ceilDiv x d :=
  Nat.le_of_mul_le_mul_right (Nat.le_trans h (le_ceilDiv_mul x d hd)) hd

theorem ceilDiv_mono (x y d : Nat) (h : x ≤ y) : ceilDiv x d ≤ ceilDiv y d := by
  unfold ceilDiv
  exact Nat.div_le_div_right (by omega)

/-- With at least one whole unit of the divisor per step, a smaller dividend rounds strictly
lower. Below that rate two neighbouring amounts can round to the same whole number. -/
theorem ceilDiv_strict (x y n d : Nat) (hd : 0 < d) (hdn : d ≤ n) (h : x < y) :
    ceilDiv (x * n) d < ceilDiv (y * n) d := by
  apply Nat.lt_of_not_le
  intro hle
  have h1 := le_ceilDiv_mul (y * n) d hd
  have h2 := ceilDiv_mul_lt (x * n) d hd
  have h3 := Nat.mul_le_mul_right d hle
  have h4 := Nat.mul_le_mul_right n (Nat.succ_le_of_lt h)
  rw [Nat.succ_mul] at h4
  omega

/-! ## The invoice ceiling (`PRV-51` step 3) -/

/-- `STO-61`'s "accepted exact rational in satoshis per native minor unit": `sats` satoshis per
`minor` native minor units. -/
structure Basis where
  sats : Nat
  minor : Nat
  deriving DecidableEq, Repr

@[req "PRV-51"]
def Basis.positive (b : Basis) : Bool := 0 < b.sats && 0 < b.minor

/-- The offer's currency against the Lightning invoice's (`PRV-51`). `btc` prices in millisatoshis
(`LDG-4` says "use millisatoshis as the recorded native minor unit"). `fiat` carries a `Basis`. -/
inductive Pair
  | btc
  | fiat (basis : Basis)
  deriving DecidableEq, Repr

@[req "PRV-51"]
def Pair.hasBasis : Pair → Bool
  | .btc => true
  | .fiat b => b.positive

/-- `PRV-51` says "exact provider-native minor units for one paid period plus the setup fee,
before margin, runway or wind-down". -/
structure Price where
  period : Nat
  setup : Nat
  deriving DecidableEq, Repr

/-- `STO-61` says "With the request marker, retain the exact claim-rechecked minor amounts and
currency for the paid period and setup fee, and the applicable admission and dispatch caps."
`STO-61` says "For cross-currency conversion retain the accepted exact rational in satoshis per
native minor unit".

See `OVR-20` for `max_invoice_sats`. -/
structure Terms where
  pair : Pair
  claim : Price
  capAtAdmission : Nat
  capAtDispatch : Nat
  deriving DecidableEq, Repr

/-- Whole satoshis in millisatoshis, exactly. -/
@[req "LDG-4"]
def exactMsat (sats : Nat) : Nat := sats * 1000

/-- `PRV-51`: "Multiply the total native minor units by the accepted exact rational in satoshis
per minor unit and round up once to a whole satoshi". Without `roundOnce` the period and the fee
are each rounded and then added. -/
@[req "PRV-51"]
def convertedSats (g : Guards) (b : Basis) (p : Price) : Nat :=
  if g.roundOnce then ceilDiv ((p.period + p.setup) * b.sats) b.minor
  else ceilDiv (p.period * b.sats) b.minor + ceilDiv (p.setup * b.sats) b.minor

/-- The price ceiling in millisatoshis. `PRV-51` says "For BTC, normalize both amounts to
millisatoshis and compare without extra rounding." -/
@[req "PRV-51"]
def priceCeilingMsat (g : Guards) (pair : Pair) (p : Price) : Nat :=
  match pair with
  | .btc => p.period + p.setup
  | .fiat b => exactMsat (convertedSats g b p)

/-- `PRV-51`: "the payable limit is the least of the price ceiling and the applicable caps at
admission and dispatch". Without `leastCap` the price ceiling stands alone. -/
@[req "PRV-51"]
def invoiceCeilingMsat (g : Guards) (t : Terms) : Nat :=
  let price := priceCeilingMsat g t.pair t.claim
  if g.leastCap then min price (min (exactMsat t.capAtAdmission) (exactMsat t.capAtDispatch))
  else price

/-- The limit the payable decision uses. `PRV-51` says "Use the values accepted at claim";
without `claimRecheckedPrice` the price accepted at admission is used instead. -/
@[req "PRV-51"]
def payableLimitMsat (g : Guards) (admission : Price) (t : Terms) : Nat :=
  invoiceCeilingMsat g (if g.claimRecheckedPrice then t else { t with claim := admission })

/-- The payable or refused decision for the capped profile. `PRV-51` says to refuse "a missing
required basis or cap" as well as "a missing decoded amount". -/
@[req "PRV-51"]
def payable (g : Guards) (admission : Price) (t : Terms) (decodedMsat : Option Nat) : Bool :=
  match decodedMsat with
  | none => false
  | some a => t.pair.hasBasis && 0 < t.capAtAdmission && 0 < t.capAtDispatch &&
      a ≤ payableLimitMsat g admission t

/-- No cap raises the ceiling above the price. -/
@[req "PRV-51"]
theorem invoiceCeiling_le_price (g : Guards) (t : Terms) :
    invoiceCeilingMsat g t ≤ priceCeilingMsat g t.pair t.claim := by
  simp only [invoiceCeilingMsat]
  split
  · exact Nat.min_le_left _ _
  · exact Nat.le_refl _

/-- A lower total price never has a higher price ceiling. -/
@[req "PRV-51"]
theorem priceCeiling_mono (g : Guards) (hr : g.roundOnce = true) (pair : Pair) (p q : Price)
    (h : p.period + p.setup ≤ q.period + q.setup) :
    priceCeilingMsat g pair p ≤ priceCeilingMsat g pair q := by
  cases pair with
  | btc => exact h
  | fiat b =>
    simp only [priceCeilingMsat, convertedSats, hr, if_true, exactMsat]
    exact Nat.mul_le_mul_right 1000 (ceilDiv_mono _ _ _ (Nat.mul_le_mul_right b.sats h))

/-- A payable invoice is within the claim-rechecked price ceiling and within the cap at admission
and the cap at dispatch, so the lower cap governs whichever instant it was set at. -/
@[req "PRV-51"]
theorem payable_within_every_bound (g : Guards) (hc : g.leastCap = true)
    (hp : g.claimRecheckedPrice = true) (admission : Price) (t : Terms) (a : Nat)
    (h : payable g admission t (some a) = true) :
    a ≤ priceCeilingMsat g t.pair t.claim ∧ a ≤ exactMsat t.capAtAdmission ∧
      a ≤ exactMsat t.capAtDispatch := by
  simp only [payable, payableLimitMsat, invoiceCeilingMsat, hc, hp, if_true,
    Bool.and_eq_true, decide_eq_true_eq] at h
  have := h.2
  omega

/-- `OVR-20`: "The deployment MUST enforce a configured positive whole-satoshi `max_invoice_sats`
per invoice in this opt-in". No payable limit exceeds the lower of the two configured caps. -/
@[req "OVR-20"]
theorem lower_cap_governs (g : Guards) (hc : g.leastCap = true) (admission : Price) (t : Terms) :
    payableLimitMsat g admission t ≤ exactMsat (min t.capAtAdmission t.capAtDispatch) := by
  cases hp : g.claimRecheckedPrice <;>
    simp only [payableLimitMsat, invoiceCeilingMsat, exactMsat, hc, hp, ↓reduceIte,
      Bool.false_eq_true] <;> omega

/-- `PRV-51` refuses "a missing required basis or cap": a cap of zero at either instant leaves
nothing payable. -/
@[req "PRV-51"]
theorem missing_cap_pays_nothing (g : Guards) (hc : g.leastCap = true) (admission : Price)
    (t : Terms) (h0 : t.capAtAdmission = 0 ∨ t.capAtDispatch = 0) :
    payableLimitMsat g admission t = 0 := by
  have h := lower_cap_governs g hc admission t
  unfold exactMsat at h
  omega

/-- A basis with a zero term converts every price to zero. -/
@[req "PRV-51"]
theorem missing_basis_pays_nothing (g : Guards) (admission p : Price) (b : Basis) (cA cD : Nat)
    (h0 : b.sats = 0 ∨ b.minor = 0) :
    payableLimitMsat g admission ⟨.fiat b, p, cA, cD⟩ = 0 := by
  have hz : ∀ q : Price, convertedSats g b q = 0 := by
    intro q
    unfold convertedSats
    rcases h0 with h | h
    · simp [h, ceilDiv_zero]
    · simp [h, ceilDiv]
  have hle := invoiceCeiling_le_price g
    (if g.claimRecheckedPrice then ⟨.fiat b, p, cA, cD⟩ else ⟨.fiat b, admission, cA, cD⟩)
  unfold payableLimitMsat
  split at hle <;> simp_all [priceCeilingMsat, exactMsat]

/-- A missing required cap refuses the invoice even at a decoded amount of zero. -/
@[req "PRV-51"]
theorem missing_cap_refuses_invoice (g : Guards) (admission : Price) (t : Terms)
    (a : Option Nat) (h : t.capAtAdmission = 0 ∨ t.capAtDispatch = 0) :
    payable g admission t a = false := by
  cases a <;> rcases h with h | h <;> simp [payable, h]

/-- An unusable conversion basis refuses the invoice even at a decoded amount of zero. -/
@[req "PRV-51"]
theorem missing_basis_refuses_invoice (g : Guards) (admission p : Price) (b : Basis) (cA cD : Nat)
    (a : Option Nat) (h : b.sats = 0 ∨ b.minor = 0) :
    payable g admission ⟨.fiat b, p, cA, cD⟩ a = false := by
  cases a <;> rcases h with h | h <;> simp [payable, Pair.hasBasis, Basis.positive, h]

/-- An invoice with no decoded amount is refused. -/
@[req "PRV-51"]
theorem amountless_invoice_refused (g : Guards) (admission : Price) (t : Terms) :
    payable g admission t none = false := rfl

/-- On the matching BTC pair the comparison is in exact millisatoshis: under caps that do not
bind, an invoice is payable exactly when it is at or below the native amount, with no rounding to
a whole satoshi in between. -/
@[req "PRV-51"]
theorem btc_pair_compares_in_exact_msat (g : Guards) (hp : g.claimRecheckedPrice = true)
    (admission p : Price) (cA cD a : Nat) (hA : p.period + p.setup ≤ exactMsat cA)
    (hD : p.period + p.setup ≤ exactMsat cD) (hcA : 0 < cA) (hcD : 0 < cD) :
    payable g admission ⟨.btc, p, cA, cD⟩ (some a) = decide (a ≤ p.period + p.setup) := by
  simp only [payable, payableLimitMsat, invoiceCeilingMsat, priceCeilingMsat, hp, if_true,
    Pair.hasBasis, hcA, hcD, decide_true, Bool.true_and]
  split
  · rw [Nat.min_eq_left (Nat.le_min.mpr ⟨hA, hD⟩)]
  · rfl

/-- Rounding the total up once never authorizes more than rounding the period and the fee
separately. -/
@[req "PRV-51"]
theorem one_rounding_never_exceeds_split_rounding (g : Guards) (hr : g.roundOnce = true)
    (b : Basis) (p : Price) :
    convertedSats g b p ≤ convertedSats { g with roundOnce := false } b p := by
  simp only [convertedSats, hr, ↓reduceIte, Bool.false_eq_true]
  rcases Nat.eq_zero_or_pos b.minor with h0 | hd
  · simp [ceilDiv, h0]
  · apply ceilDiv_le
    have h1 := le_ceilDiv_mul (p.period * b.sats) b.minor hd
    have h2 := le_ceilDiv_mul (p.setup * b.sats) b.minor hd
    rw [Nat.add_mul, Nat.add_mul]
    omega

/-- A price that is no higher at claim than at admission never raises the payable limit above
what the admission price would have allowed. -/
@[req "PRV-51"]
theorem claim_price_drop_never_raises_the_limit (g : Guards) (hr : g.roundOnce = true)
    (admission : Price) (t : Terms)
    (h : t.claim.period + t.claim.setup ≤ admission.period + admission.setup) :
    payableLimitMsat g admission t ≤ payableLimitMsat g admission { t with claim := admission } := by
  have hm := priceCeiling_mono g hr t.pair t.claim admission h
  unfold payableLimitMsat
  cases hp : g.claimRecheckedPrice
  · exact Nat.le_refl _
  · simp only [if_true, invoiceCeilingMsat]
    split <;> omega

/-- A lower price at claim strictly lowers the payable limit wherever the claim price's own
ceiling is below both caps. On the fiat pair this needs a basis of at least one satoshi per minor
unit; `ceilDiv_strict` says why. -/
@[req "PRV-51"]
theorem claim_price_drop_strictly_lowers_the_limit (g : Guards) (hr : g.roundOnce = true)
    (hp : g.claimRecheckedPrice = true) (admission : Price) (t : Terms)
    (hb : ∀ b, t.pair = .fiat b → 0 < b.minor ∧ b.minor ≤ b.sats)
    (h : t.claim.period + t.claim.setup < admission.period + admission.setup)
    (hA : priceCeilingMsat g t.pair t.claim < exactMsat t.capAtAdmission)
    (hD : priceCeilingMsat g t.pair t.claim < exactMsat t.capAtDispatch) :
    payableLimitMsat g admission t < payableLimitMsat g admission { t with claim := admission } := by
  have key : priceCeilingMsat g t.pair t.claim < priceCeilingMsat g t.pair admission := by
    cases hpair : t.pair with
    | btc => exact h
    | fiat b =>
      obtain ⟨hd, hdn⟩ := hb b hpair
      simp only [priceCeilingMsat, convertedSats, hr, if_true, exactMsat]
      exact Nat.mul_lt_mul_of_pos_right (ceilDiv_strict _ _ _ _ hd hdn h) (by decide)
  simp only [payableLimitMsat, hp, if_true, invoiceCeilingMsat]
  split <;> omega

/-! ## The stop (`OVR-20`) -/

/-- A payer authorization: approved and not yet submitted, retained after submission to the rail,
or suspended. Reconciliation is external to these events. -/
inductive AuthState
  | approved | submitted | suspended
  deriving DecidableEq, Repr

/-- `PRV-51`'s "external authorization naming that operation and hash". -/
structure Authorization where
  operation : Nat
  hash : Nat
  state : AuthState
  deriving DecidableEq, Repr

/-- The opt-in, whether every admission condition holds, and the payer's authorizations. -/
structure Pilot where
  internalPilot : Bool
  conditionsHold : Bool
  authorizations : List Authorization
  deriving DecidableEq, Repr

/-- The pilot is admitted while the opt-in is enabled and every admission condition holds. -/
@[req "OVR-20"]
def Pilot.admitted (p : Pilot) : Bool := p.internalPilot && p.conditionsHold

/-- `PRV-51`: "A pending or successful payment prevents another submission." The payer checks
for an earlier submission under the same hash, including under a different operation. -/
@[req "PRV-51"]
def Pilot.hashSubmitted (p : Pilot) (hash : Nat) : Bool :=
  p.authorizations.any fun a => a.hash == hash && a.state == .submitted

/-- The authorizations the payer may still submit under. -/
@[req "PRV-51"]
def Pilot.dispatchable (p : Pilot) : List Authorization :=
  p.authorizations.filter fun a => a.state == .approved && !p.hashSubmitted a.hash

/-- Suspension reaches the unsubmitted authorization and nothing else: `OVR-20` says "Retain
in-flight and uncertain payments until reconciled." -/
@[req "OVR-20"]
def suspend (a : Authorization) : Authorization :=
  if a.state = .approved then { a with state := .suspended } else a

inductive Event
  | enable | disable | loseAdmission | regainAdmission
  | approve (operation hash : Nat)
  | submit (operation hash : Nat)
  deriving DecidableEq, Repr

/-- What each operator or payer event does. `OVR-20`: "Whenever any admission condition fails, the
operator MUST suspend every unsubmitted payer authorization", and on disabling the opt-in "The
operator MUST immediately suspend every already-approved, unsubmitted payer authorization." Without
`disableSuspends` the second sentence is absent and disabling leaves the authorizations as they
were. After disabling with a submitted payment, admission must be established again:
"The pilot MUST NOT resume or end with any such payment unresolved." Regaining admission records
the operator's recheck, including reconciliation of outstanding payments. An approval is given
only while the pilot is admitted: "Missing approved evidence or loss of
the profile bars an EUR pilot order or new payer approval." -/
@[req "OVR-20"]
def step (g : Guards) (p : Pilot) : Event → Pilot
  | .enable => { p with internalPilot := true }
  | .disable =>
    { p with internalPilot := false,
             conditionsHold := p.conditionsHold &&
               !p.authorizations.any (·.state == .submitted),
             authorizations :=
               if g.disableSuspends then p.authorizations.map suspend else p.authorizations }
  | .loseAdmission =>
    { p with conditionsHold := false, authorizations := p.authorizations.map suspend }
  | .regainAdmission => { p with conditionsHold := true }
  | .approve o h =>
    if p.admitted then { p with authorizations := p.authorizations ++ [⟨o, h, .approved⟩] } else p
  | .submit o h =>
    if p.dispatchable.any (fun a => a.operation == o && a.hash == h) then
      { p with authorizations := p.authorizations.map fun a =>
          if a.operation = o ∧ a.hash = h ∧ a.state = .approved
          then { a with state := .submitted } else a }
    else p

@[req "OVR-20"]
def run (g : Guards) (p : Pilot) (events : List Event) : Pilot := events.foldl (step g) p

theorem suspend_not_approved (a : Authorization) : (suspend a).state ≠ .approved := by
  unfold suspend
  split <;> simp_all

theorem none_approved_after_suspension (l : List Authorization) (eligible : Authorization → Bool) :
    (l.map suspend).filter (fun a => a.state == .approved && eligible a) = [] := by
  rw [List.filter_eq_nil_iff]
  intro a ha
  obtain ⟨b, -, rfl⟩ := List.mem_map.mp ha
  have h : ((suspend b).state == .approved) = false := by
    simpa using suspend_not_approved b
  simp [h]

/-- Disabling the opt-in suspends every unsubmitted authorization: each is mapped through
`suspend`, and none is left for the payer to submit under. -/
@[req "OVR-20"]
theorem disable_suspends_every_unsubmitted (g : Guards) (hg : g.disableSuspends = true)
    (p : Pilot) :
    (step g p .disable).authorizations = p.authorizations.map suspend ∧
      (step g p .disable).dispatchable = [] := by
  simp [step, hg, Pilot.dispatchable, none_approved_after_suspension]

/-- A failed admission condition does the same. -/
@[req "OVR-20"]
theorem loss_of_admission_suspends_every_unsubmitted (g : Guards) (p : Pilot) :
    (step g p .loseAdmission).authorizations = p.authorizations.map suspend ∧
      (step g p .loseAdmission).dispatchable = [] := by
  simp [step, Pilot.dispatchable, none_approved_after_suspension]

/-- No approval is given while the pilot is disabled or an admission condition has failed. -/
@[req "OVR-20"]
theorem no_approval_unless_admitted (g : Guards) (p : Pilot) (h : p.admitted = false)
    (operation hash : Nat) : step g p (.approve operation hash) = p := by
  simp [step, h]

/-- Flipping the setting back on cannot resume admission with a payment left in reconciliation. -/
@[req "OVR-20"]
theorem enable_after_disabling_with_a_submission_needs_readmission (g : Guards) (p : Pilot)
    (h : p.authorizations.any (·.state == .submitted) = true) :
    (step g (step g p .disable) .enable).admitted = false := by
  simp [step, Pilot.admitted, h]

/-- A retained submission blocks another payment to the same hash. -/
@[req "PRV-51"]
theorem submitted_hash_cannot_be_submitted_again (g : Guards) (p : Pilot) (operation hash : Nat)
    (h : p.hashSubmitted hash = true) : step g p (.submit operation hash) = p := by
  have blocked : p.dispatchable.any (fun a => a.operation == operation && a.hash == hash) =
      false := by
    apply List.any_eq_false.mpr
    intro a ha
    have eligible := (List.mem_filter.mp ha).2
    by_cases hh : a.hash = hash
    · simp [hh, h] at eligible
    · simp [hh]
  simp [step, blocked]

/-- A submitted payment is not touched by suspension. -/
@[req "OVR-20"]
theorem in_flight_payment_is_retained (a : Authorization) (h : a.state = .submitted) :
    suspend a = a := by
  simp [suspend, h]

/-- `OVR-20`: "A suspended authorization requires fresh approval before use." No event returns a
suspended authorization to use; a new approval is a new authorization. -/
@[req "OVR-20"]
theorem suspended_stays_suspended (g : Guards) (p : Pilot) (e : Event) (a : Authorization)
    (ha : a ∈ p.authorizations) (hs : a.state = .suspended) :
    a ∈ (step g p e).authorizations := by
  have hsus : suspend a = a := by simp [suspend, hs]
  have hmap : a ∈ p.authorizations.map suspend := List.mem_map.mpr ⟨a, ha, hsus⟩
  cases e with
  | enable => exact ha
  | disable =>
    simp only [step]
    split
    · exact hmap
    · exact ha
  | loseAdmission => exact hmap
  | regainAdmission => exact ha
  | approve o h =>
    simp only [step]
    split
    · exact List.mem_append_left _ ha
    · exact ha
  | submit o h =>
    simp only [step]
    split
    · exact List.mem_map.mpr ⟨a, ha, by simp [hs]⟩
    · exact ha

/-- One event keeps the stop: if nothing was dispatchable while not admitted, nothing is after. -/
@[req "OVR-20"]
theorem step_keeps_the_stop (g : Guards) (hg : g.disableSuspends = true) (p : Pilot) (e : Event)
    (h : p.admitted = false → p.dispatchable = []) :
    (step g p e).admitted = false → (step g p e).dispatchable = [] := by
  cases e with
  | enable =>
    intro h'
    simp only [step, Pilot.admitted, Bool.true_and] at h'
    exact h (by simp [Pilot.admitted, h'])
  | disable => intro _; exact (disable_suspends_every_unsubmitted g hg p).2
  | loseAdmission => intro _; exact (loss_of_admission_suspends_every_unsubmitted g p).2
  | regainAdmission =>
    intro h'
    simp only [step, Pilot.admitted, Bool.and_true] at h'
    exact h (by simp [Pilot.admitted, h'])
  | approve o hash =>
    intro h'
    cases hadm : p.admitted
    · simp only [step, hadm] at h' ⊢
      exact h hadm
    · have hs : step g p (.approve o hash) =
          { p with authorizations := p.authorizations ++ [⟨o, hash, .approved⟩] } := by
        simp [step, hadm]
      rw [hs] at h'
      exact absurd (show p.admitted = false from h') (by simp [hadm])
  | submit o hash =>
    intro h'
    have same : (step g p (.submit o hash)).admitted = p.admitted := by
      simp only [step]
      split <;> rfl
    rw [same] at h'
    simp [step, h h']

/-- While the pilot is disabled, or an admission condition has failed, no authorization is left
that the payer may submit under — after any sequence of enabling, disabling, losing and regaining
admission, approving and submitting, from any state of which that was already true. -/
@[req "OVR-20"]
theorem nothing_dispatchable_unless_admitted (g : Guards) (hg : g.disableSuspends = true)
    (events : List Event) (p : Pilot) (h : p.admitted = false → p.dispatchable = []) :
    (run g p events).admitted = false → (run g p events).dispatchable = [] := by
  induction events generalizing p with
  | nil => exact h
  | cons e rest ih => exact ih (step g p e) (step_keeps_the_stop g hg p e h)

/-! ## Unit identity and the rate window (`LDG-4`, `LDG-40`, `LDG-58`) -/

inductive Currency
  | btc | eur
  deriving DecidableEq, Repr

/-- `LDG-4`: "Exchange-rate observation, freshness and outage rules apply only to currencies that
need an exchange rate." BTC needs none: its conversion is the fixed definition. Without
`btcUnitIdentity` a BTC leg is treated as any other currency. -/
@[req "LDG-4"]
def needsExchangeRate (g : Guards) : Currency → Bool
  | .btc => !g.btcUnitIdentity
  | .eur => true

/-- Create verdict for a currency and a supplied rate (`LDG-40`). `windowRate` is what
`Provisiond.Rate.rate` returns. -/
@[req "LDG-40"]
def createHalts (g : Guards) (c : Currency) (windowRate : Option Nat) : Bool :=
  needsExchangeRate g c && windowRate.isNone

/-- `LDG-4`: "A BTC leg MUST NOT use or write an exchange-rate observation or start a rate outage
from the absence of one." Whatever the window holds, a BTC-priced create does not halt on it. -/
@[req "LDG-4"]
theorem btc_create_never_halts_for_want_of_a_rate (g : Guards) (hg : g.btcUnitIdentity = true)
    (windowRate : Option Nat) : createHalts g .btc windowRate = false := by
  simp [createHalts, needsExchangeRate, hg]

/-- The halt is untouched for a currency that needs a rate. -/
@[req "LDG-40"]
theorem eur_create_halts_without_a_rate (g : Guards) : createHalts g .eur none = true := by
  simp [createHalts, needsExchangeRate]

/-- The unit conversion is exact in both rounding directions: a whole-satoshi amount in
millisatoshis converts back to itself rounded up and rounded down. -/
@[req "LDG-4"]
theorem btc_unit_conversion_is_exact (sats : Nat) :
    ceilDiv (exactMsat sats) 1000 = sats ∧ exactMsat sats / 1000 = sats := by
  unfold ceilDiv exactMsat
  omega

/-- Input rows for `customerWindow`. A `pass` carries its source count and price
(`LDG-58`). A `pilot` row carries its price (`OVR-20`). -/
inductive RateRow
  | pass (sources price : Nat)
  | pilot (price : Nat)
  deriving DecidableEq, Repr

def RateRow.price : RateRow → Nat
  | .pass _ price => price
  | .pilot price => price

/-- `LDG-58` says "The rate MUST be the median of at least three independent sources."
`LDG-58` says "The count MUST be odd, so the median is an observed price rather than an average
of two."

`OVR-20` says "A pilot observation never enters the customer rate window." Clearing
`pilotRateOutsideWindow` lets pilot rows through. -/
@[req "LDG-58"]
def RateRow.entersWindow (g : Guards) : RateRow → Bool
  | .pass sources _ => 3 ≤ sources && sources % 2 == 1
  | .pilot _ => !g.pilotRateOutsideWindow

@[req "LDG-58"]
def customerWindow (g : Guards) (rows : List RateRow) : List Nat :=
  (rows.filter (·.entersWindow g)).map (·.price)

/-- The customer rate over those rows, by `Provisiond.Rate.atPass`. -/
@[req "LDG-58"]
def customerRate (g : Guards) (rows : List RateRow) : Option Nat :=
  Rate.atPass (customerWindow g rows)

/-- A pilot observation, wherever it arrives among the rows, leaves the customer window as it
was. -/
@[req "OVR-20"]
theorem pilot_observation_never_enters_the_window (g : Guards)
    (hg : g.pilotRateOutsideWindow = true) (before after : List RateRow) (price : Nat) :
    customerWindow g (before ++ .pilot price :: after) = customerWindow g (before ++ after) := by
  simp [customerWindow, RateRow.entersWindow, hg]

/-- So the customer rate — the window's median, or no rate for a thin window — is the same with
the pilot observation as without it. -/
@[req "LDG-58"]
theorem customer_rate_unmoved_by_a_pilot_observation (g : Guards)
    (hg : g.pilotRateOutsideWindow = true) (before after : List RateRow) (price : Nat) :
    customerRate g (before ++ .pilot price :: after) = customerRate g (before ++ after) := by
  unfold customerRate
  rw [pilot_observation_never_enters_the_window g hg]

/-- Fewer than three sources never enter, whoever reports them. -/
@[req "LDG-58"]
theorem fewer_than_three_sources_never_enter (g : Guards) (sources price : Nat)
    (h : sources < 3) : (RateRow.pass sources price).entersWindow g = false := by
  simp [RateRow.entersWindow, Nat.not_le_of_lt h]

/-- A pass with an even source count is excluded from the customer window. -/
@[req "LDG-58"]
theorem even_source_count_never_enters (g : Guards) (sources price : Nat)
    (h : sources % 2 = 0) : (RateRow.pass sources price).entersWindow g = false := by
  simp [RateRow.entersWindow, h]

/-- The pilot's provider-observed rate: a cents-to-satoshis rational and its observation time. -/
structure ProviderRate where
  basis : Basis
  observedAt : Nat
  deriving DecidableEq, Repr

/-- `OVR-20`: "For converted quotes and acceptance, require a positive, fresh observation." The
accepted basis exists only inside the admitted pilot, from a positive observation no older than
the recorded freshness bound. -/
@[req "OVR-20"]
def acceptBasis (p : Pilot) (freshness now : Nat) (o : Option ProviderRate) : Option Basis :=
  match o with
  | none => none
  | some o =>
    if p.admitted && o.basis.positive && o.observedAt ≤ now &&
        now ≤ o.observedAt + freshness
    then some o.basis else none

/-- Outside the admitted pilot a lone provider rate supplies no basis. -/
@[req "OVR-20"]
theorem no_basis_outside_the_pilot (p : Pilot) (h : p.admitted = false) (freshness now : Nat)
    (o : Option ProviderRate) : acceptBasis p freshness now o = none := by
  cases o <;> simp [acceptBasis, h]

/-- An accepted basis came from a positive, fresh observation inside the admitted pilot. -/
@[req "OVR-20"]
theorem accepted_basis_is_positive_and_fresh (p : Pilot) (freshness now : Nat) (o : ProviderRate)
    (b : Basis) (h : acceptBasis p freshness now (some o) = some b) :
    p.admitted = true ∧ b = o.basis ∧ 0 < b.sats ∧ 0 < b.minor ∧ o.observedAt ≤ now ∧
      now ≤ o.observedAt + freshness := by
  simp only [acceptBasis] at h
  split at h
  · rename_i hc
    simp only [Basis.positive, Bool.and_eq_true, decide_eq_true_eq] at hc
    cases h
    exact ⟨hc.1.1.1, rfl, hc.1.1.2.1, hc.1.1.2.2, hc.1.2, hc.2⟩
  · cases h

/-! ## Valuing a late payment (`LDG-39`, `STO-61`) -/

/-- Inputs to `valuePayment`. `STO-61` says "Retain the originating operation and provider account
identifiers". `STO-61` says "Retain the decoded invoice amount, currency, network, payment hash and
expiry".

`STO-61` says "The invoice's decoded amount, currency and payment hash, any confirmed payment
evidence, the offer's native currency, the retained conversion inputs (the accepted rational, its
source, observation time, approval evidence and rounding rule), and the claim-rechecked period,
setup and cap amounts MUST survive operation retention with it". -/
structure Record where
  account : Nat
  hash : Nat
  terms : Option Terms
  deriving DecidableEq, Repr

/-- Operation retention (`STO-61`). Clearing `inputsSurviveRetention` drops `terms` from the
record. -/
@[req "STO-61"]
def afterRetention (g : Guards) (r : Record) : Record :=
  if g.inputsSurviveRetention then r else { r with terms := none }

/-- `LDG-39` says "For matching currencies, the confirmed invoice payment supplies the native
amount." `LDG-39` says "For a cross-currency payment, use the evidenced native charge where
available." The BTC-only branch uses the retained basis and rounds up with `ceilDiv`.

`LDG-39` says "For a payment within the invoice ceiling, cap this fallback at the claim-rechecked
paid period plus setup fee." Clearing `capFallback` leaves the rounded quotient. -/
@[req "LDG-39"]
def nativeCost (g : Guards) (t : Terms) (nativeCharge : Option Nat) (paidMsat : Nat) : Option Nat :=
  match t.pair, nativeCharge with
  | .btc, _ => some paidMsat
  | .fiat _, some charge => some charge
  | .fiat b, none =>
    if b.positive then
      let quotient := ceilDiv (paidMsat * b.minor) (1000 * b.sats)
      some <| if g.capFallback && paidMsat ≤ invoiceCeilingMsat g t
        then min quotient (t.claim.period + t.claim.setup) else quotient
    else none

/-- The valuation as read from the record. With neither the retained inputs nor a native charge
there is none: `LDG-39` says to "retain its evidence for native-cost reconciliation". -/
@[req "LDG-39"]
def valuePayment (g : Guards) (r : Record) (nativeCharge : Option Nat) (paidMsat : Nat) :
    Option Nat :=
  match r.terms with
  | some t => nativeCost g t nativeCharge paidMsat
  | none => nativeCharge

/-- Without an evidenced native charge or a usable basis, keep the payment unvalued. -/
@[req "LDG-39"]
theorem unusable_basis_leaves_payment_unvalued (g : Guards) (account hash : Nat) (t : Terms)
    (b : Basis) (hpair : t.pair = .fiat b) (hb : b.positive = false) (paidMsat : Nat) :
    valuePayment g ⟨account, hash, some t⟩ none paidMsat = none := by
  simp [valuePayment, nativeCost, hpair, hb]

/-- Retention changes no valuation. -/
@[req "STO-61"]
theorem retention_changes_no_valuation (g : Guards) (hs : g.inputsSurviveRetention = true)
    (r : Record) (nativeCharge : Option Nat) (paidMsat : Nat) :
    valuePayment g (afterRetention g r) nativeCharge paidMsat =
      valuePayment g r nativeCharge paidMsat := by
  simp [afterRetention, hs]

/-- With a usable basis, a payment evidenced only in BTC within the invoice ceiling is valued
after operation retention at no more than the claim-rechecked paid period plus setup fee. -/
@[req "LDG-39"]
theorem late_btc_only_payment_valued_within_the_price (g : Guards) (hc : g.capFallback = true)
    (hs : g.inputsSurviveRetention = true) (r : Record) (t : Terms) (ht : r.terms = some t)
    (hb : t.pair.hasBasis = true) (paidMsat : Nat) (hp : paidMsat ≤ invoiceCeilingMsat g t) :
    ∃ v, valuePayment g (afterRetention g r) none paidMsat = some v ∧
      v ≤ t.claim.period + t.claim.setup := by
  simp only [afterRetention, hs, if_true, valuePayment, ht, nativeCost]
  cases hpair : t.pair with
  | btc =>
    have hle := invoiceCeiling_le_price g t
    simp only [hpair, priceCeilingMsat] at hle
    exact ⟨paidMsat, rfl, Nat.le_trans hp hle⟩
  | fiat b =>
    simp only [hpair, Pair.hasBasis] at hb
    simp only [hb, hc, hp, decide_true, Bool.and_self, if_true]
    exact ⟨_, rfl, Nat.min_le_right _ _⟩

/-- The cap removes rounding excess and nothing else: a payment of exactly the converted price,
under a positive basis and caps that do not bind, is valued at the whole native price. -/
@[req "LDG-39"]
theorem full_payment_is_valued_at_the_whole_price (g : Guards) (hc : g.capFallback = true)
    (hr : g.roundOnce = true) (b : Basis) (hs : 0 < b.sats) (hm : 0 < b.minor) (p : Price)
    (cA cD : Nat)
    (hin : priceCeilingMsat g (.fiat b) p ≤ invoiceCeilingMsat g ⟨.fiat b, p, cA, cD⟩) :
    nativeCost g ⟨.fiat b, p, cA, cD⟩ none (priceCeilingMsat g (.fiat b) p) =
      some (p.period + p.setup) := by
  simp only [nativeCost, Basis.positive, hs, hm, hc, hin, decide_true, Bool.and_self, if_true,
    Option.some.injEq]
  apply Nat.min_eq_right
  apply le_ceilDiv _ _ _ (Nat.mul_pos (by decide) hs)
  simp only [priceCeilingMsat, convertedSats, hr, if_true, exactMsat]
  have h := Nat.mul_le_mul_left 1000 (le_ceilDiv_mul ((p.period + p.setup) * b.sats) b.minor hm)
  have e1 : (p.period + p.setup) * (1000 * b.sats) = 1000 * ((p.period + p.setup) * b.sats) :=
    Nat.mul_left_comm _ _ _
  have e2 : ceilDiv ((p.period + p.setup) * b.sats) b.minor * 1000 * b.minor =
      1000 * (ceilDiv ((p.period + p.setup) * b.sats) b.minor * b.minor) := by
    rw [Nat.mul_comm _ 1000, Nat.mul_assoc]
  omega

/-- How a pay-first create was resolved. -/
inductive Resolution
  | observed | absent | abandoned
  deriving DecidableEq, Repr

/-- `LDG-39` says "Debit against the original commitment." This predicate accepts an observed
resolution with its commitment still open. -/
@[req "LDG-39"]
def customerDebitAuthorized (resolution : Resolution) (commitmentOpen : Bool) : Bool :=
  match resolution with
  | .observed => commitmentOpen
  | .absent | .abandoned => false

/-- Once the commitment is released, no resolution debits the customer. -/
@[req "LDG-39"]
theorem no_customer_debit_after_release (resolution : Resolution) :
    customerDebitAuthorized resolution false = false := by
  cases resolution <;> rfl

inductive Cause
  | unrecoverableSetupFee | unrecoverableFirstUnit
  deriving DecidableEq, Repr

/-- One operator deficiency, in native minor units. -/
structure Deficiency where
  cause : Cause
  account : Nat
  hash : Nat
  nativeMinor : Nat
  deriving DecidableEq, Repr

/-- `LDG-39`: "Record each component once per provider account and invoice hash". -/
@[req "LDG-39"]
def Deficiency.sameKey (d e : Deficiency) : Bool :=
  d.cause == e.cause && d.account == e.account && d.hash == e.hash

/-- Post one component. A zero component records nothing, and neither does a component whose
cause, provider account and invoice hash are already recorded. -/
@[req "LDG-39"]
def post (ds : List Deficiency) (d : Deficiency) : List Deficiency :=
  if d.nativeMinor = 0 ∨ ds.any (·.sameKey d) = true then ds else ds ++ [d]

/-- The documented native setup portion of the total, and the remainder as the first unit. -/
@[req "LDG-39"]
def components (account hash setupPortion total : Nat) : List Deficiency :=
  [⟨.unrecoverableSetupFee, account, hash, min setupPortion total⟩,
   ⟨.unrecoverableFirstUnit, account, hash, total - setupPortion⟩]

/-- Record a valued deficiency once per invoice and provider account. Subsequent evidence leaves
the recorded split intact. -/
@[req "LDG-39"]
def recordDeficiency (g : Guards) (ds : List Deficiency) (r : Record) (nativeCharge : Option Nat)
    (setupPortion paidMsat : Nat) : List Deficiency :=
  if ds.any (fun d => d.account == r.account && d.hash == r.hash) then ds
  else
    match valuePayment g r nativeCharge paidMsat with
    | none => ds
    | some total => (components r.account r.hash setupPortion total).foldl post ds

/-- The two components are the whole valued cost, neither more nor less. -/
@[req "LDG-39"]
theorem components_total_the_valued_cost (account hash setupPortion total : Nat) :
    ((components account hash setupPortion total).map (·.nativeMinor)).sum = total := by
  simp [components]
  omega

private theorem component_absent_of_invoice_absent (ds : List Deficiency) (d : Deficiency)
    (h : ds.any (fun e => e.account == d.account && e.hash == d.hash) = false) :
    ds.any (·.sameKey d) = false := by
  apply List.any_eq_false.mpr
  intro e he
  have hkey := Bool.eq_false_iff.mpr (List.any_eq_false.mp h e he)
  simp [Deficiency.sameKey, Bool.and_assoc, hkey]

private theorem post_fresh_component (ds : List Deficiency) (d : Deficiency)
    (h : ds.any (·.sameKey d) = false) :
    post ds d = ds ++ [d].filter (fun e => e.nativeMinor != 0) := by
  by_cases hz : d.nativeMinor = 0 <;> simp [post, h, hz]

/-- The first valued recording for an invoice and provider account posts exactly the native total. -/
@[req "LDG-39"]
theorem recording_totals_the_valued_cost (g : Guards) (ds : List Deficiency) (r : Record)
    (nativeCharge : Option Nat) (setupPortion paidMsat total : Nat)
    (hfresh : ds.any (fun d => d.account == r.account && d.hash == r.hash) = false)
    (hv : valuePayment g r nativeCharge paidMsat = some total) :
    (((recordDeficiency g ds r nativeCharge setupPortion paidMsat).filter
      (fun d => d.account == r.account && d.hash == r.hash)).map (·.nativeMinor)).sum =
      total := by
  let fee : Deficiency := ⟨.unrecoverableSetupFee, r.account, r.hash, min setupPortion total⟩
  let unit : Deficiency := ⟨.unrecoverableFirstUnit, r.account, r.hash, total - setupPortion⟩
  have hfee := post_fresh_component ds fee (component_absent_of_invoice_absent ds fee hfresh)
  have hunit : (post ds fee).any (·.sameKey unit) = false := by
    have h := component_absent_of_invoice_absent ds unit hfresh
    rw [hfee, List.any_append, h]
    by_cases hz : fee.nativeMinor = 0 <;> simp [hz, Deficiency.sameKey, fee, unit]
  have hempty := List.filter_eq_nil_iff.mpr (List.any_eq_false.mp hfresh)
  simp only [recordDeficiency, hfresh, Bool.false_eq_true, if_false, hv, components,
    List.foldl_cons, List.foldl_nil]
  change (((post (post ds fee) unit).filter _).map (·.nativeMinor)).sum = total
  rw [post_fresh_component _ _ hunit, hfee]
  by_cases hf : min setupPortion total = 0 <;> by_cases hu : total - setupPortion = 0 <;>
    simp [List.filter_append, hempty, hf, hu, fee, unit] <;> omega

/-- Once a positive valuation has been recorded, replay leaves the ledger intact for any setup
portion and payment evidence. -/
@[req "LDG-39"]
theorem replay_preserves_recording (g : Guards) (ds : List Deficiency) (r : Record)
    (nativeCharge replayCharge : Option Nat) (setupPortion replaySetupPortion paidMsat
      replayPaidMsat total : Nat) (hv : valuePayment g r nativeCharge paidMsat = some total)
    (hpos : 0 < total) :
    recordDeficiency g (recordDeficiency g ds r nativeCharge setupPortion paidMsat) r replayCharge
      replaySetupPortion replayPaidMsat = recordDeficiency g ds r nativeCharge setupPortion paidMsat := by
  by_cases hrecorded : ds.any (fun d => d.account == r.account && d.hash == r.hash) = true
  · simp [recordDeficiency, hrecorded]
  · have hsum := recording_totals_the_valued_cost g ds r nativeCharge setupPortion paidMsat total
      (Bool.eq_false_iff.mpr hrecorded) hv
    have hposted : (recordDeficiency g ds r nativeCharge setupPortion paidMsat).any
        (fun d => d.account == r.account && d.hash == r.hash) = true := by
      cases h : (recordDeficiency g ds r nativeCharge setupPortion paidMsat).any
          (fun d => d.account == r.account && d.hash == r.hash)
      · have hempty := List.filter_eq_nil_iff.mpr (List.any_eq_false.mp h)
        simp [hempty] at hsum
        omega
      · rfl
    generalize recordDeficiency g ds r nativeCharge setupPortion paidMsat = posted at hposted ⊢
    simp [recordDeficiency, hposted]

/-- Recording the same payment again — a replay, or evidence that arrives a second time — changes
nothing. -/
@[req "LDG-39"]
theorem recording_is_idempotent (g : Guards) (ds : List Deficiency) (r : Record)
    (nativeCharge : Option Nat) (setupPortion paidMsat : Nat) :
    recordDeficiency g (recordDeficiency g ds r nativeCharge setupPortion paidMsat) r nativeCharge
      setupPortion paidMsat = recordDeficiency g ds r nativeCharge setupPortion paidMsat := by
  cases hv : valuePayment g r nativeCharge paidMsat with
  | none => simp [recordDeficiency, hv]
  | some total =>
    rcases Nat.eq_zero_or_pos total with rfl | hpos
    · simp [recordDeficiency, hv, components, post]
    · exact replay_preserves_recording g ds r nativeCharge nativeCharge setupPortion setupPortion
        paidMsat paidMsat total hv hpos

/-- No two records share a cause, provider account and invoice hash, whatever is posted. -/
@[req "LDG-39"]
theorem one_record_per_cause_account_and_hash (ds : List Deficiency) (d : Deficiency)
    (h : ds.Pairwise fun a b => a.sameKey b = false) :
    (post ds d).Pairwise fun a b => a.sameKey b = false := by
  unfold post
  split
  · exact h
  · rename_i hn
    rw [List.pairwise_append]
    refine ⟨h, List.pairwise_singleton _ _, ?_⟩
    intro a ha b hb
    rw [List.mem_singleton] at hb
    subst hb
    have hany : ds.any (·.sameKey b) = false := by
      cases hv : ds.any (·.sameKey b)
      · rfl
      · exact absurd (Or.inr hv) hn
    exact Bool.eq_false_iff.mpr (List.any_eq_false.mp hany a ha)

/-! ## Traffic terms at sale and at claim (`PRV-13b`, `PRV-44`, `OPS-43`) -/

/-- Traffic bound cases (`PRV-13b`, `PRV-44`). -/
inductive TrafficBound
  | undeclared
  | unlimited
  | allowance (allowanceBytes headroomBytes : Nat)
  | throttledNoOverageGb (gb : Nat)
  deriving DecidableEq, Repr

/-- One dated record of an offer's traffic terms: the throttle threshold it states, and whether
those terms bill overage or post-pay traffic. -/
structure Evidence where
  offer : Nat
  observedOn : Nat
  thresholdGb : Nat
  billedOverage : Bool
  deriving DecidableEq, Repr

/-- A record for this offer dated no later than today. `OPS-43` says "Date bounds MUST resolve
against provider-local today at the time of the check." -/
@[req "OPS-43"]
def Evidence.applies (e : Evidence) (offer today : Nat) : Bool :=
  e.offer == offer && e.observedOn ≤ today

/-- The record shows the terms "throttle bandwidth above the stated threshold without billed
overage or post-pay traffic charges". -/
@[req "PRV-13b"]
def Evidence.supports (e : Evidence) (gb : Nat) : Bool :=
  e.thresholdGb == gb && !e.billedOverage

/-- `PRV-13b`'s dated evidence of "the terms in force for that offer": a supporting record that no
record of the same day or later contradicts. Without `termsInForce` any supporting record dated
no later than today is enough, however old. -/
@[req "PRV-13b"]
def throttleEvidenced (g : Guards) (offer today gb : Nat) (evidence : List Evidence) : Bool :=
  evidence.any fun e =>
    e.applies offer today && e.supports gb &&
      (!g.termsInForce ||
        evidence.all fun f =>
          !f.applies offer today || f.observedOn < e.observedOn || f.supports gb)

/-- `PRV-13b` says "An offer with no declared traffic bound MUST NOT be sold."
`PRV-13b` says "An offer with `traffic_bound: unlimited` is sellable on this dimension."
The allowance branch reads `liveGate`. The throttle branch checks the threshold and
`throttleEvidenced`. -/
@[req "PRV-13b"]
def trafficSellable (g : Guards) (offer today : Nat) (evidence : List Evidence) (liveGate : Bool) :
    TrafficBound → Bool
  | .undeclared => false
  | .unlimited => true
  | .allowance _ _ => liveGate
  | .throttledNoOverageGb gb => 0 < gb && throttleEvidenced g offer today gb evidence

/-- The provider requests a claim makes. -/
inductive Request
  | listOffers | keyUpload | order
  deriving DecidableEq, Repr

def Request.mutates : Request → Bool
  | .listOffers => false
  | .keyUpload | .order => true

/-- `OPS-43` says "before any provider mutation, the worker MUST re-test the create's named offer
for sale". `claim` passes `atClaim` to `trafficSellable`. A refusal leaves the List offers read
as the only request. -/
@[req "OPS-43"]
def claim (g : Guards) (offer today : Nat) (evidence : List Evidence) (liveGate : Bool)
    (atClaim : TrafficBound) : List Request :=
  if trafficSellable g offer today evidence liveGate atClaim then [.listOffers, .keyUpload, .order]
  else [.listOffers]

/-- A record that contradicts the throttle, dated no earlier than every record supporting it,
defeats them all: an older clean record cannot stand in for newer terms that bill overage. -/
@[req "PRV-13b"]
theorem newer_contrary_evidence_defeats_older (g : Guards) (hg : g.termsInForce = true)
    (offer today gb : Nat) (evidence : List Evidence) (f : Evidence) (hf : f ∈ evidence)
    (ha : f.applies offer today = true) (hn : f.supports gb = false)
    (hnew : ∀ e ∈ evidence, e.applies offer today = true → e.supports gb = true →
      e.observedOn ≤ f.observedOn) :
    throttleEvidenced g offer today gb evidence = false := by
  cases hv : throttleEvidenced g offer today gb evidence
  · rfl
  · exfalso
    simp only [throttleEvidenced, hg, Bool.not_true, Bool.false_or, List.any_eq_true,
      List.all_eq_true, Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq] at hv
    obtain ⟨e, he, ⟨hea, hes⟩, hall⟩ := hv
    have hle := hnew e he hea hes
    rcases hall f hf with (h | h) | h
    · simp [ha] at h
    · omega
    · simp [hn] at h

/-- A record dated after today is not yet in force. -/
@[req "PRV-13b"]
theorem future_dated_evidence_supplies_nothing (g : Guards) (offer today gb : Nat)
    (evidence : List Evidence) (h : ∀ e ∈ evidence, today < e.observedOn) :
    throttleEvidenced g offer today gb evidence = false := by
  cases hv : throttleEvidenced g offer today gb evidence
  · rfl
  · exfalso
    simp only [throttleEvidenced, Evidence.applies, List.any_eq_true, Bool.and_eq_true,
      decide_eq_true_eq] at hv
    obtain ⟨e, he, ⟨⟨-, hd⟩, -⟩, -⟩ := hv
    have := h e he
    omega

/-- The terms in force evidence one threshold at a time. -/
@[req "PRV-13b"]
theorem one_threshold_in_force (g : Guards) (hg : g.termsInForce = true) (offer today a b : Nat)
    (evidence : List Evidence) (ha : throttleEvidenced g offer today a evidence = true)
    (hb : throttleEvidenced g offer today b evidence = true) : a = b := by
  simp only [throttleEvidenced, hg, Bool.not_true, Bool.false_or, List.any_eq_true,
    List.all_eq_true, Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq] at ha hb
  obtain ⟨e, he, ⟨hea, hes⟩, halle⟩ := ha
  obtain ⟨f, hf, ⟨hfa, hfs⟩, hallf⟩ := hb
  simp only [Evidence.supports, Bool.and_eq_true, beq_iff_eq] at hes hfs
  rcases halle f hf with (h | h) | h
  · simp [hfa] at h
  · rcases hallf e he with (h' | h') | h'
    · simp [hea] at h'
    · omega
    · simp only [Evidence.supports, Bool.and_eq_true, beq_iff_eq] at h'
      omega
  · simp only [Evidence.supports, Bool.and_eq_true, beq_iff_eq] at h
    omega

/-- A refused claim sends no request that mutates the provider. -/
@[req "OPS-43"]
theorem refused_claim_mutates_nothing (g : Guards) (offer today : Nat) (evidence : List Evidence)
    (liveGate : Bool) (atClaim : TrafficBound)
    (h : trafficSellable g offer today evidence liveGate atClaim = false) :
    (claim g offer today evidence liveGate atClaim).any Request.mutates = false := by
  simp [claim, h, Request.mutates]

/-- With the same evidence and a false live allowance gate, a changed bound other than
`unlimited` leaves an offer admitted on a throttle bound with no mutating request at claim
(`OPS-43`, `pv-eijz`). `PRV-13b` says "An offer with `traffic_bound: unlimited` is sellable on
this dimension." -/
@[req "OPS-43"]
theorem changed_bound_at_claim_is_refused (g : Guards) (hg : g.termsInForce = true)
    (offer today gb : Nat) (evidence : List Evidence) (atClaim : TrafficBound)
    (hacc : trafficSellable g offer today evidence false (.throttledNoOverageGb gb) = true)
    (hne : atClaim ≠ .throttledNoOverageGb gb) (hu : atClaim ≠ .unlimited) :
    (claim g offer today evidence false atClaim).any Request.mutates = false := by
  apply refused_claim_mutates_nothing
  cases atClaim with
  | undeclared => rfl
  | unlimited => exact absurd rfl hu
  | allowance _ _ => rfl
  | throttledNoOverageGb c =>
    cases hv : trafficSellable g offer today evidence false (.throttledNoOverageGb c)
    · rfl
    · exfalso
      simp only [trafficSellable, Bool.and_eq_true] at hacc hv
      exact hne (by rw [one_threshold_in_force g hg offer today c gb evidence hv.2 hacc.2])

/-- Terms that change before claim refuse the order: a contrary record that comes into force by
the claim's day stops a create admitted on the earlier evidence. -/
@[req "OPS-43"]
theorem adverse_terms_before_claim_refuse (g : Guards) (hg : g.termsInForce = true)
    (offer claimDay gb : Nat) (evidence : List Evidence) (liveGate : Bool) (f : Evidence)
    (hf : f ∈ evidence) (ha : f.applies offer claimDay = true) (hn : f.supports gb = false)
    (hnew : ∀ e ∈ evidence, e.applies offer claimDay = true → e.supports gb = true →
      e.observedOn ≤ f.observedOn) :
    (claim g offer claimDay evidence liveGate (.throttledNoOverageGb gb)).any Request.mutates =
      false := by
  apply refused_claim_mutates_nothing
  simp [trafficSellable, newer_contrary_evidence_defeats_older g hg offer claimDay gb evidence f
    hf ha hn hnew]

end Provisiond.PayFirstPilot
