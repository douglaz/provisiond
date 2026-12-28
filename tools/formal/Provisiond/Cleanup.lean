import Provisiond.Reconcile
import Provisiond.Rescue
/-! Orphan cleanup on one provider account: which resources `OPS-32`'s sweep deletes, which it
keeps and which it reports (`PRV-9`, `OPS-32`, `ADR-0056`).

The sweep lists the account and gives each resource a verdict from the store. A temporary key
carries an operation id as its provider-side name or tag (`PRV-9`). `PRV-9` says "The sweep reads
ownership from the store and never from a key's name". A key is deleted only when the store binds
that registration to the operation its tag names (`storedOwner`), that operation has settled or its
row has vanished, and no machine it produced still reads `provisioning` (`keyEligible`). A key the
store does not bind is reported and kept, even where its tag names an operation the store holds, and
so is a key whose name carries no operation id. So is a billable resource that no `machines` row records: `OPS-32` says an
unrecorded machine "is reported to the operator". The binding is to a registration, not to a public
key: `Key.id` is the registration and `Key.fingerprint` its public key's fingerprint, which a later
registration of the same public key shares. Only the first binds.

The guards are `Guards.ownershipFromStore` and `Guards.completePassDeletes`. Without the first the
sweep keys on the name alone: a key another party registered under an operation id's shape counts
as one whose row has vanished, and one carrying a held operation's tag as that operation's own. Without the second an interrupted pass queues what it saw
and leaves earlier deletions queued. `Provisiond.Witnesses` holds each pair. Every theorem here
that depends on a guard takes it as a hypothesis.

Passes reuse `Provisiond.Reconcile`. `World.knowledge` is one recorded machine's absence knowledge,
and each pass applies `Reconcile.step`'s sweep to it, so `incomplete_pass_proves_nothing` composes
`Reconcile.interrupted_pass_records_nothing`. `OPS-32` says "Only a complete account pass deletes a
key". A complete pass reads `World.provider`, the provider's fact, and an interrupted one reads only
what it saw before it yielded. `Event.delete` carries out a queued deletion, and only a complete
pass queues one, so a deletion follows the complete pass that queued it until another pass runs. A
complete pass rebuilds the queue from its listing, so a key it no longer lists is no longer queued.

One account, one engine. What the model omits: the store changing between a pass and its
deletions (an operation settling, retention, an observation that clears `provisioning`), which
the next pass reads; the provider's fingerprint namespace and `ADR-0040`'s race with a second
deleter, which `PRV-9`'s one-deleter rule excludes; how an operation-id `correlator_value` links a
machine to its operation, which `MachineRow.producer` stands for; images, attachments and every
resource kind the configured driver cannot create; the operator's handling of a report; and the
pre-acceptance deletion a driver makes of a key its own operation registered. `outcomes` is the
sweep's record of a completed deletion; the specification names no table for it.
`Provisiond.Rescue.Session.keyEligible` is the single-operation form of the same eligibility;
`eligibility_agrees_with_rescue` ties the two. -/

namespace Provisiond.Cleanup

open Reconcile (Candidate)

/-- An operation's id, as the store holds it and as a temporary key's provider-side name or tag
carries it (`PRV-9`). -/
structure OperationId where n : Nat deriving DecidableEq, Repr

/-- An `operations` row as the sweep reads it: its id, whether it has settled, and the key
registrations it records by the identifier the provider gave each, among "any provider-side
identifiers that were created" (`05-persistence.md`'s `request_summary`). A fingerprint it records
names a public key, not a registration, and is not among them. -/
structure OpRow where
  id      : OperationId
  settled : Bool
  keys    : List Nat
  deriving DecidableEq, Repr

/-- A retained `machines` row: the machine's identity at the provider, the operation that produced
it where its `correlator_value` is an operation id (`PRV-9`), whether it still reads
`provisioning`, and on Robot the per-order key's fingerprint its `correlator_value` records
(`PRV-26`), which binds no registration and records no producer, so `producer` is `none` there. -/
structure MachineRow where
  candidate             : Candidate
  producer              : Option OperationId
  provisioning          : Bool
  correlatorFingerprint : Option Nat
  deriving DecidableEq, Repr

/-- What the store holds for the account: operation rows still present and retained machine
rows, which `STO-14`'s retention does not reach. -/
structure Store where
  ops      : List OpRow
  machines : List MachineRow
  deriving DecidableEq, Repr

/-- A registered key resource. `id` is the registration: no other registration has it, including a
later one of the same public key. `fingerprint` is the public key's, which such a later registration
shares. `tag` is the operation id its provider-side name or tag carries, `none` where the name has
no operation id's shape. -/
structure Key where
  id          : Nat
  fingerprint : Nat
  tag         : Option OperationId
  deriving DecidableEq, Repr

/-- A resource the account listing returns. -/
inductive Resource
  | key (k : Key)
  /-- A billable resource, identified as `OPS-32` identifies a machine, by
  `(provider_account, external_id)`. -/
  | billable (c : Candidate)
  deriving DecidableEq, Repr

/-- The dated amendments this module carries, both of 2026-12-19 (`ADR-0056`).
`ownershipFromStore`: `PRV-9`, "The sweep reads ownership from the store and never from a key's
name"; `false` is the rule as `PRV-9` read until then, under which a tag naming no stored operation
counted as an operation whose row had vanished. `completePassDeletes`: `OPS-32`, "Only a complete
account pass deletes a key"; `false` lets an interrupted pass queue the deletions it saw, and keeps
those an earlier pass queued, which `OPS-32` did not forbid until then. -/
structure Guards where
  ownershipFromStore  : Bool
  completePassDeletes : Bool
  deriving DecidableEq, Repr

/-- The rules as they stand. One field per line: `ci.yml`'s control flips each. -/
@[req "PRV-9"]
def current : Guards := {
    ownershipFromStore := true,
    completePassDeletes := true }

/-- The store binds the registration `k` to the operation `o`: `o`'s row records `k.id`. A tag naming
`o` binds nothing by itself, and nor does a fingerprint: `PRV-9` says "a fingerprint binds
nothing", so a key whose fingerprint a row or a retained `machines` row records is not bound by it,
and a vanished row leaves no binding. -/
@[req "PRV-9"]
def storedOwner (s : Store) (o : OperationId) (k : Key) : Bool :=
  s.ops.any (fun r => r.id == o && r.keys.contains k.id)

/-- Every present row of the operation has settled. With no row present, the record has vanished,
which `PRV-9` says "satisfies only the settlement condition". -/
def settledOrVanished (s : Store) (o : OperationId) : Bool :=
  s.ops.all (fun r => r.id != o || r.settled)

/-- A retained machine the operation produced still reads `provisioning`. -/
def producedProvisioning (s : Store) (o : OperationId) : Bool :=
  s.machines.any (fun m => m.producer == some o && m.provisioning)

/-- The key's operation still needs it: a present row unsettled, or a machine it produced still
provisioning. -/
def live (s : Store) (o : OperationId) : Bool :=
  s.ops.any (fun r => r.id == o && !r.settled) || producedProvisioning s o

/-- Ownership as the guard reads it: from the store, or from the name alone without it. -/
def owned (g : Guards) (s : Store) (o : OperationId) (k : Key) : Bool :=
  !g.ownershipFromStore || storedOwner s o k

/-- `PRV-9`: a tagged key "MUST be deleted by `OPS-32`'s sweep when, and only when, the store binds
it to its operation as below, that operation has settled or its record has vanished, and no machine
that operation produced still reads `provisioning`". -/
@[req "PRV-9"]
def keyEligible (g : Guards) (s : Store) (k : Key) : Bool :=
  match k.tag with
  | none => false
  | some o => owned g s o k && settledOrVanished s o && !producedProvisioning s o

/-- What the sweep does with one listed resource. -/
inductive Verdict
  | delete
  | keep
  | report
  deriving DecidableEq, Repr

/-- The verdict: an eligible key is deleted; a key the store does not bind to its tag's operation, a
key whose name has no operation id's shape, and a billable resource no `machines` row records, are
reported; everything else is kept. `PRV-9` says the sweep "MUST NOT delete a key with no stored
owner, whatever its name or tag, and MUST report it to the operator". -/
@[req "OPS-32"]
def verdict (g : Guards) (s : Store) : Resource → Verdict
  | .key k =>
    if keyEligible g s k then .delete
    else match k.tag with
      | some o => if storedOwner s o k then .keep else .report
      | none => .report
  | .billable c => if s.machines.any (·.candidate == c) then .keep else .report

/-- A resource the store holds no owner for. -/
def unowned (s : Store) : Resource → Bool
  | .key k => match k.tag with
    | some o => !storedOwner s o k
    | none => true
  | .billable c => !s.machines.any (·.candidate == c)

structure World where
  store     : Store
  /-- The provider's fact: what the account holds. Not in the store. -/
  provider  : List Resource
  /-- One recorded machine's absence knowledge, which each pass sweeps (`Provisiond.Reconcile`). -/
  knowledge : Reconcile.World
  /-- Resources queued for deletion. -/
  queued    : List Resource
  /-- Resources reported to the operator. -/
  alarms    : List Resource
  /-- Deletions the sweep recorded as done. -/
  outcomes  : List Resource
  deriving DecidableEq, Repr

/-- Append what `acc` does not already hold. -/
def addNew (acc rs : List Resource) : List Resource := acc ++ rs.filter (fun r => !acc.contains r)

inductive Event
  /-- One account pass. A complete pass reads the whole account; an interrupted one reads `seen`,
  what it listed before it yielded. A complete pass replaces the queue with the deletions its
  listing calls for. With `completePassDeletes`, an interrupted pass queues nothing and drops what
  earlier passes queued, leaving each key to the next complete pass. `listed` and
  `answer` are the recorded machine's listing and reread, as `Reconcile`'s sweep takes them. -/
  | pass (complete : Bool) (seen : List Resource) (listed : Bool) (answer : Reconcile.Answer)
  /-- The deletion of one queued resource. The provider removes it whether or not the reply
  arrives; `replyLost` is that reply lost. A repeated delete finds it gone, which `OPS-32`'s
  goal-state rule makes a success. -/
  | delete (r : Resource) (replyLost : Bool)
  deriving DecidableEq, Repr

@[req "OPS-32"]
def step (g : Guards) (rp : Reconcile.Params) (w : World) : Event → World
  | .pass complete seen listed answer =>
    let seen := if complete then w.provider else seen
    { w with knowledge := Reconcile.step rp w.knowledge (.sweep complete listed answer),
             alarms := addNew w.alarms (seen.filter (fun r => verdict g w.store r == .report)),
             queued := if complete then seen.filter (fun r => verdict g w.store r == .delete)
                       else if !g.completePassDeletes
                       then addNew w.queued (seen.filter (fun r => verdict g w.store r == .delete))
                       else [] }
  | .delete r replyLost =>
    if w.queued.contains r then
      { w with provider := w.provider.filter (· != r),
               queued := if replyLost then w.queued else w.queued.filter (· != r),
               outcomes := if replyLost then w.outcomes else w.outcomes ++ [r] }
    else w

def run (g : Guards) (rp : Reconcile.Params) (w : World) (evs : List Event) : World :=
  evs.foldl (step g rp) w

theorem mem_addNew (acc rs : List Resource) (r : Resource) :
    r ∈ addNew acc rs ↔ r ∈ acc ∨ r ∈ rs := by
  by_cases h : r ∈ acc <;> simp [addNew, List.mem_filter, h]

/-- The store never changes under cleanup: no event writes a row. -/
theorem step_store (g : Guards) (rp : Reconcile.Params) (w : World) (e : Event) :
    (step g rp w e).store = w.store := by
  cases e with
  | pass => rfl
  | delete r replyLost => simp only [step]; split <;> rfl

/-- A listed resource that is not queued and whose verdict is not `delete` stays at the provider and
unqueued through every sequence of passes and deletions. -/
theorem never_deleted_stays (g : Guards) (rp : Reconcile.Params) (evs : List Event) (w : World)
    (r : Resource) (hv : verdict g w.store r ≠ .delete) (hp : r ∈ w.provider)
    (hq : r ∉ w.queued) :
    r ∈ (run g rp w evs).provider ∧ r ∉ (run g rp w evs).queued := by
  induction evs generalizing w with
  | nil => exact ⟨hp, hq⟩
  | cons e rest ih =>
    have hstep : r ∈ (step g rp w e).provider ∧ r ∉ (step g rp w e).queued := by
      cases e with
      | pass complete seen listed answer =>
        refine ⟨hp, ?_⟩
        simp only [step]
        split
        · simp only [List.mem_filter, beq_iff_eq, not_and]
          exact fun _ h => hv h
        · intro hm
          split at hm
          · rw [mem_addNew] at hm
            rcases hm with hm | hm
            · exact hq hm
            · simp only [List.mem_filter, beq_iff_eq] at hm
              exact hv hm.2
          · simp at hm
      | delete d replyLost =>
        simp only [step]
        split
        · rename_i hd
          have hne : r ≠ d := by
            intro h; subst h; exact hq (List.contains_iff_mem.mp hd)
          refine ⟨?_, ?_⟩
          · simp [List.mem_filter, hp, hne]
          · split
            · exact hq
            · simp [List.mem_filter, hq]
        · exact ⟨hp, hq⟩
    exact ih (step g rp w e) (by rw [step_store]; exact hv) hstep.1 hstep.2

/-! ## Ownership -/

/-- `PRV-9`: "A tag alone binds nothing, even one naming an operation the store holds". With the guard, a resource the store holds no owner for and
that is not already queued stays at the provider and unqueued through every sequence of passes
and deletions. -/
@[req "PRV-9"]
theorem sweep_never_deletes_unowned (g : Guards) (hg : g.ownershipFromStore = true)
    (rp : Reconcile.Params) (evs : List Event) (w : World) (r : Resource)
    (hun : unowned w.store r = true) (hp : r ∈ w.provider) (hq : r ∉ w.queued) :
    r ∈ (run g rp w evs).provider ∧ r ∉ (run g rp w evs).queued := by
  refine never_deleted_stays g rp evs w r ?_ hp hq
  cases r with
  | key k =>
    cases ht : k.tag with
    | none => simp [verdict, keyEligible, ht]
    | some o =>
      simp only [unowned, ht, Bool.not_eq_true'] at hun
      simp [verdict, keyEligible, owned, ht, hg, hun]
  | billable c => simp only [verdict]; split <;> simp

/-! ## Live keys -/

/-- An eligible key's operation is not live, under any guard. -/
theorem eligible_not_live (g : Guards) (s : Store) (k : Key) (o : OperationId)
    (ht : k.tag = some o) (h : keyEligible g s k = true) : live s o = false := by
  simp only [keyEligible, ht, Bool.and_eq_true, Bool.not_eq_true'] at h
  obtain ⟨⟨_, hset⟩, hprov⟩ := h
  simp only [settledOrVanished, List.all_eq_true, Bool.or_eq_true, bne_iff_ne, ne_eq] at hset
  simp only [live, hprov, Bool.or_false, List.any_eq_false, Bool.and_eq_true, beq_iff_eq,
    Bool.not_eq_true', not_and, Bool.not_eq_false]
  intro r hr hid
  rcases hset r hr with h | h
  · exact absurd hid h
  · exact h

/-- `PRV-9`: "A post-acceptance `needs_reconciliation` operation retains its key until resolution
settles it", and a key stays while "no machine that operation produced still reads
`provisioning`" fails. Whatever the guard, a key whose operation has an unsettled row or a
provisioning machine is never queued by a pass, and one not already queued stays at the provider
through every sequence of passes and deletions. -/
@[req "PRV-9"]
theorem sweep_keeps_live_keys (g : Guards) (rp : Reconcile.Params) (evs : List Event)
    (w : World) (k : Key) (o : OperationId) (ht : k.tag = some o)
    (hlive : live w.store o = true) (hp : .key k ∈ w.provider) (hq : .key k ∉ w.queued) :
    .key k ∈ (run g rp w evs).provider ∧ .key k ∉ (run g rp w evs).queued := by
  refine never_deleted_stays g rp evs w (.key k) ?_ hp hq
  intro hv
  simp only [verdict] at hv
  split at hv
  · rename_i he
    rw [eligible_not_live g w.store k o ht he] at hlive
    exact Bool.false_ne_true hlive
  · split at hv <;> (try split at hv) <;> simp at hv

/-! ## A complete pass -/

/-- `OPS-32`: a tagged key "MUST be deleted by the sweep when, and only when, `PRV-9` permits
it". After one complete pass, whatever the guard, every listed key whose operation the store
holds, has settled or vanished, and produced no provisioning machine is queued for deletion. -/
@[req "OPS-32"]
theorem complete_pass_enqueues_every_owned_survivor (g : Guards) (rp : Reconcile.Params)
    (w : World) (seen : List Resource) (listed : Bool) (answer : Reconcile.Answer)
    (k : Key) (o : OperationId) (ht : k.tag = some o) (hp : .key k ∈ w.provider)
    (howner : storedOwner w.store o k = true) (hset : settledOrVanished w.store o = true)
    (hprov : producedProvisioning w.store o = false) :
    .key k ∈ (step g rp w (.pass true seen listed answer)).queued := by
  have he : keyEligible g w.store k = true := by
    simp [keyEligible, ht, owned, howner, hset, hprov]
  simp only [step, ↓reduceIte]
  exact List.mem_filter.mpr ⟨hp, by simp [verdict, he]⟩

/-- Deletions with nothing queued change nothing. -/
theorem run_deletes_of_empty_queue (g : Guards) (rp : Reconcile.Params) (w : World)
    (hq : w.queued = []) (ds : List (Resource × Bool)) :
    run g rp w (ds.map fun d => .delete d.1 d.2) = w := by
  induction ds with
  | nil => rfl
  | cons d rest ih =>
    have : step g rp w (.delete d.1 d.2) = w := by simp [step, hq]
    simp only [List.map_cons, run, List.foldl_cons, this]
    exact ih

/-- `OPS-32`: "An interrupted pass MUST record nothing about absence", and "Only a complete
account pass deletes a key". An interrupted pass records no absence and issues no reread into
the throttle (`Reconcile.interrupted_pass_records_nothing`). With `completePassDeletes` it leaves
nothing queued, so no deletion that follows it, until the next pass, removes a resource or
records an outcome, whatever an earlier pass queued. The hypothesis `h1` is `Reconcile`'s
completeness guard, which that theorem takes. The hypothesis `hc` is needed: without it the
deletion is admitted, which `interrupted_pass_deletes_queued_key` shows. -/
@[req "OPS-32"]
theorem incomplete_pass_proves_nothing (g : Guards) (hc : g.completePassDeletes = true)
    (rp : Reconcile.Params) (h1 : rp.completePassOnly = true) (w : World)
    (seen : List Resource) (listed : Bool) (answer : Reconcile.Answer)
    (ds : List (Resource × Bool)) :
    let w' := step g rp w (.pass false seen listed answer)
    let w'' := run g rp w' (ds.map fun d => .delete d.1 d.2)
    w'.knowledge.knowledge = w.knowledge.knowledge ∧
      w'.knowledge.retriedIntoThrottle = w.knowledge.retriedIntoThrottle ∧
      w''.queued = [] ∧ w''.provider = w.provider ∧ w''.outcomes = w.outcomes := by
  have ⟨hk, hr⟩ := Reconcile.interrupted_pass_records_nothing rp h1 w.knowledge listed answer
  have hq : (step g rp w (.pass false seen listed answer)).queued = [] := by simp [step, hc]
  intro w' w''
  have hw : w'' = w' := run_deletes_of_empty_queue g rp w' hq ds
  rw [hw]
  exact ⟨hk, hr, hq, rfl, rfl⟩

/-! ## A lost reply -/

/-- `OPS-32`: "A delete may answer that it already happened; `OPS-11`'s goal-state rule makes
that a success." A queued deletion whose reply is lost, repeated, leaves the resource absent after
the first attempt and leaves the provider listing unchanged on retry, dequeues it and records one
outcome. -/
@[req "OPS-32"]
theorem cleanup_is_idempotent (g : Guards) (rp : Reconcile.Params) (w : World) (r : Resource)
    (hq : r ∈ w.queued) (ho : r ∉ w.outcomes) :
    let w1 := step g rp w (.delete r true)
    let w2 := step g rp w1 (.delete r false)
    w2.provider = w1.provider ∧ w1.provider = w.provider.filter (· != r) ∧
      r ∉ w2.queued ∧ w2.outcomes.count r = 1 := by
  refine ⟨?_, ?_, ?_, ?_⟩
  · simp [step, hq, List.filter_filter]
  · simp [step, hq]
  · simp [step, hq, List.mem_filter]
  · simp [step, hq, List.count_append, List.count_eq_zero_of_not_mem ho]

/-! ## Unowned billable resources -/

/-- `OPS-32`: an unrecorded machine "MUST NOT be auto-attached to any tenant (`OPS-29`); it is
reported to the operator". Whatever the guard, a listed billable resource that no `machines` row
records is reported by a complete pass, stays at the provider and is not queued. A pay-first
order that shows no payment is no unrecorded machine (`OPS-32`), so it is none of these resources. -/
@[req "OPS-32"]
theorem unowned_billable_resource_is_reported (g : Guards) (rp : Reconcile.Params) (w : World)
    (seen : List Resource) (listed : Bool) (answer : Reconcile.Answer) (c : Candidate)
    (hp : .billable c ∈ w.provider) (hun : w.store.machines.any (·.candidate == c) = false) :
    let w' := step g rp w (.pass true seen listed answer)
    .billable c ∈ w'.alarms ∧ .billable c ∈ w'.provider ∧ .billable c ∉ w'.queued := by
  have hv : verdict g w.store (.billable c) = .report := by simp [verdict, hun]
  simp only [step, ↓reduceIte]
  refine ⟨?_, hp, ?_⟩
  · rw [mem_addNew]
    exact Or.inr (List.mem_filter.mpr ⟨hp, by simp [hv]⟩)
  · simp [List.mem_filter, hv]

/-! ## The single-operation form -/

/-- `Provisiond.Rescue.Session.keyEligible` states `PRV-9`'s eligibility for one operation. With
the guard, and with at most the rows of that one operation's state, the two agree on every key
the operation tags, owned or not: a present row reads as `recordPresent` and its settlement as
`succeeded` or `failed`, the store's binding of the key's registration as `registrationBound`, and
a provisioning machine as `producedProvisioning`. The hypothesis `hg` is needed: without it a key
the store does not bind is eligible here and not there, which
`name_keyed_cleanup_deletes_unowned_key` shows. -/
@[req "PRV-9"]
theorem eligibility_agrees_with_rescue (g : Guards) (hg : g.ownershipFromStore = true)
    (s : Store) (k : Key) (o : OperationId) (ht : k.tag = some o) (rw : Rescue.Session.World)
    (hrec : rw.recordPresent = s.ops.any (·.id == o))
    (hset : ∀ r ∈ s.ops, r.id = o →
      r.settled = (rw.status == .succeeded || rw.status == .failed))
    (hbound : rw.registrationBound = storedOwner s o k)
    (hprov : rw.producedProvisioning = producedProvisioning s o) :
    keyEligible g s k = Rescue.Session.keyEligible rw := by
  have hsv : settledOrVanished s o =
      (!rw.recordPresent || rw.status == .succeeded || rw.status == .failed) := by
    rw [hrec]
    cases hany : s.ops.any (·.id == o) with
    | false =>
      simp only [List.any_eq_false, beq_iff_eq] at hany
      simp only [settledOrVanished, List.all_eq_true, Bool.or_eq_true, bne_iff_ne, ne_eq,
        Bool.not_false, Bool.true_or]
      intro r hr
      exact Or.inl (hany r hr)
    | true =>
      simp only [List.any_eq_true, beq_iff_eq] at hany
      obtain ⟨r0, hr0, hid0⟩ := hany
      have h0 := hset r0 hr0 hid0
      simp only [Bool.not_true, Bool.false_or]
      cases hst : (rw.status == .succeeded || rw.status == .failed) with
      | true =>
        simp only [settledOrVanished, List.all_eq_true, Bool.or_eq_true, bne_iff_ne, ne_eq]
        intro r hr
        by_cases hid : r.id = o
        · exact Or.inr (by rw [hset r hr hid, hst])
        · exact Or.inl hid
      | false =>
        simp only [settledOrVanished, List.all_eq_false, Bool.or_eq_true, bne_iff_ne, ne_eq,
          not_or, Classical.not_not, Bool.not_eq_true]
        exact ⟨r0, hr0, hid0, by rw [h0, hst]⟩
  simp only [keyEligible, ht, owned, hg, Bool.not_true, Bool.false_or,
    Rescue.Session.keyEligible, hprov, hbound, hsv]

end Provisiond.Cleanup
