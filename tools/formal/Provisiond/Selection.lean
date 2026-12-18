import Provisiond.Admission
import Provisiond.Claim
import Provisiond.Ledger
/-! `API-69`: a create that names no provider account is placed, at admission, on one of the
provider accounts assigned to the caller's tenant (`ADR-0055`).

One `State` is one create request under one idempotency key: the tenant's ledger, the operation
stored under the key, and the provider accounts on which an order for it has landed. A fresh
key is a fresh `State` on the same ledger. `select` is the rule for a request that names no
account; `named` is the path of one that does, written without the guards so that no rule of
the selector reaches it.

The commitment is `Provisiond.Ledger`'s: admission opens it with that module's serialized open
and a rejected create closes it with that module's close, under whatever ledger rules the
caller supplies. An account's status is `Provisiond.AccountStatus`'s and a listing's age is
compared by `Provisiond.Admission.listingStale`.

`failover` is a step the operation does not have. It stands for any path that would place an
admitted create again, whether a timer, a restart or a resolution, and the model carries it to
state what `blockAmbiguousReselect` forbids.

What the model omits: pricing, so an offer's required commitment is given and an account the
snapshot cannot price does not appear; the byte order of account identifiers, which are
numbers here; the rest of `API-7`'s tail on the chosen account, which is
`Provisiond.Admission.createAdmission`'s; the claim, the restart and the resolution of an
ordered create (`Provisiond.Claim`, `Provisiond.Restore`, `Provisiond.Reconcile`); delivery;
and every request under another key. The provider's answer enters as an event: what it applied
and what it replied are its own facts. -/

namespace Provisiond.Selection

/-- See `Provisiond.Witnesses` for the guard witnesses.

* `requireAssigned` (`API-17b`, `DOM-3`): "the caller's tenant holds an assignment to it".
* `requireHealthy` (`WIR-29`, `SEC-46`): the account's status is `healthy`.
* `requireAllowOrders` (`DOM-16`): the descriptor "declares the ordering capability matching
  that offer's kind".
* `requireFreshSellable` (`API-7`, `OVR-19`): the stored listing is within the offer-listing age
  and holds the offer, sellable.
* `blockAmbiguousReselect` (`ADR-0014`): "Once admitted, the create is bound to its chosen
  account for the operation's life."
* `oneCommitmentPerRequest` (`API-11`): "A re-send under the same key returns the stored
  operation". -/
structure Guards where
  requireAssigned : Bool
  requireHealthy : Bool
  requireAllowOrders : Bool
  requireFreshSellable : Bool
  blockAmbiguousReselect : Bool
  oneCommitmentPerRequest : Bool
  deriving DecidableEq, Repr

/-- The rules as they stand. One field per line: `ci.yml`'s controls flip one each. -/
@[req "API-69"]
def current : Guards := {
    requireAssigned := true,
    requireHealthy := true,
    requireAllowOrders := true,
    requireFreshSellable := true,
    blockAmbiguousReselect := true,
    oneCommitmentPerRequest := true }

/-- One provider account as the admitting snapshot shows it to one request: whether the caller's
tenant is assigned to it, its status, whether its descriptor declares the ordering capability for
the offer's kind, the age of its stored listing, and the required commitment in satoshis of the
named offer where that listing holds it sellable. -/
structure Account where
  id : Nat
  assigned : Bool
  status : AccountStatus.Status
  allowOrders : Bool
  listingAge : Nat
  offer : Option Nat
  deriving DecidableEq, Repr

/-- The commitment the create would open on the account. An account whose listing does not hold
the offer has no price; a rule that admits it anyway prices it at nothing. -/
def Account.price (a : Account) : Nat := a.offer.getD 0

/-- `API-69`: "A provider account is eligible only where all four of these hold in that
snapshot". -/
@[req "API-69"]
def eligible (g : Guards) (limit : Nat) (a : Account) : Bool :=
  (!g.requireAssigned || a.assigned) &&
    (!g.requireHealthy || a.status == .healthy) &&
    (!g.requireAllowOrders || a.allowOrders) &&
    (!g.requireFreshSellable || (!Admission.listingStale a.listingAge limit && a.offer.isSome))

/-- `API-69`'s order: the lower required commitment, then the lower account identifier. -/
def precedes (a b : Account) : Bool :=
  decide (a.price < b.price) || (a.price == b.price && decide (a.id ≤ b.id))

/-- The account no other of the list precedes. -/
def first : List Account → Option Account
  | [] => none
  | a :: rest =>
    match first rest with
    | none => some a
    | some b => some (if precedes a b then a else b)

/-- `API-69`: "Among the eligible provider accounts the deployment MUST choose the one with the
lowest required commitment in satoshis". -/
@[req "API-69"]
def select (g : Guards) (limit : Nat) (accounts : List Account) : Option Account :=
  first (accounts.filter (eligible g limit))

/-- `API-69`: "A create that names its provider account never reaches the selector." The named
account is admitted or refused on its own row. The conditions are written out, not taken from
`Guards`: the assignment is `API-17b`'s, the status `WIR-29`'s, and the capability, the listing
age and the sale `API-7`'s. -/
@[req "API-69"]
def named (limit : Nat) (account : Nat) (accounts : List Account) : Option Account :=
  (accounts.find? (·.id == account)).filter fun a =>
    a.assigned && a.status == .healthy && a.allowOrders &&
      !Admission.listingStale a.listingAge limit && a.offer.isSome

/-- The account a request is placed on, or none where it is refused. -/
@[req "API-69"]
def place (g : Guards) (limit : Nat) (name : Option Nat) (accounts : List Account) :
    Option Account :=
  match name with
  | some account => named limit account accounts
  | none => select g limit accounts

/-- The operation stored under the request's key: the account it is bound to, its status, whether
the provider accepted its order, and the slot of its commitment in the tenant's ledger. -/
structure Placement where
  account : Nat
  status : Claim.Status
  accepted : Bool
  commitment : Nat
  deriving DecidableEq, Repr

/-- The two states in which an order for the create may exist at its account. -/
def Placement.ambiguous (p : Placement) : Bool :=
  p.accepted || p.status == .needsReconciliation

structure State where
  /-- The tenant's ledger and commitments (`LDG-9`). -/
  balances : Ledger.Balances
  /-- The operation stored under the request's key, once admitted. -/
  placement : Option Placement
  /-- The provider's record: each account on which an order for this request landed. -/
  orders : List Nat
  deriving DecidableEq, Repr

/-- A request not yet sent, against the given ledger. -/
def State.fresh (b : Ledger.Balances) : State := ⟨b, none, []⟩

inductive Event
  /-- The request arrives under its key, naming an account or none, against the snapshot's
  accounts and the offer-listing age. -/
  | admit (name : Option Nat) (accounts : List Account) (limit : Nat)
  /-- The worker's one order request at the bound account, and what the provider did with it. -/
  | order (outcome : ProviderOutcome)
  /-- Something other than the caller tries to place the admitted create again. -/
  | failover (accounts : List Account) (limit : Nat)
  deriving DecidableEq, Repr

/-- One event.

* `admit`: `API-69` says "A re-send under the same key returns the stored operation". Otherwise
  the request is placed, and its commitment opened by `Provisiond.Ledger.step`, which admits it
  only where the balance funds it (`LDG-9`, `LDG-35`). A refusal leaves the state as it was.
* `order`: sent once, for a create still `queued`. A request that never left or that the provider
  rejected settles `failed` and closes the commitment (`OPS-11`, `LDG-32`); an accepted one is
  `running`; a lost reply is `needs_reconciliation` with the commitment kept. The provider's
  record follows what it applied, the status follows what it replied.
* `failover`: under `blockAmbiguousReselect` nothing. Without it a create whose order may exist
  is selected again over the other accounts and ordered there. -/
@[req "API-69"]
def step (g : Guards) (lg : Ledger.Guards) (s : State) : Event → State
  | .admit name accounts limit =>
    if g.oneCommitmentPerRequest && s.placement.isSome then s
    else
      match place g limit name accounts with
      | none => s
      | some a =>
        let opened := Ledger.step lg s.balances (.openCommitment a.price)
        if opened.commitments.length = s.balances.commitments.length then s
        else
          { s with
            balances := opened,
            placement := some ⟨a.id, .queued, false, s.balances.commitments.length⟩ }
  | .order outcome =>
    match s.placement with
    | none => s
    | some p =>
      if p.status = .queued ∧ p.accepted = false then
        let released := Ledger.step lg s.balances (.closeCommitment p.commitment)
        match outcome with
        | .notDispatched =>
          { s with balances := released, placement := some { p with status := .failed } }
        | .dispatched applied reply =>
          let orders := if applied then s.orders ++ [p.account] else s.orders
          match reply with
          | some true =>
            { s with
              placement := some { p with status := .running, accepted := true },
              orders := orders }
          | some false =>
            { s with
              balances := released,
              placement := some { p with status := .failed },
              orders := orders }
          | none =>
            { s with placement := some { p with status := .needsReconciliation }, orders := orders }
      else s
  | .failover accounts limit =>
    match s.placement with
    | none => s
    | some p =>
      if p.ambiguous && !g.blockAmbiguousReselect then
        match select g limit (accounts.filter (·.id != p.account)) with
        | none => s
        | some a =>
          { s with placement := some { p with account := a.id }, orders := s.orders ++ [a.id] }
      else s

@[req "API-69"]
def run (g : Guards) (lg : Ledger.Guards) (s : State) (events : List Event) : State :=
  events.foldl (step g lg) s

theorem first_mem {accounts : List Account} {a : Account} (h : first accounts = some a) :
    a ∈ accounts := by
  induction accounts generalizing a with
  | nil => simp [first] at h
  | cons x rest ih =>
    simp only [first] at h
    cases hr : first rest with
    | none =>
      simp only [hr, Option.some.injEq] at h
      exact h ▸ List.mem_cons_self
    | some b =>
      simp only [hr, Option.some.injEq] at h
      cases hp : precedes x b
      · simp only [hp, Bool.false_eq_true, if_false] at h
        exact h ▸ List.mem_cons_of_mem _ (ih hr)
      · simp only [hp, if_true] at h
        exact h ▸ List.mem_cons_self

theorem first_none {accounts : List Account} (h : first accounts = none) : accounts = [] := by
  cases accounts with
  | nil => rfl
  | cons x rest =>
    simp only [first] at h
    cases hr : first rest <;> simp [hr] at h

/-- A chosen account is one of the snapshot's and passed the eligibility test. -/
theorem select_mem {g : Guards} {limit : Nat} {accounts : List Account} {a : Account}
    (h : select g limit accounts = some a) : a ∈ accounts ∧ eligible g limit a = true := by
  have hm := first_mem h
  simp only [List.mem_filter] at hm
  exact hm

/-- `API-69`: "a tenant is never placed on a provider account it is not assigned to". Under the
assignment rule, whatever the other rules, the account the selector returns is one of the
snapshot's and the caller's tenant holds an assignment to it. -/
@[req "API-17b"]
theorem unassigned_account_never_chosen (g : Guards) (ha : g.requireAssigned = true)
    (limit : Nat) (accounts : List Account) (a : Account)
    (h : select g limit accounts = some a) : a ∈ accounts ∧ a.assigned = true := by
  obtain ⟨hm, he⟩ := select_mem h
  refine ⟨hm, ?_⟩
  simp only [eligible, ha, Bool.not_true, Bool.false_or, Bool.and_eq_true] at he
  exact he.1.1.1

/-- `API-69`: "A provider account is eligible only where all four of these hold in that
snapshot". The chosen account is assigned, `healthy`, declares the ordering capability, and has
a listing no older than the offer-listing age that holds the offer. -/
@[req "API-69"]
theorem select_only_eligible (g : Guards) (ha : g.requireAssigned = true)
    (hh : g.requireHealthy = true) (ho : g.requireAllowOrders = true)
    (hf : g.requireFreshSellable = true) (limit : Nat) (accounts : List Account) (a : Account)
    (h : select g limit accounts = some a) :
    a ∈ accounts ∧ a.assigned = true ∧ a.status = .healthy ∧ a.allowOrders = true ∧
      a.listingAge ≤ limit ∧ a.offer.isSome = true := by
  obtain ⟨hm, he⟩ := select_mem h
  simp only [eligible, ha, hh, ho, hf, Bool.not_true, Bool.false_or, Bool.and_eq_true,
    Bool.not_eq_true', beq_iff_eq] at he
  obtain ⟨⟨⟨h1, h2⟩, h3⟩, h4, h5⟩ := he
  refine ⟨hm, h1, h2, h3, ?_, h5⟩
  simp only [Admission.listingStale, decide_eq_false_iff_not] at h4
  omega

/-- `API-69`: "No eligible provider account is a refusal that commits nothing." Where no account
of the snapshot is eligible, the selector returns none and the admission leaves the ledger, its
commitments, the stored operation and the provider's record as they were. -/
@[req "API-69"]
theorem none_eligible_refuses_without_commitment (g : Guards) (lg : Ledger.Guards) (s : State)
    (limit : Nat) (accounts : List Account) (h : ∀ a ∈ accounts, eligible g limit a = false) :
    select g limit accounts = none ∧ step g lg s (.admit none accounts limit) = s := by
  have hs : select g limit accounts = none := by
    cases hc : select g limit accounts with
    | none => rfl
    | some a =>
      obtain ⟨hm, he⟩ := select_mem hc
      rw [h a hm] at he
      cases he
  refine ⟨hs, ?_⟩
  simp only [step, place, hs]
  split <;> rfl

/-- `API-69`: "A create that names its provider account never reaches the selector." Its
placement and its admission are the same under every setting of the selector's rules, and
equal `named`'s verdict on the named account's own row. `oneCommitmentPerRequest` is the replay
rule and is not the selector's. -/
@[req "API-69"]
theorem named_account_unchanged (g g' : Guards)
    (hk : g.oneCommitmentPerRequest = g'.oneCommitmentPerRequest) (lg : Ledger.Guards)
    (s : State) (limit account : Nat) (accounts : List Account) :
    place g limit (some account) accounts = named limit account accounts ∧
      step g lg s (.admit (some account) accounts limit) =
        step g' lg s (.admit (some account) accounts limit) := by
  refine ⟨rfl, ?_⟩
  simp only [step, place, hk]

theorem open_appends (lg : Ledger.Guards) (b : Ledger.Balances) (n : Int) :
    (Ledger.step lg b (.openCommitment n)).commitments = b.commitments ∨
      (Ledger.step lg b (.openCommitment n)).commitments = b.commitments ++ [some n] := by
  simp only [Ledger.step]
  repeat' split
  all_goals simp

theorem change_length (cs : Ledger.Commitments) (i : Nat) (f : Int → Option Int) :
    (Ledger.Commitments.change cs i f).length = cs.length := by
  induction cs generalizing i with
  | nil => rfl
  | cons x xs ih =>
    cases i with
    | zero => rfl
    | succ i => simp [Ledger.Commitments.change, ih]

theorem close_length (lg : Ledger.Guards) (b : Ledger.Balances) (i : Nat) :
    (Ledger.step lg b (.closeCommitment i)).commitments.length = b.commitments.length := by
  simp only [Ledger.step]
  split
  · split
    · exact change_length _ _ _
    · simp
  · rfl

/-- What `one_commitment_per_request` keeps: no stored operation and the ledger untouched, or a
stored operation and exactly one commitment more than the ledger began with. -/
def OneOpened (b : Ledger.Balances) (s : State) : Prop :=
  (s.placement = none ∧ s.balances = b) ∨
    (s.placement.isSome = true ∧ s.balances.commitments.length = b.commitments.length + 1)

theorem step_one_opened (g : Guards) (ho : g.oneCommitmentPerRequest = true)
    (lg : Ledger.Guards) (b : Ledger.Balances) (s : State) (e : Event) (h : OneOpened b s) :
    OneOpened b (step g lg s e) := by
  cases e with
  | admit name accounts limit =>
    simp only [step, ho, Bool.true_and]
    split
    · exact h
    · rename_i hnone
      split
      · exact h
      · rename_i a _
        split
        · exact h
        · rename_i hlen
          rcases h with ⟨_, hb⟩ | ⟨hsome, _⟩
          · refine Or.inr ⟨rfl, ?_⟩
            rcases open_appends lg s.balances a.price with hsame | happ
            · rw [hsame] at hlen
              exact absurd rfl hlen
            · rw [happ, hb]
              simp
          · exact absurd hsome hnone
  | order outcome =>
    simp only [step]
    split
    · exact h
    · rename_i p hp
      rcases h with ⟨hnone, _⟩ | ⟨_, hlen⟩
      · rw [hp] at hnone
        cases hnone
      · split
        · have hclose := close_length lg s.balances p.commitment
          split
          · exact Or.inr ⟨rfl, by rw [← hlen]; exact hclose⟩
          · split
            · exact Or.inr ⟨rfl, hlen⟩
            · exact Or.inr ⟨rfl, by rw [← hlen]; exact hclose⟩
            · exact Or.inr ⟨rfl, hlen⟩
        · exact Or.inr ⟨by rw [hp]; rfl, hlen⟩
  | failover accounts limit =>
    simp only [step]
    split
    · exact h
    · rename_i p hp
      rcases h with ⟨hnone, _⟩ | ⟨_, hlen⟩
      · rw [hp] at hnone
        cases hnone
      · split
        · split
          · exact Or.inr ⟨by rw [hp]; rfl, hlen⟩
          · exact Or.inr ⟨rfl, hlen⟩
        · exact Or.inr ⟨by rw [hp]; rfl, hlen⟩

/-- `API-69`: "One request, one commitment, one provider account." Under the replay rule,
whatever the ledger's rules and through every sequence of sends, replays, order answers and
failover steps, a request with no stored operation has left the ledger untouched, and one with a
stored operation has opened exactly one commitment. -/
@[req "API-69"]
theorem one_commitment_per_request (g : Guards) (ho : g.oneCommitmentPerRequest = true)
    (lg : Ledger.Guards) (b : Ledger.Balances) (events : List Event) :
    let s := run g lg (State.fresh b) events
    (s.placement = none → s.balances = b) ∧
      (s.placement.isSome = true →
        s.balances.commitments.length = b.commitments.length + 1) := by
  suffices key : ∀ (events : List Event) (s : State), OneOpened b s →
      OneOpened b (run g lg s events) by
    intro s
    have hs : OneOpened b s := key events (State.fresh b) (Or.inl ⟨rfl, rfl⟩)
    refine ⟨fun hnone => ?_, fun hsome => ?_⟩
    · rcases hs with ⟨_, hb⟩ | ⟨hsome, _⟩
      · exact hb
      · rw [hnone] at hsome
        cases hsome
    · rcases hs with ⟨hnone, _⟩ | ⟨_, hlen⟩
      · rw [hnone] at hsome
        cases hsome
      · exact hlen
  intro events
  induction events with
  | nil => intro s h; exact h
  | cons e rest ih => intro s h; exact ih _ (step_one_opened g ho lg b s e h)

/-- `API-69`: "Once admitted, the create is bound to its chosen account for the operation's
life." Under the replay rule and the block, a create the provider accepted, or one in
`needs_reconciliation`, is left exactly as it was by every event: a replay returns it, no
second order is sent, and a failover step selects nothing, however eligible the accounts it is
offered. -/
@[req "API-69"]
theorem ambiguous_never_reselects (g : Guards) (hb : g.blockAmbiguousReselect = true)
    (ho : g.oneCommitmentPerRequest = true) (lg : Ledger.Guards) (s : State) (p : Placement)
    (hp : s.placement = some p)
    (ha : p.accepted = true ∨ p.status = .needsReconciliation) (e : Event) :
    step g lg s e = s := by
  cases e with
  | admit name accounts limit => simp [step, ho, hp]
  | order outcome =>
    have hq : ¬(p.status = .queued ∧ p.accepted = false) := by
      rintro ⟨hs, hacc⟩
      rcases ha with h | h
      · rw [h] at hacc
        cases hacc
      · rw [h] at hs
        cases hs
    simp [step, hp, hq]
  | failover accounts limit => simp [step, hp, hb]

/-- What `one_order_per_request` keeps: the provider holds no order for the request, or holds
one, at the account the stored operation is bound to, and that operation is no longer
`queued`. -/
def OneOrder (s : State) : Prop :=
  s.orders = [] ∨ ∃ p, s.placement = some p ∧ p.status ≠ .queued ∧ s.orders = [p.account]

theorem step_one_order (g : Guards) (hb : g.blockAmbiguousReselect = true)
    (ho : g.oneCommitmentPerRequest = true) (lg : Ledger.Guards) (s : State) (e : Event)
    (h : OneOrder s) : OneOrder (step g lg s e) := by
  cases e with
  | admit name accounts limit =>
    simp only [step, ho, Bool.true_and]
    split
    · exact h
    · rename_i hnone
      have hempty : s.orders = [] := by
        rcases h with h | ⟨p, hp, _⟩
        · exact h
        · rw [hp] at hnone
          exact absurd rfl hnone
      split
      · exact h
      · split
        · exact h
        · exact Or.inl hempty
  | order outcome =>
    simp only [step]
    split
    · exact h
    · rename_i p hp
      split
      · rename_i hq
        have hempty : s.orders = [] := by
          rcases h with h | ⟨p', hp', hne, _⟩
          · exact h
          · rw [hp] at hp'
            cases hp'
            exact absurd hq.1 hne
        split
        · exact Or.inl hempty
        · rename_i applied reply
          cases applied <;> split <;>
            first
              | exact Or.inl hempty
              | exact Or.inr ⟨_, rfl, by simp, by simp [hempty]⟩
      · exact h
  | failover accounts limit =>
    simp only [step, hb, Bool.not_true, Bool.and_false, Bool.false_eq_true, if_false]
    split <;> exact h

/-- `API-69`: "No claim, restart, restore, reconciliation or resolution selects again or places
the order on another account". Under the replay rule and the block, through every sequence of
sends, replays, order answers and failover steps, the provider's record holds at most one
order for the request, and it is at the account the stored operation is bound to. -/
@[req "API-69"]
theorem one_order_per_request (g : Guards) (hb : g.blockAmbiguousReselect = true)
    (ho : g.oneCommitmentPerRequest = true) (lg : Ledger.Guards) (b : Ledger.Balances)
    (events : List Event) :
    let s := run g lg (State.fresh b) events
    s.orders.length ≤ 1 ∧ ∀ p, s.placement = some p → ∀ o ∈ s.orders, o = p.account := by
  suffices key : ∀ (events : List Event) (s : State), OneOrder s →
      OneOrder (run g lg s events) by
    intro s
    have hs : OneOrder s := key events (State.fresh b) (Or.inl rfl)
    rcases hs with hempty | ⟨p, hp, _, horders⟩
    · exact ⟨by simp [hempty], fun _ _ o ho => by simp [hempty] at ho⟩
    · refine ⟨by simp [horders], fun p' hp' o ho => ?_⟩
      rw [hp] at hp'
      cases hp'
      simpa [horders] using ho
  intro events
  induction events with
  | nil => intro s h; exact h
  | cons e rest ih => intro s h; exact ih _ (step_one_order g hb ho lg s e h)

end Provisiond.Selection
