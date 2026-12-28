import Provisiond.Types
import Provisiond.Ledger
import Provisiond.Meter
import Provisiond.Period
/-! Funding and the tenant lifecycle: the money-in path from a deposit's two destinations to a
`topup` entry, the tenant that entry belongs to, the operator's re-attribution of it, and the
one metered subject whose increments the ledger pairs — composed on `Provisiond.Ledger`'s clamp
and `Provisiond.Meter`'s recurrence so that a `correction`'s effect on the meter is a theorem
about both.

The entries list is the ledger — `LDG-5`, "Balance is the sum of entries and nothing else" — and
`STO-46`'s `payments` rows stand beside it, one per settlement, written by the one step
`STO-30` requires: "A settled payment MUST credit its ledger entry and record the payment in
**one** transaction". `credit` is that step and `payments_match_topups` is what it buys: every
reachable state carries as many `payments` rows as `topup` entries.

Rail identity. `STO-46`'s `payment_ref` is "the payment's own identity at the rail — the payment
hash, or the outpoint", and `LDG-8` derives the `topup`'s idempotency key from it. `Params.keyFrom`
names what the key is derived from, with `STO-31`'s two prohibitions as its other values — "never
from the observation event, and never from the deposit, which may legitimately produce two
credits (`LDG-55`)". `Params.paymentRecordUnique` is `STO-46`'s row, 2026-09-02 (`LDG-43`'s
amendment of that date is what added it), whose `payment_ref` is "what makes a replayed
settlement a no-op (`STO-31`)": with it, no second `payments` row carries a reference already
recorded, whatever key the entry took. `credit_idempotent` is the rule. The two guards overlap on
an immediate replay, so each witness pins the other off to decide on its own: the ledger key
alone refuses the replay under `.payment` and admits it under `.observation`; the record alone
refuses it whatever the key, and refuses the re-scan that arrives after an attribution moved the
first credit — the case the ledger key cannot see, since the target tenant's ledger carries no key for it.
The `.deposit` key is the one the record does not save: the second rail's reference is new.

Expiry, in its two senses. `LDG-57`: "A deployment MUST watch only unexpired deposits'
addresses" — `Deposit.watched`, what `settle`, the work done for one deposit, reads. `LDG-51`:
"Expiry ends watching; the binding outlives it" — `lateOnchain` is a payment after expiry, "brought
to the operator's attention" or found by a read that covers the whole wallet, credited through the
same binding. `LDG-54`: "A Lightning invoice
enforces its own expiry: after it, the payment cannot be made" — so no late Lightning event
exists, and `lightning_paid_before_expiry` is the invariant.

The tenant. `API-34` reaps a pending tenant, and "a tenant MUST NOT be deleted while any deposit
of its own remains inside that window" — the deposit expiry plus the on-chain finality window —
which is `Params.reapWaitsForWindow`; "of its own" is read as a deposit that resolves to the
tenant (`Deposit.creditedTenant`), so that an attributed deposit's later payment is covered too,
and `API-42`'s "in flight" as inside that window. `API-58` says "A funded tenant MUST be
suspended, never deleted", so `reap` refuses an active one. `LDG-43`: a payment for a tenant that
no longer exists "MUST be recorded as unattributed and MUST NOT be silently dropped", and "A
payment is unattributed exactly when no live `tenants` row bears the identifier it was credited
to — a join, not a flag": `unattributed` is that join and `credit` appends the entry whatever the
join says. `STO-46`: "`DOM-1`'s never-reused identifier is what makes the join safe" — `World.retired`
keeps every reaped identifier and `enrol` refuses it. `LDG-52`: activation is on the "cumulative
credited balance".

Attribution. `WIR-42` credits "a deposit whose tenant was reaped" to a live tenant "by posting one
`correction` pair per settled payment", "each a negative entry naming the original credit it
corrects and a positive one to the named tenant, keyed on" "`correction:` followed by that
payment's reference". `Params.correctionPrefix` is the 2026-09-05 prefix: "Keyed on the bare payment
identity, the negative entry collided with the source tenant's own `topup`", and the model's
collision is a refused insert that rolls the transaction back. The target is persisted on the
deposit, so a payment settling afterwards "is credited to that tenant directly as an ordinary
`topup`" (`LDG-43`); a second call is idempotent per deposit.

The meter. `post` is one increment of the one subject, `World.subject`, closing at its end instant.
Where it starts is `start`, and `Params.startsAtMark` is `LDG-38`'s 2026-10-02 rule, "An increment
MUST start at the subject's latest high-water mark": the event carries where the observation takes
itself to have begun, and under the rule that is not read — `LDG-38`: "where a re-observation takes
itself to have begun is not an input". `charge` is the seconds from that start to the end at the
event's rate, so a re-meter overlapping the mark is clipped to it, and `World.charged` keeps each
interval an admitted posting priced: `no_second_charged_twice` is the rule on every trace and
`nothing_left_at_or_before_the_mark` is `LDG-38`'s "the discard above is the case with nothing left
after the mark". `seed` is `Params.seedOnBillable`, `LDG-38`'s "Every transition of a subject into
billable MUST write that subject's high-water mark at its seed instant": the mark and nothing
else — except a machine's first seed. `Params.prepaidFirstUnit` is `ADR-0033`, 2026-10-08: the
provider's first billing unit of a machine is prepaid machine time, `LDG-39`'s lifecycle, so
"the machine's first seed places its mark at the seed instant plus one unit" and the meter starts
where the unit ends. The unit is `World.unitSeconds`, `PRV-44`'s `billing_unit.seconds` for the
subject's offer as the machine's row copied it (`LDG-38`), and `firstUnit` is the seed it applies
to: the subject is a machine, it has no mark yet, the unit has seconds and a customer debit
exists. `Params.offsetRequiresDebit` isolates this eligibility guard (`ADR-0033`, 2026-10-08).
`World.firstUnitDebitSats` is the actual debit magnitude supplied from the durable reference,
not a provider charge or an obligation; zero includes a released create and a zero-priced unit.
`World.prepaid`
records the interval that seed bought, as `charged` records what each posting priced; it is not a
column. A later seed, an attachment's seed and a unit of no seconds are the plain rule, and the
floor on the unit's price (`native_floor`) moves no instant. `World.mark` stays an `Option`
because the seed's absence is a value of the model: in the specified system "There is no case
without a mark", and `none` is reachable here only from a world that was never seeded, where
`start` falls back on `World.periodStart` — `LDG-38`'s trap:
"A start at the metering period's first instant, for a subject not yet marked, forfeits every
billable second before that boundary and makes the tick's timing a pricing input".
`Meter.postedDebit` computes the debit, `Ledger.clamp` splits it, and `r` advances by the computed
debit —
`LDG-38`: "`r` advances by `posted_debit_i` regardless, because the recurrence is stated over what
the meter computed and never mentions the entry at all" — and the overflow is a `Deficiency` record,
`STO-37`'s `clamp_overflow`, with `absorbed_seconds` zero (`LDG-66`). The entry's key is `usageKey`,
`LDG-8`'s "`(subject, billing period, kind, increment end)`", and `Params.usageKeyFrom` keeps the
withdrawn posting index as its other value. `World.mark` is `LDG-38`'s "greatest `increment end`
already closed for it", advanced with `r` whether or not an entry posts — `LDG-72`'s record, written
"without a ledger entry but with any deficiency `STO-45` requires where the increment rounds or
clamps to nothing" — and `Params.markDiscards` is its discard. Three guards overlap on a replay:
the key refuses only an insert, the discard refuses an increment ending at or before the mark, and
under the start rule such an increment has no seconds left to charge. So the key's witness pins the
discard and the start rule off, and the discard's witness pins the start rule off and takes cases
the stated key admits: the replay of an increment that wrote no entry, which left no key to collide
with, and a re-meter ending below the mark, whose key is new. The discard stays a parameter beside
the start rule because it is not subsumed on every world: with `r` out of range an increment of no
seconds still computes a debit, and `post_replay_discarded` holds of every world only by the
discard. `post_replay_discarded` is the rule and `mark_covers_every_key` is `LDG-72`'s one-sided
check. `clamp_never_touches_credit_past_the_mark` and `clamp_overflow_is_a_record_past_the_mark`
state the clamp theorems under premises that do not read the clamp's outcome.
`attribution_leaves_meter_untouched` and `correction_then_post_posts_the_same` are "A `correction`
leaves the meter's state untouched" on the composed model.

Omitted, and where: `LDG-35`'s serialization and the two-tenant lock order of an attribution
(`Provisiond.Ledger` carries the stale read); `LDG-7`'s two fee kinds and the prepaid first unit's
`first_unit_debit`, which pair like the usage debit — `Kind` lists them, nothing here constructs
them: the unit's debit is `LDG-39`'s settlement write, outside this model.
`World.firstUnitDebitSats` is an assumed input, not a conclusion about settlement. The guarded
seed proves how that input controls eligibility; it does not prove that a debit established it
or that the durable reference survives retention. `World.prepaid` records only the eligible
interval; `LDG-47`'s received-versus-requested
amount — `sats` here is the settled value; `LDG-48`'s confirmation depth, folded into the
settlement event; `LDG-52`'s rail floor; `LDG-56`'s disclosure; `WIR-42`'s `operator_ref` and its
`409` on a second tenant, which the model refuses silently; `LDG-66`'s "provider-native amount
and currency (`LDG-2`)" and rate on the deficiency record — `Deficiency` carries the satoshi
figure and the absorbed time only; `LDG-31`'s native split is checked separately in
`Provisiond.Ledger.nativeSplit`, not composed with postings here; `LDG-38`'s 2026-09-04 clause, "The subject's billability and its
stop boundary MUST be re-read inside the same `LDG-35` serialization that appends, and the increment
clipped to them" — the lifecycle trace below assumes ordered, non-quarantined transitions and given
stop boundaries, with a rate for every increment. Non-quarantine is an explicit initial-state
hypothesis of that trace; the standalone quarantined exit posts nothing. It proves interval coverage,
not positive satoshi debits: rounding and clamp remain composed through `post`. Quarantine detection
and recovery are excluded from that theorem; rate outages, provider observations and concurrent re-reads are not
modeled here. `LDG-74`'s observation is `Provisiond.Reconcile`'s `World.meterStoppedAt`, in a
module that posts no money and that this one does not import. `LifecycleTrace` describes ordered
lifecycles; `exitAndRelease` separately executes the release-order guard, including release before
the closing post with the guard off. Release zeros the one remaining commitment; its opening and
other ledger rules are in `Provisiond.Ledger`. Outage deficiency-row closure on a quarantined exit or qualifying rate return (2026-10-04)
is outside this money/meter world, as are all outage rows. No one-subject theorem establishes an
account-wide transaction. Also omitted are a scheduled attachment's stored effective date,
its direct absence read and `released_at`
write. The caller supplies a stop boundary to this one-subject arithmetic model; it does not
choose the earlier applicable date and observation or prove that cleanup occurred. The model
can check a supplied boundary's elapsed increment, but cannot establish `STO-18`'s tombstone
gate or `OPS-32`'s account-wide observation transaction. Also omitted are a second subject,
and with it the attachment's seed, `PRV-45`'s write; the transaction the seed shares with the write that records
the subject billable — `seed` is the mark's write alone; `LDG-68`'s period boundary
(`Provisiond.Period`), and with it `LDG-38`'s "new period's `meter_totals` row starts with
`r = 0`", the split of an increment "at every period boundary and every rate change it crosses" —
one increment here has one rate and lies in the one open period — and the latest mark taken across
a subject's rows (`LDG-72`), which is one row here; `API-34`'s cap, "A pending
tenant's deposit expiry MUST be capped at its remaining signup time-to-live" — `mint` accepts any
expiry; `API-58`'s `suspended` state — `Status` is pending or active; the attribution of a live
tenant's deposit, which `WIR-42` does not describe and the model refuses; and every provider-side
fact. -/

open Std

namespace Provisiond.Funding

structure DepositId where n : Nat deriving DecidableEq, Repr
/-- `STO-46`'s `payment_ref`: the payment hash, or the outpoint. -/
structure PaymentRef where n : Nat deriving DecidableEq, Repr
/-- An entry's position in the ledger: `LDG-6`'s stable id. -/
structure EntryId where n : Nat deriving DecidableEq, Repr
/-- Never constructed here: it exists so that `Subject` cannot collapse to a machine id — `LDG-8`
and `STO-38`, quoted on `Subject`. -/
structure AttachmentId where n : Nat deriving DecidableEq, Repr

/-- `LDG-8`'s *subject*, "the machine or an individual billable attachment": never the tenant it
bills, and never its machine for an attachment — `STO-38`, "A deployment MUST NOT substitute
`machine_id` for the subject". -/
inductive Subject
  | machine (m : MachineId)
  | attachment (a : AttachmentId)
  deriving DecidableEq, Repr

/-- `LDG-46`: "the payer selects it at payment time". -/
inductive Rail
  | lightning
  | onchain
  deriving DecidableEq, Repr

inductive Status
  | pending
  | active
  deriving DecidableEq, Repr

structure Tenant where
  id     : TenantId
  status : Status
  deriving DecidableEq, Repr

/-- `STO-29`'s row: never deleted, and `attributedTo` is `WIR-42`'s persisted target. -/
structure Deposit where
  id           : DepositId
  tenant       : TenantId
  expiresAt    : Nat
  attributedTo : Option TenantId
  deriving DecidableEq, Repr

/-- `LDG-7`'s closed list; the two fee kinds and `firstUnitDebit`, `ADR-0033`'s prepaid first unit,
are never constructed here (the module docstring). -/
inductive Kind
  | topup
  | usageDebit
  | setupFeeDebit
  | operationFeeDebit
  | firstUnitDebit
  | correction
  deriving DecidableEq, Repr

/-- `LDG-8`'s idempotency key, "unique within the tenant", as the thing it is derived from.
`payment` is the rule; `observation` and `deposit` are `STO-31`'s two "never"s; `correction` is
`WIR-42`'s prefixed key; `usage` is the `usage_debit`'s, "`(subject, billing period, kind,
increment end)`"; `postingIndex` is that key's withdrawn form (`UsageKeySource.postingIndex`). -/
inductive Key
  | payment (ref : PaymentRef)
  | observation (n : Nat)
  | deposit (d : DepositId)
  | correction (ref : PaymentRef)
  | usage (subject : Subject) (period : Nat) (kind : Kind) (incrementEnd : Nat)
  | postingIndex (n : Nat)
  deriving DecidableEq, Repr

/-- `LDG-6`'s entry, with `LDG-43`'s `deposit_id` and `LDG-5`'s "naming the entry it corrects". -/
structure Entry where
  tenant   : TenantId
  kind     : Kind
  sats     : Int
  key      : Key
  deposit  : Option DepositId
  corrects : Option EntryId
  deriving DecidableEq, Repr

/-- `STO-46`'s row: the rail "discovered, not assigned", the settled value, the entry it
produced, and the tenant credited "at the time", "which a later attribution MUST NOT rewrite". -/
structure Payment where
  ref            : PaymentRef
  deposit        : DepositId
  rail           : Rail
  sats           : Int
  entry          : EntryId
  creditedTenant : TenantId
  observedAt     : Nat
  deriving DecidableEq, Repr

/-- `STO-37`'s `clamp_overflow` record: the satoshi remainder the clamp wrote off, and the
absorbed time, "zero for every cause but `rate_outage`" (`LDG-66`). Not an entry. -/
structure Deficiency where
  clampedSats     : Int
  absorbedSeconds : Nat
  deriving DecidableEq, Repr

inductive KeySource
  | payment
  | observation
  | deposit
  deriving DecidableEq, Repr

/-- What a `usage_debit`'s key is derived from. -/
inductive UsageKeySource
  /-- `LDG-8`: "The key is derived from the thing being billed, never from a count of what has
  already been posted". -/
  | incrementEnd
  /-- The withdrawn form, retained for the trap behind it — `LDG-8`: "A 'posting index' counted
  from the ledger was the withdrawn form, and it cannot deduplicate at all: a second run reads one
  more prior debit, derives the next index, and its insert succeeds — double-charging the tenant
  and double-decrementing the commitment." Here the index is the entry count. -/
  | postingIndex
  deriving DecidableEq, Repr

/-- The rules this module carries as parameters. `keyFrom`: `LDG-8`, `STO-31`. `correctionPrefix`:
`WIR-42`, 2026-09-05. `paymentRecordUnique`: `STO-46`, 2026-09-02, `payment_ref` "not null,
unique". `reapWaitsForWindow`: `API-34`'s floor, "The TTL MUST exceed the deposit expiry" "plus
the maximum on-chain finality window", "and a tenant MUST NOT be deleted while any deposit of its
own remains inside that window". `usageKeyFrom`: `LDG-8`, the `usage_debit`'s key. `markDiscards`:
`LDG-38`, "an increment whose end instant is at or before that mark MUST be discarded, not
posted" — the discard only; the mark is recorded either way. `startsAtMark`: `LDG-38`, 2026-10-02,
"An increment MUST start at the subject's latest high-water mark"; `false` starts it where the
observation takes itself to have begun. `seedOnBillable`: `LDG-38`, 2026-10-02, the mark written at
"Every transition of a subject into billable"; `false` writes none. `exitPosts`: `LDG-38`,
2026-10-03, the exit closes through `post`; `false` records a stop without closing its tail.
`closeBeforeRelease`: `LDG-38`, "before any `LDG-32` close"; `false` releases authority before
posting the tail in `exitAndRelease`. `prepaidFirstUnit`: `ADR-0033`, 2026-10-08, "the machine's
first seed places its mark at the seed instant plus one unit"; `false` writes a machine's first seed
at its instant like any other, the rule as it stood before that day.
`offsetRequiresDebit`: `LDG-38`, 2026-10-08, only an actual customer debit earns the offset;
`false` admits the unpaid late-attach defect. -/
structure Params where
  keyFrom             : KeySource
  correctionPrefix    : Bool
  paymentRecordUnique : Bool
  reapWaitsForWindow  : Bool
  usageKeyFrom        : UsageKeySource
  markDiscards        : Bool
  startsAtMark        : Bool
  seedOnBillable      : Bool
  exitPosts           : Bool
  closeBeforeRelease  : Bool
  prepaidFirstUnit    : Bool
  offsetRequiresDebit : Bool
  deriving DecidableEq, Repr

/-- The rules as they stand. One field per line: `ci.yml`'s controls flip one each. -/
@[req "LDG-8"]
def current : Params := {
    keyFrom             := .payment,
    correctionPrefix    := true,
    paymentRecordUnique := true,
    reapWaitsForWindow  := true,
    usageKeyFrom        := .incrementEnd,
    markDiscards        := true,
    startsAtMark        := true,
    seedOnBillable      := true,
    exitPosts           := true,
    closeBeforeRelease  := true,
    prepaidFirstUnit    := true,
    offsetRequiresDebit := true }

structure World where
  now           : Nat
  /-- `API-34`'s "maximum on-chain finality window", a deployment parameter. -/
  finality      : Nat
  /-- `LDG-44`'s activation minimum. -/
  activationMin : Int
  tenants       : List Tenant
  /-- `DOM-1`: "never reused" — every identifier `reap` retired. -/
  retired       : List TenantId
  deposits      : List Deposit
  payments      : List Payment
  entries       : List Entry
  deficiencies  : List Deficiency
  /-- The one metered subject and its one open billing period, the tenant it bills, what remains
  of its open commitment, `LDG-38`'s rounding credit `r`, and its high-water mark: `none` only
  where nothing seeded it (the module docstring). -/
  subject        : Subject
  period         : Nat
  tenant         : TenantId
  remaining      : Int
  roundingCredit : Rat
  mark           : Option Nat
  /-- The first instant of the one open period: read only where there is no mark. -/
  periodStart    : Nat
  /-- Not a column: the interval each admitted posting priced, start and end, in posting order. An
  increment of no seconds adds none. -/
  charged        : List (Nat × Nat)
  /-- The subject quarantine from `LDG-72`; the audit that sets it is not modeled. -/
  quarantined    : Bool := false
  /-- `PRV-44`'s `billing_unit.seconds` for the subject's offer, as the machine's own row carries
  it — `machines.billing_unit_seconds`, the copy the row takes from the create's snapshot and
  `LDG-38`'s first seed reads (`ADR-0033`). Zero is `PRV-44`'s exact-elapsed-time offer, a unit of
  no length, and the row's null: nothing is prepaid for time and a machine's first seed writes its
  mark at the seed instant. -/
  unitSeconds    : Nat := 0
  /-- Magnitude of the actual customer debit referenced by machines.first_unit_debit_id
  (`LDG-39`); zero means absent. Supplied initial fact: this model has no acceptance/settlement
  transition establishing it, so a proof using it does not prove settlement or persistence. -/
  firstUnitDebitSats : Nat := 0
  /-- Not a column: the interval the prepaid first unit bought — the machine's first seed instant
  to that instant plus the unit — written by that seed and by nothing else (`ADR-0033`). -/
  prepaid        : Option (Nat × Nat) := none
  deriving DecidableEq, Repr

/-- A live `tenants` row bears the identifier. -/
def World.live (w : World) (t : TenantId) : Bool := w.tenants.any (·.id = t)

def World.findDeposit (w : World) (d : DepositId) : Option Deposit := w.deposits.find? (·.id = d)

/-- `LDG-49`: "the credit MUST be posted against that binding" — the tenant a payment at this
deposit is credited to, "the deposit's `attributed_tenant_id` where one is set", "otherwise the
deposit's own tenant" (`STO-46`, `WIR-42`). Reads no clock. -/
@[req "LDG-49"]
def Deposit.creditedTenant (d : Deposit) : TenantId := d.attributedTo.getD d.tenant

/-- `LDG-57`: the watch set is the unexpired deposits. -/
@[req "LDG-57"]
def Deposit.watched (d : Deposit) (now : Nat) : Bool := decide (now < d.expiresAt)

/-- `API-34`: inside the window, "the deposit expiry" "plus the maximum on-chain finality window". -/
@[req "API-34"]
def Deposit.inWindow (d : Deposit) (w : World) : Bool := decide (w.now < d.expiresAt + w.finality)

/-- `LDG-5`: one tenant's balance is the sum of its entries. -/
@[req "LDG-5"]
def sumFor (t : TenantId) (es : List Entry) : Int :=
  (es.filter (fun e => decide (e.tenant = t))).map (·.sats) |>.sum

/-- `LDG-17`'s float, as the ledger carries it: every tenant's entries summed. -/
def float (es : List Entry) : Int := (es.map (·.sats)).sum

/-- `LDG-9`, for the one subject: its tenant's entries less the one open commitment. -/
@[req "LDG-9"]
def World.available (w : World) : Int := sumFor w.tenant w.entries - w.remaining

/-- `LDG-8`: "unique within the tenant". -/
def hasKey (w : World) (t : TenantId) (k : Key) : Bool :=
  w.entries.any (fun e => e.tenant = t && e.key = k)

/-- `LDG-43`'s join: "no live `tenants` row bears the identifier it was credited to". -/
@[req "LDG-43"]
def World.unattributed (w : World) (e : Entry) : Bool := !w.live e.tenant

/-- The `topup`'s key, from what the parameter says. -/
@[req "LDG-8"]
def topupKey (p : Params) (w : World) (d : DepositId) (ref : PaymentRef) : Key :=
  match p.keyFrom with
  | .payment => .payment ref
  | .observation => .observation w.entries.length
  | .deposit => .deposit d

/-- The `usage_debit`'s key, from what the parameter says. -/
@[req "LDG-8"]
def usageKey (p : Params) (w : World) (incrementEnd : Nat) : Key :=
  match p.usageKeyFrom with
  | .incrementEnd => .usage w.subject w.period .usageDebit incrementEnd
  | .postingIndex => .postingIndex w.entries.length

/-- `LDG-72`'s high-water check: "The mark MUST be **at least** the greatest `increment end`
encoded in any `usage_debit` idempotency key for that `(subject, billing period)`". -/
@[req "LDG-72"]
def World.markCovers (w : World) : Prop :=
  ∀ e ∈ w.entries, ∀ n, e.key = .usage w.subject w.period .usageDebit n →
    ∃ m, w.mark = some m ∧ n ≤ m

/-- `LDG-52`: "activation MUST occur atomically the moment that cumulative total reaches it". -/
@[req "LDG-52"]
def activate (w : World) (t : TenantId) : World :=
  { w with tenants := w.tenants.map fun tn =>
      if tn.id = t && decide (w.activationMin ≤ sumFor t w.entries) then { tn with status := .active }
      else tn }

/-- `STO-30`'s one transaction: the `topup` and its `payments` row, or — the key already on the
tenant's ledger, or the reference already recorded — neither. `LDG-47`: `sats` is what arrived. -/
@[req "STO-30"]
def credit (p : Params) (w : World) (d : Deposit) (ref : PaymentRef) (rail : Rail) (sats : Int) :
    World :=
  let t := d.creditedTenant
  let k := topupKey p w d.id ref
  if hasKey w t k || (p.paymentRecordUnique && w.payments.any (·.ref = ref)) then w else
  let e : Entry := { tenant := t, kind := .topup, sats := sats, key := k, deposit := some d.id,
                     corrects := none }
  let pm : Payment := { ref := ref, deposit := d.id, rail := rail, sats := sats,
                        entry := ⟨w.entries.length⟩, creditedTenant := t, observedAt := w.now }
  activate { w with entries := w.entries ++ [e], payments := w.payments ++ [pm] } t

/-- `WIR-42`'s pair for one settled payment. -/
def correctionPair (p : Params) (d : DepositId) (target : TenantId) (pm : Payment) : List Entry :=
  let k := if p.correctionPrefix then Key.correction pm.ref else Key.payment pm.ref
  [ { tenant := pm.creditedTenant, kind := .correction, sats := -pm.sats, key := k,
      deposit := some d, corrects := some pm.entry },
    { tenant := target, kind := .correction, sats := pm.sats, key := k,
      deposit := some d, corrects := some pm.entry } ]

/-- `WIR-42`: the pairs for every settled payment of the deposit, "all committed in one
transaction under deposit-level idempotency", the target persisted on the deposit. A key
collision is a refused insert, and the transaction with it. -/
@[req "WIR-42"]
def attribution (p : Params) (w : World) (d : Deposit) (target : TenantId) : World :=
  if !w.live target || w.live d.tenant || d.attributedTo.isSome then w else
  let pairs := (w.payments.filter (·.deposit = d.id)).flatMap (correctionPair p d.id target)
  if pairs.any (fun e => hasKey w e.tenant e.key) then w else
  activate { w with entries := w.entries ++ pairs,
                    deposits := w.deposits.map fun x =>
                      if x.id = d.id then { x with attributedTo := some target } else x } target

/-- `LDG-38`: "An increment MUST start at the subject's latest high-water mark". Under the rule
`observedFrom`, where the observation takes itself to have begun, is not read; without it, it is
the start. With no mark — a world nothing seeded — the start is the period's (the module
docstring). -/
@[req "LDG-38"]
def start (p : Params) (w : World) (observedFrom : Nat) : Nat :=
  if p.startsAtMark then w.mark.getD w.periodStart else observedFrom

/-- Apply `Period.Increment.exact` to the interval selected by `start`. -/
@[req "LDG-38"]
def charge (p : Params) (w : World) (observedFrom incrementEnd : Nat) (rate : Rat) : Rat :=
  Period.Increment.exact ⟨start p w observedFrom, incrementEnd, rate⟩

/-- `ADR-0033`'s prepaid first unit, as the interval a seed at `at_` buys: the subject is a
machine with no mark yet — its first seed — under the offset guard, with positive copied seconds
and, under the eligibility guard, a nonzero actual customer debit.
`none` for every other seed: a re-entry, an attachment's seed (the ADR prepays "the provider's
first billing unit of every machine" and nothing else), a unit of no seconds, or the guard off. -/
@[req "LDG-38"]
def firstUnit (p : Params) (w : World) (at_ : Nat) : Option (Nat × Nat) :=
  match w.subject, w.mark with
  | .machine _, none =>
    if p.prepaidFirstUnit && w.unitSeconds != 0 &&
       (!p.offsetRequiresDebit || w.firstUnitDebitSats != 0)
    then some (at_, at_ + w.unitSeconds) else none
  | _, _ => none

/-- `LDG-38`'s seed: `at_` is the seed instant, a given here (the module's omissions). It writes
"an empty increment through `STO-45`'s no-entry path" — no entry, no seconds, `r` where it was —
and a mark already at or past it stays. An eligible machine's first seed under `ADR-0033` writes the mark at
the unit's end instead, `firstUnit`, and records the unit; "the meter starts where the unit ends".
-/
@[req "LDG-38"]
def seed (p : Params) (w : World) (at_ : Nat) : World :=
  if p.seedOnBillable then
    match firstUnit p w at_ with
    | some u => { w with mark := some u.2, prepaid := some u }
    | none => { w with mark := some (max (w.mark.getD 0) at_) }
  else w

/-- What a recorded unit says of the seed that wrote it: the subject had no mark, the guard was on,
the unit has seconds, and the interval runs from the seed instant to that instant plus the unit. -/
theorem firstUnit_some (p : Params) (w : World) (at_ : Nat) (u : Nat × Nat)
    (h : firstUnit p w at_ = some u) :
    w.mark = none ∧ u = (at_, at_ + w.unitSeconds) ∧ w.unitSeconds ≠ 0 ∧
      p.prepaidFirstUnit = true := by
  unfold firstUnit at h
  cases hs : w.subject <;> cases hmk : w.mark <;> simp only [hs, hmk] at h <;> try cases h
  split at h
  · rename_i hc
    simp only [Bool.and_eq_true, bne_iff_ne, ne_eq] at hc
    exact ⟨rfl, (Option.some.inj h).symm, hc.1.2, hc.1.1⟩
  · cases h

/-- A seed on a marked subject is never a first seed. -/
theorem firstUnit_none_of_marked (p : Params) (w : World) (at_ m : Nat) (hm : w.mark = some m) :
    firstUnit p w at_ = none := by
  unfold firstUnit; cases w.subject <;> simp [hm]

/-- An attachment's seed is never offset. -/
theorem firstUnit_none_of_attachment (p : Params) (w : World) (at_ : Nat) (a : AttachmentId)
    (hs : w.subject = .attachment a) : firstUnit p w at_ = none := by
  unfold firstUnit; cases w.mark <;> simp [hs]

/-- `ADR-0033`: a machine's first seed, with an assumed actual customer debit, under the offset
guard and a unit of some seconds, writes the mark
at "the seed instant plus one unit" and records the unit's interval; `r`, the entries and the
deficiencies are where they were. -/
@[req "LDG-38"]
theorem seed_prepays_the_first_unit (p : Params) (hs : p.seedOnBillable = true)
    (hu : p.prepaidFirstUnit = true) (w : World) (m : MachineId) (hm : w.subject = .machine m)
    (hn : w.mark = none) (hz : w.unitSeconds ≠ 0) (paid : w.firstUnitDebitSats ≠ 0) (at_ : Nat) :
    seed p w at_ = { w with mark := some (at_ + w.unitSeconds),
                            prepaid := some (at_, at_ + w.unitSeconds) } := by
  have hf : firstUnit p w at_ = some (at_, at_ + w.unitSeconds) := by
    unfold firstUnit; simp [hm, hn, hu, hz, paid]
  simp [seed, hs, hf]

/-- Eligibility under the guard is a debit fact, never inferred from positive duration. -/
@[req "LDG-38"]
theorem firstUnit_requires_customer_debit (p : Params) (hguard : p.offsetRequiresDebit = true)
    (w : World) (at_ : Nat) (u : Nat × Nat) (h : firstUnit p w at_ = some u) :
    w.firstUnitDebitSats ≠ 0 := by
  intro unpaid
  unfold firstUnit at h
  cases hs : w.subject <;> cases hm : w.mark <;> simp_all

/-- A released or zero-priced unit has no customer debit: even positive seconds cannot offset it. -/
@[req "LDG-38"]
theorem seed_unpaid_unoffset (p : Params) (hs : p.seedOnBillable = true)
    (hg : p.offsetRequiresDebit = true) (w : World) (hn : w.mark = none)
    (unpaid : w.firstUnitDebitSats = 0) (at_ : Nat) :
    seed p w at_ = { w with mark := some at_ } := by
  cases hsub : w.subject <;> simp [seed, firstUnit, hs, hg, hn, unpaid, hsub]

/-- A later seed is unchanged by the guard: with a mark, the seed writes the greater of the mark and
its instant and records no unit — `LDG-38`'s "any later re-entry into a billable state" is not
offset, and "A seed at or before the subject's latest mark is discarded". -/
@[req "LDG-38"]
theorem seed_later_unoffset (p : Params) (hs : p.seedOnBillable = true) (w : World) (m at_ : Nat)
    (hm : w.mark = some m) : seed p w at_ = { w with mark := some (max m at_) } := by
  simp [seed, hs, firstUnit_none_of_marked p w at_ m hm, hm]

/-- An attachment's seed is the plain rule whatever the guard says: `ADR-0033` prepays "the
provider's first billing unit of every machine" and nothing else. -/
@[req "LDG-38"]
theorem seed_attachment_unoffset (p : Params) (hs : p.seedOnBillable = true) (w : World)
    (a : AttachmentId) (ha : w.subject = .attachment a) (at_ : Nat) :
    seed p w at_ = { w with mark := some (max (w.mark.getD 0) at_) } := by
  simp [seed, hs, firstUnit_none_of_attachment p w at_ a ha]

/-- Whatever the seed wrote, the mark after it is at least the mark before it. -/
theorem seed_mark_mono (p : Params) (w : World) (at_ m : Nat) (hm : w.mark = some m) :
    ∃ m', (seed p w at_).mark = some m' ∧ m ≤ m' := by
  unfold seed; split
  · rw [firstUnit_none_of_marked p w at_ m hm]; exact ⟨_, rfl, by simp [hm]; omega⟩
  · exact ⟨m, hm, Nat.le_refl m⟩

/-- A seed moves neither the entries, the charged intervals, the subject nor the period. -/
theorem seed_entries (p : Params) (w : World) (at_ : Nat) :
    (seed p w at_).entries = w.entries ∧ (seed p w at_).charged = w.charged ∧
    (seed p w at_).subject = w.subject ∧ (seed p w at_).period = w.period ∧
    (seed p w at_).quarantined = w.quarantined := by
  unfold seed; split
  · split <;> exact ⟨rfl, rfl, rfl, rfl, rfl⟩
  · exact ⟨rfl, rfl, rfl, rfl, rfl⟩

/-- `post` refuses the increment whole: `markDiscards` discards it, or the entry it writes carries a
key already on the tenant's ledger. An increment that writes no entry inserts no key to collide.
`exact` is the increment's `charge`. -/
@[req "LDG-38"]
def refuses (p : Params) (w : World) (incrementEnd : Nat) (exact : Rat) : Bool :=
  p.markDiscards && w.mark.any (incrementEnd ≤ ·) ||
    (Ledger.clamp w.remaining (Meter.postedDebit exact w.roundingCredit)).1 != 0 &&
      hasKey w w.tenant (usageKey p w incrementEnd)

/-- One increment of the subject, closing at `incrementEnd`, priced over the seconds from `start`:
`LDG-38`'s debit on its `charge`, `LDG-31`'s clamp, the deficiency for the overflow, `r` advanced
by what was computed, and the mark to the greatest end closed, whether or not an entry posts. Where
it `refuses`, nothing is written and nothing moves — no entry, no decrement, no deficiency, `r` and
the mark where they were — as `credit` refuses, and `STO-45`: "An increment `LDG-38` discards moves
nothing". -/
@[req "LDG-38"]
def post (p : Params) (w : World) (observedFrom incrementEnd : Nat) (rate : Rat) : World :=
  let exact := charge p w observedFrom incrementEnd rate
  let posted := Meter.postedDebit exact w.roundingCredit
  let (entry, overflow) := Ledger.clamp w.remaining posted
  if refuses p w incrementEnd exact then w else
  { w with entries := w.entries ++ (if entry = 0 then [] else
              [{ tenant := w.tenant, kind := .usageDebit, sats := -entry,
                 key := usageKey p w incrementEnd, deposit := none, corrects := none }]),
           remaining := w.remaining - entry,
           deficiencies := w.deficiencies ++ (if overflow = 0 then [] else
              [{ clampedSats := overflow, absorbedSeconds := 0 }]),
           roundingCredit := Meter.nextCredit exact w.roundingCredit,
           mark := some (max (w.mark.getD 0) incrementEnd),
           charged := w.charged ++ (if start p w observedFrom < incrementEnd then
              [(start p w observedFrom, incrementEnd)] else []) }

inductive Event
  | advance (d : Nat)
  | enrol (t : TenantId)
  /-- `LDG-46`: one deposit, for a live tenant, with its expiry. -/
  | mint (d : DepositId) (t : TenantId) (expiresAt : Nat)
  /-- The work done for one deposit observed a settlement at it while it was watched. -/
  | settle (d : DepositId) (ref : PaymentRef) (rail : Rail) (sats : Int)
  /-- `LDG-51`: an on-chain payment at an expired deposit, "brought to the operator's attention" or
  found by a read that covers the whole wallet (`LDG-57`). -/
  | lateOnchain (d : DepositId) (ref : PaymentRef) (sats : Int)
  /-- `API-34`'s time-to-live reached the tenant. -/
  | reap (t : TenantId)
  /-- `WIR-42`. -/
  | attribution (d : DepositId) (t : TenantId)
  /-- `LDG-38`: one increment of the subject — where the observation takes itself to have begun,
  its end instant, and the rate in force throughout it. -/
  | post (observedFrom incrementEnd : Nat) (rate : Rat)
  /-- `LDG-38`: the subject recorded billable at an instant. -/
  | billable (at_ : Nat)
  deriving DecidableEq, Repr

def step (p : Params) (w : World) : Event → World
  | .advance n => { w with now := w.now + n }
  | .enrol t =>
    if w.live t || w.retired.contains t then w
    else { w with tenants := w.tenants ++ [{ id := t, status := .pending }] }
  | .mint d t expiresAt =>
    if !w.live t || (w.findDeposit d).isSome then w
    else { w with deposits := w.deposits ++ [{ id := d, tenant := t, expiresAt := expiresAt,
                                               attributedTo := none }] }
  | .settle d ref rail sats =>
    match w.findDeposit d with
    | some dep => if dep.watched w.now then credit p w dep ref rail sats else w
    | none => w
  | .lateOnchain d ref sats =>
    match w.findDeposit d with
    | some dep => credit p w dep ref .onchain sats
    | none => w
  | .reap t =>
    match w.tenants.find? (·.id = t) with
    | some tn =>
      if tn.status = .pending &&
         (!p.reapWaitsForWindow || !w.deposits.any fun d => d.creditedTenant = t && d.inWindow w)
      then { w with tenants := w.tenants.filter (·.id ≠ t), retired := w.retired ++ [t] } else w
    | none => w
  | .attribution d t =>
    match w.findDeposit d with
    | some dep => attribution p w dep t
    | none => w
  | .post observedFrom incrementEnd rate => post p w observedFrom incrementEnd rate
  | .billable at_ => seed p w at_

def run (p : Params) (w : World) (evs : List Event) : World := evs.foldl (step p) w

/-! ## What each step leaves alone -/

theorem activate_live (w : World) (t t' : TenantId) : (activate w t').live t = w.live t := by
  simp only [activate, World.live, List.any_map]
  congr 1; funext tn; simp only [Function.comp]; split <;> rfl

theorem credit_deposits (p : Params) (w : World) (d : Deposit) (ref : PaymentRef) (rail : Rail)
    (sats : Int) : (credit p w d ref rail sats).deposits = w.deposits := by
  simp only [credit]; split <;> rfl

theorem credit_live (p : Params) (w : World) (d : Deposit) (ref : PaymentRef) (rail : Rail)
    (sats : Int) (t : TenantId) : (credit p w d ref rail sats).live t = w.live t := by
  simp only [credit]; split
  · rfl
  · exact activate_live ..

theorem inWindow_credit (p : Params) (w : World) (d : Deposit) (ref : PaymentRef) (rail : Rail)
    (sats : Int) (dep : Deposit) :
    dep.inWindow (credit p w d ref rail sats) = dep.inWindow w := by
  simp only [credit]; split <;> rfl

theorem attribution_live (p : Params) (w : World) (d : Deposit) (t t' : TenantId) :
    (attribution p w d t').live t = w.live t := by
  simp only [attribution]; split
  · rfl
  · split
    · rfl
    · exact activate_live ..

theorem inWindow_attribution (p : Params) (w : World) (d : Deposit) (t : TenantId)
    (dep : Deposit) : dep.inWindow (attribution p w d t) = dep.inWindow w := by
  simp only [attribution]; split
  · rfl
  · split <;> rfl

/-! ## Lemmas on the lists -/

theorem findDeposit_id (w : World) (d : DepositId) (dep : Deposit)
    (h : w.findDeposit d = some dep) : dep.id = d := by
  unfold World.findDeposit at h; simpa using List.find?_some h

theorem findDeposit_mem (w : World) (d : DepositId) (dep : Deposit)
    (h : w.findDeposit d = some dep) : dep ∈ w.deposits := by
  unfold World.findDeposit at h; exact List.mem_of_find?_eq_some h

theorem sumFor_append (t : TenantId) (xs ys : List Entry) :
    sumFor t (xs ++ ys) = sumFor t xs + sumFor t ys := by
  simp [sumFor, List.filter_append, List.map_append, List.sum_append]

theorem float_append (xs ys : List Entry) : float (xs ++ ys) = float xs + float ys := by
  simp [float, List.map_append, List.sum_append]

theorem sumFor_activate (w : World) (t t' : TenantId) :
    sumFor t (activate w t').entries = sumFor t w.entries := rfl

/-- At a non-negative rate no increment's charge is negative: its seconds are a count. -/
theorem charge_nonneg (p : Params) (w : World) (observedFrom incrementEnd : Nat) (rate : Rat)
    (h : 0 ≤ rate) : 0 ≤ charge p w observedFrom incrementEnd rate :=
  Rat.mul_nonneg (Rat.natCast_nonneg) h

/-! ## The pairing, on the composed model -/

/-- `LDG-31` on the composed model: an increment, however it clamps, leaves the subject's
`available` unchanged — the entry and the decrement are the same clamped number. -/
@[req "LDG-31"]
theorem post_leaves_available_unchanged (p : Params) (w : World) (observedFrom incrementEnd : Nat)
    (rate : Rat) : (post p w observedFrom incrementEnd rate).available = w.available := by
  simp only [post, World.available, Ledger.clamp]
  split
  · rfl
  · simp only [sumFor_append]; split <;> simp [sumFor] <;> omega

/-- `LDG-38`'s recurrence through the clamp: on every world where `post` does not refuse the
increment, the credit after it is the recurrence's, and the commitment's remainder appears nowhere
in it. Whether `post` refuses can itself turn on the remainder — the key conflict counts only where
the clamped entry is not zero — so this premise reads the clamp's outcome;
`clamp_never_touches_credit_past_the_mark` states the conclusion under premises that do not. -/
@[req "LDG-38"]
theorem clamp_never_touches_credit (p : Params) (w : World) (observedFrom incrementEnd : Nat)
    (rate : Rat)
    (h : refuses p w incrementEnd (charge p w observedFrom incrementEnd rate) = false) :
    (post p w observedFrom incrementEnd rate).roundingCredit =
      Meter.nextCredit (charge p w observedFrom incrementEnd rate) w.roundingCredit := by
  simp [post, h]

/-- The clamp's remainder is a record and not an entry: for an increment `post` does not refuse,
what the subject was debited plus what the deficiency records is the computed debit, the remainder
absorbed no time (`LDG-66`), and the commitment never goes below zero. `h` reads the clamp's
outcome, as it does for `clamp_never_touches_credit`; `clamp_overflow_is_a_record_past_the_mark` is
the version whose premises do not. -/
@[req "LDG-66"]
theorem clamp_overflow_is_a_record (p : Params) (w : World) (observedFrom incrementEnd : Nat)
    (rate : Rat) (h : refuses p w incrementEnd (charge p w observedFrom incrementEnd rate) = false)
    (hr : 0 ≤ w.remaining) (hx : 0 ≤ rate) (hc : w.roundingCredit < 1) :
    let posted := Meter.postedDebit (charge p w observedFrom incrementEnd rate) w.roundingCredit
    let w' := post p w observedFrom incrementEnd rate
    sumFor w.tenant w'.entries - sumFor w.tenant w.entries
      - ((w'.deficiencies.drop w.deficiencies.length).map (·.clampedSats)).sum = -posted ∧
    (∀ df ∈ w'.deficiencies.drop w.deficiencies.length, df.absorbedSeconds = 0) ∧
    0 ≤ w'.remaining := by
  have hp := Meter.postedDebit_nonneg _ w.roundingCredit
    (charge_nonneg p w observedFrom incrementEnd rate hx) hc
  simp only [post, Ledger.clamp, h, Bool.false_eq_true, ite_false, sumFor_append,
             List.drop_append_of_le_length (Nat.le_refl _), List.drop_length, List.nil_append]
  refine ⟨?_, ?_, ?_⟩
  · split <;> split <;> simp_all [sumFor] <;> omega
  · intro df h; split at h <;> simp_all
  · omega

/-- Under the stated key, on a world carrying `World.markCovers` — the invariant
`mark_covers_every_key` preserves on every step — an increment ending past the mark is not refused,
whatever the commitment has left: the discard needs an end at or before the mark, and a held key
for this end would put the mark at or past it. -/
theorem not_refused_past_the_mark (p : Params) (hk : p.usageKeyFrom = .incrementEnd) (w : World)
    (hm : w.markCovers) (incrementEnd : Nat) (exact : Rat)
    (hn : w.mark.all (· < incrementEnd) = true) : refuses p w incrementEnd exact = false := by
  have hd : w.mark.any (incrementEnd ≤ ·) = false := by
    cases h : w.mark with
    | none => rfl
    | some m => simp only [h, Option.all_some, decide_eq_true_eq] at hn; simp; omega
  have hh : hasKey w w.tenant (usageKey p w incrementEnd) = false := by
    simp only [hasKey, usageKey, hk, List.any_eq_false, Bool.and_eq_true, decide_eq_true_eq]
    rintro e he ⟨-, hke⟩
    obtain ⟨m, hmk, hle⟩ := hm e he incrementEnd hke
    simp only [hmk, Option.all_some, decide_eq_true_eq] at hn
    omega
  simp [refuses, hd, hh]

/-- `LDG-38`: "`r` advances by `posted_debit_i` regardless" — `clamp_never_touches_credit` for
every remainder. The premises are the stated key, `World.markCovers` (the invariant
`mark_covers_every_key` preserves on every step) and an increment ending past the mark; none
mentions the commitment, so the credit after the increment is the recurrence's however the clamp
splits it. -/
@[req "LDG-38"]
theorem clamp_never_touches_credit_past_the_mark (p : Params)
    (hk : p.usageKeyFrom = .incrementEnd) (w : World) (hm : w.markCovers)
    (observedFrom incrementEnd : Nat) (rate : Rat) (hn : w.mark.all (· < incrementEnd) = true) :
    (post p w observedFrom incrementEnd rate).roundingCredit =
      Meter.nextCredit (charge p w observedFrom incrementEnd rate) w.roundingCredit :=
  clamp_never_touches_credit p w observedFrom incrementEnd rate
    (not_refused_past_the_mark p hk w hm incrementEnd _ hn)

/-- `clamp_overflow_is_a_record` for every non-negative remainder: its premises but `h`, and in
`h`'s place those of `clamp_never_touches_credit_past_the_mark`. `hr` is the one premise that
mentions the remainder, and it asks only its sign, never what the clamp leaves of it. -/
@[req "LDG-66"]
theorem clamp_overflow_is_a_record_past_the_mark (p : Params)
    (hk : p.usageKeyFrom = .incrementEnd) (w : World) (hm : w.markCovers)
    (observedFrom incrementEnd : Nat) (rate : Rat) (hn : w.mark.all (· < incrementEnd) = true)
    (hr : 0 ≤ w.remaining) (hx : 0 ≤ rate) (hc : w.roundingCredit < 1) :
    let posted := Meter.postedDebit (charge p w observedFrom incrementEnd rate) w.roundingCredit
    let w' := post p w observedFrom incrementEnd rate
    sumFor w.tenant w'.entries - sumFor w.tenant w.entries
      - ((w'.deficiencies.drop w.deficiencies.length).map (·.clampedSats)).sum = -posted ∧
    (∀ df ∈ w'.deficiencies.drop w.deficiencies.length, df.absorbedSeconds = 0) ∧
    0 ≤ w'.remaining :=
  clamp_overflow_is_a_record p w observedFrom incrementEnd rate
    (not_refused_past_the_mark p hk w hm incrementEnd _ hn) hr hx hc

/-! ## Credit and record are one transaction -/

/-- `STO-30`: every reachable state carries as many `payments` rows as `topup` entries — the step
that writes one writes the other, and no other step writes either. -/
@[req "STO-30"]
theorem payments_match_topups (p : Params) (w : World) (e : Event)
    (h : w.payments.length = (w.entries.filter (·.kind = .topup)).length) :
    (step p w e).payments.length = ((step p w e).entries.filter (·.kind = .topup)).length := by
  cases e with
  | advance n => exact h
  | enrol t => simp only [step]; split <;> exact h
  | mint d t x => simp only [step]; split <;> exact h
  | settle d ref rail sats =>
    simp only [step]
    split
    · split
      · simp only [credit]; split
        · exact h
        · simp [activate, List.filter_append, h]
      · exact h
    · exact h
  | lateOnchain d ref sats =>
    simp only [step]
    split
    · simp only [credit]; split
      · exact h
      · simp [activate, List.filter_append, h]
    · exact h
  | reap t => simp only [step]; split <;> (try split) <;> exact h
  | attribution d t =>
    simp only [step]
    split
    · simp only [attribution]
      split
      · exact h
      · split
        · exact h
        · simp only [activate, List.filter_append, List.length_append, h]
          have : ∀ ps : List Payment, ∀ (p : Params) (d : DepositId) (t : TenantId),
              ((ps.flatMap (correctionPair p d t)).filter (·.kind = .topup)).length = 0 := by
            intro ps p d t
            induction ps with
            | nil => rfl
            | cons x xs ih => simp [List.flatMap_cons, correctionPair, ih]
          simp [this]
    · exact h
  | post observedFrom incrementEnd rate =>
    simp only [step, post, Ledger.clamp]
    split
    · exact h
    · simp only [List.filter_append, List.length_append, h]; split <;> simp
  | billable at_ => simp only [step, seed]; split <;> (try split) <;> exact h

/-! ## Rail identity -/

/-- `STO-31`: "Watching for settlement MUST be idempotent and MUST tolerate replay from the rail",
with the key derived from the payment: crediting the same settlement twice is crediting it once,
on every world. -/
@[req "STO-31"]
theorem credit_idempotent (p : Params) (hp : p.keyFrom = .payment) (w : World) (d : Deposit)
    (ref : PaymentRef) (rail : Rail) (sats : Int) :
    credit p (credit p w d ref rail sats) d ref rail sats = credit p w d ref rail sats := by
  simp only [credit, topupKey, hp]
  split
  · simp [*]
  · simp [activate, hasKey, List.any_append]

/-- The same, through the watcher: a replayed settlement is a no-op. -/
@[req "STO-31"]
theorem settle_idempotent (p : Params) (hp : p.keyFrom = .payment) (w : World) (d : DepositId)
    (ref : PaymentRef) (rail : Rail) (sats : Int) :
    step p (step p w (.settle d ref rail sats)) (.settle d ref rail sats) =
      step p w (.settle d ref rail sats) := by
  cases hd : w.findDeposit d with
  | none => simp [step, hd]
  | some dep =>
    by_cases hw : dep.watched w.now = true
    · have hd' : (credit p w dep ref rail sats).findDeposit d = some dep := by
        simp only [credit]; split
        · exact hd
        · simpa [activate, World.findDeposit] using hd
      have hn : (credit p w dep ref rail sats).now = w.now := by
        simp only [credit]; split <;> rfl
      simp only [step, hd, hw, ite_true, hd', hn, credit_idempotent p hp]
    · simp [step, hd, hw]

/-! ## Expiry: watching ends, the binding does not -/

/-- `LDG-57`: no work is done for an expired deposit, so that work observes no settlement at it. An
on-chain payment the rail reports without such work is `lateOnchain`'s. A Lightning settlement from
before the expiry can also be replayed after it, since `STO-31` says "a node replays invoice
settlements on reconnect", and the model does not have that case. -/
@[req "LDG-57"]
theorem settle_only_while_watched (p : Params) (w : World) (d : DepositId) (dep : Deposit)
    (hd : w.findDeposit d = some dep) (h : dep.watched w.now = false)
    (ref : PaymentRef) (rail : Rail) (sats : Int) :
    step p w (.settle d ref rail sats) = w := by
  simp [step, hd, h]

/-- `LDG-51`: "A payment arriving at an expired deposit's address, for a live tenant, MUST be
credited if it is observed at all" — the late payment is credited through the binding, which
`Deposit.creditedTenant` reads with no clock, to the tenant the deposit names. -/
@[req "LDG-51"]
theorem late_payment_credited_through_binding (p : Params) (hp : p.keyFrom = .payment) (w : World)
    (d : DepositId) (dep : Deposit) (hd : w.findDeposit d = some dep) (ref : PaymentRef)
    (sats : Int) (hk : hasKey w dep.creditedTenant (.payment ref) = false)
    (hr : w.payments.any (·.ref = ref) = false) :
    (step p w (.lateOnchain d ref sats)).entries =
      w.entries ++ [{ tenant := dep.creditedTenant, kind := .topup, sats := sats,
                      key := .payment ref, deposit := some d, corrects := none }] := by
  simp [step, hd, credit, topupKey, hp, hk, hr, activate, findDeposit_id w d dep hd]

/-- `LDG-54`: "after it, the payment cannot be made" — every Lightning payment on record was
observed before its deposit expired, and every step keeps it so. -/
@[req "LDG-54"]
theorem lightning_paid_before_expiry (p : Params) (w : World) (e : Event)
    (h : ∀ pm ∈ w.payments, pm.rail = .lightning →
      ∃ dep ∈ w.deposits, dep.id = pm.deposit ∧ pm.observedAt < dep.expiresAt) :
    ∀ pm ∈ (step p w e).payments, pm.rail = .lightning →
      ∃ dep ∈ (step p w e).deposits, dep.id = pm.deposit ∧ pm.observedAt < dep.expiresAt := by
  cases e with
  | advance n => simpa [step] using h
  | enrol t => simp only [step]; split <;> simpa using h
  | mint d t x =>
    simp only [step]; split
    · exact h
    · intro pm hpm hl
      obtain ⟨dep, hdep, hid, hlt⟩ := h pm (by simpa using hpm) hl
      exact ⟨dep, by simp [hdep], hid, hlt⟩
  | settle d ref rail sats =>
    simp only [step]
    split
    · rename_i dep hd
      split
      · rename_i hw
        simp only [credit]; split
        · exact h
        · intro pm hpm hl
          simp only [activate, List.mem_append, List.mem_singleton] at hpm
          rcases hpm with hpm | rfl
          · exact h pm hpm hl
          · exact ⟨dep, findDeposit_mem w d dep hd, rfl, by simpa [Deposit.watched] using hw⟩
      · exact h
    · exact h
  | lateOnchain d ref sats =>
    simp only [step]
    split
    · simp only [credit]; split
      · exact h
      · intro pm hpm hl
        simp only [activate, List.mem_append, List.mem_singleton] at hpm
        rcases hpm with hpm | rfl
        · exact h pm hpm hl
        · simp at hl
    · exact h
  | reap t => simp only [step]; split <;> (try split) <;> simpa using h
  | attribution d t =>
    simp only [step]
    split
    · rename_i dep hd
      simp only [attribution]
      split
      · exact h
      · split
        · exact h
        · intro pm hpm hl
          obtain ⟨dep', hdep', hid, hlt⟩ := h pm hpm hl
          refine ⟨if dep'.id = dep.id then { dep' with attributedTo := some t } else dep', ?_, ?_, ?_⟩
          · exact List.mem_map_of_mem hdep'
          · split <;> exact hid
          · split <;> exact hlt
    · exact h
  | post observedFrom incrementEnd rate => simp only [step, post]; split <;> exact h
  | billable at_ => simp only [step, seed]; split <;> (try split) <;> exact h

/-! ## The tenant -/

/-- `API-58`: "A funded tenant MUST be suspended, never deleted" — the reap refuses an active
tenant. -/
@[req "API-58"]
theorem reap_refuses_active (p : Params) (w : World) (t : TenantId) (tn : Tenant)
    (hf : w.tenants.find? (·.id = t) = some tn) (ha : tn.status = .active) :
    step p w (.reap t) = w := by
  simp [step, hf, ha]

/-- `API-34`: "a tenant MUST NOT be deleted while any deposit of its own remains inside that
window" — with the guard, the reap of a tenant one of whose deposits is inside its window is
refused. -/
@[req "API-34"]
theorem reap_waits_for_window (p : Params) (hp : p.reapWaitsForWindow = true) (w : World)
    (t : TenantId) (dep : Deposit) (hdep : dep ∈ w.deposits) (hct : dep.creditedTenant = t)
    (hw : dep.inWindow w = true) :
    step p w (.reap t) = w := by
  simp only [step]
  split
  · have : w.deposits.any (fun d => d.creditedTenant = t && d.inWindow w) = true := by
      simp only [List.any_eq_true]; exact ⟨dep, hdep, by simp [hct, hw]⟩
    simp [hp, this]
  · rfl

/-- `API-42`: "A tenant MUST NOT be deleted while a payment attributable to it is in flight" — the
invariant `API-34`'s floor buys: every deposit inside its window resolves to a live tenant, on
every world where it did before. `in_window_settlement_attributed` is what it says about a
settlement. -/
@[req "API-42"]
theorem in_window_deposit_has_live_tenant (p : Params) (hp : p.reapWaitsForWindow = true)
    (w : World) (e : Event)
    (h : ∀ dep ∈ w.deposits, dep.inWindow w = true → w.live dep.creditedTenant = true) :
    ∀ dep ∈ (step p w e).deposits, dep.inWindow (step p w e) = true →
      (step p w e).live dep.creditedTenant = true := by
  cases e with
  | advance n =>
    intro dep hdep hw
    simp only [step] at hdep hw ⊢
    exact h dep hdep (by simp only [Deposit.inWindow] at hw ⊢; simp at hw ⊢; omega)
  | enrol t =>
    simp only [step]; split
    · exact h
    · intro dep hdep hw
      have := h dep hdep hw
      simp only [World.live, List.any_append] at this ⊢; simp [this]
  | mint d t x =>
    simp only [step]; split
    · exact h
    · rename_i hm
      have hlt : w.live t = true := by revert hm; cases w.live t <;> simp
      intro dep hdep hw
      simp only [List.mem_append, List.mem_singleton] at hdep
      rcases hdep with hdep | rfl
      · exact h dep hdep hw
      · exact hlt
  | settle d ref rail sats =>
    simp only [step]
    split
    · split
      · intro dep hdep hw
        rw [credit_deposits] at hdep
        rw [inWindow_credit] at hw
        rw [credit_live]
        exact h dep hdep hw
      · exact h
    · exact h
  | lateOnchain d ref sats =>
    simp only [step]
    split
    · intro dep hdep hw
      rw [credit_deposits] at hdep
      rw [inWindow_credit] at hw
      rw [credit_live]
      exact h dep hdep hw
    · exact h
  | reap t =>
    simp only [step]
    split
    · split
      · rename_i hc
        intro dep hdep hw
        have hw' : dep.inWindow w = true := hw
        simp only [hp, Bool.not_true, Bool.false_or, Bool.and_eq_true, decide_eq_true_eq,
                   Bool.not_eq_true', List.any_eq_false] at hc
        have hlive := h dep hdep hw'
        have hne : dep.creditedTenant ≠ t := by
          intro heq; have := hc.2 dep hdep; simp [heq, hw'] at this
        simp only [World.live, List.any_eq_true, List.mem_filter] at hlive ⊢
        obtain ⟨tn, htn, hid⟩ := hlive
        exact ⟨tn, ⟨htn, by simp at hid; simp [hid, hne]⟩, hid⟩
      · exact h
    · exact h
  | attribution d t =>
    simp only [step]
    split
    · rename_i dep0 hd
      intro dep hdep hw
      rw [attribution_live]
      rw [inWindow_attribution] at hw
      simp only [attribution] at hdep
      split at hdep
      · exact h dep hdep hw
      · rename_i hg
        have hlt : w.live t = true := by revert hg; cases w.live t <;> simp
        split at hdep
        · exact h dep hdep hw
        · simp only [activate, List.mem_map] at hdep
          obtain ⟨dep', hdep', rfl⟩ := hdep
          by_cases hid : dep'.id = dep0.id
          · simp only [hid, ite_true] at hw ⊢
            exact hlt
          · simp only [hid, ite_false] at hw ⊢
            exact h dep' hdep' hw
    · exact h
  | post observedFrom incrementEnd rate => simp only [step, post]; split <;> exact h
  | billable at_ => simp only [step, seed]; split <;> (try split) <;> exact h

/-- On a world carrying the invariant, a settlement at a deposit inside its window is credited to
a live tenant, and the tenant is live after the credit. -/
@[req "API-42"]
theorem in_window_settlement_attributed (p : Params) (w : World)
    (h : ∀ dep ∈ w.deposits, dep.inWindow w = true → w.live dep.creditedTenant = true)
    (d : DepositId) (dep : Deposit) (hd : w.findDeposit d = some dep) (hw : dep.inWindow w = true)
    (ref : PaymentRef) (rail : Rail) (sats : Int) :
    w.live dep.creditedTenant = true ∧
    (credit p w dep ref rail sats).live dep.creditedTenant = true := by
  have := h dep (findDeposit_mem w d dep hd) hw
  exact ⟨this, by rw [credit_live]; exact this⟩

/-- `LDG-43`: a late payment for a tenant that no longer exists "MUST be recorded as unattributed
and MUST NOT be silently dropped" — the entry is appended, and the join says unattributed. -/
@[req "LDG-43"]
theorem late_payment_recorded_unattributed (p : Params) (hp : p.keyFrom = .payment) (w : World)
    (d : DepositId) (dep : Deposit) (hd : w.findDeposit d = some dep) (ref : PaymentRef)
    (sats : Int) (hk : hasKey w dep.creditedTenant (.payment ref) = false)
    (hr : w.payments.any (·.ref = ref) = false)
    (hdead : w.live dep.creditedTenant = false) :
    let w' := step p w (.lateOnchain d ref sats)
    w'.entries.length = w.entries.length + 1 ∧
    ∀ e ∈ w'.entries.drop w.entries.length, w'.unattributed e = true := by
  have hl : (step p w (.lateOnchain d ref sats)).live dep.creditedTenant = false := by
    simp only [step, hd]; rw [credit_live]; exact hdead
  simp only [late_payment_credited_through_binding p hp w d dep hd ref sats hk hr,
             List.length_append, List.length_singleton, List.drop_append_of_le_length (Nat.le_refl _),
             List.drop_length, List.nil_append, List.mem_singleton, forall_eq, World.unattributed]
  exact ⟨trivial, by simp [hl]⟩

/-! ## Attribution -/

/-- `WIR-42`: the pairs sum to nothing — "it is a ledger transfer, not a flag", and `LDG-17`'s
float is what it was. On every world, whether the call applied or not. -/
@[req "WIR-42"]
theorem attribution_conserves_float (p : Params) (w : World) (d : Deposit) (t : TenantId) :
    float (attribution p w d t).entries = float w.entries := by
  simp only [attribution]
  split
  · rfl
  · split
    · rfl
    · simp only [activate, float_append]
      have : ∀ ps : List Payment,
          float (ps.flatMap (correctionPair p d.id t)) = 0 := by
        intro ps; induction ps with
        | nil => rfl
        | cons x xs ih =>
          rw [List.flatMap_cons, float_append, ih]
          simp only [correctionPair, float, List.map_cons, List.map_nil, List.sum_cons, List.sum_nil]
          omega
      simp [this]

/-- `WIR-42`: "one `correction` pair per settled payment", each negative entry "naming the original
credit it corrects" — where the call applies (a live target, a reaped source, no target persisted
yet, no key collision) the entries it appends are two per payment of the deposit, every one a
`correction` carrying the deposit and naming that payment's own entry. -/
@[req "WIR-42"]
theorem attribution_names_each_credit (p : Params) (w : World) (d : Deposit) (t : TenantId)
    (hg : (!w.live t || w.live d.tenant || d.attributedTo.isSome) = false)
    (hc : ((w.payments.filter (·.deposit = d.id)).flatMap (correctionPair p d.id t)).any
            (fun e => hasKey w e.tenant e.key) = false) :
    (attribution p w d t).entries =
      w.entries ++ (w.payments.filter (·.deposit = d.id)).flatMap (correctionPair p d.id t) ∧
    ((w.payments.filter (·.deposit = d.id)).flatMap (correctionPair p d.id t)).length =
      2 * (w.payments.filter (·.deposit = d.id)).length ∧
    ∀ e ∈ (w.payments.filter (·.deposit = d.id)).flatMap (correctionPair p d.id t),
      e.kind = .correction ∧ e.deposit = some d.id ∧
      ∃ pm ∈ w.payments.filter (·.deposit = d.id),
        e.corrects = some pm.entry ∧ (e.sats = -pm.sats ∨ e.sats = pm.sats) := by
  refine ⟨by simp only [attribution, hg, hc, Bool.false_eq_true, ite_false]; rfl, ?_⟩
  generalize w.payments.filter (·.deposit = d.id) = ps
  induction ps with
  | nil => simp
  | cons x xs ih =>
    obtain ⟨hl, hm⟩ := ih
    constructor
    · simp only [List.flatMap_cons, List.length_append, List.length_cons, hl, correctionPair,
                 List.length_nil]
      omega
    · intro e he
      simp only [List.flatMap_cons, List.mem_append, correctionPair, List.mem_cons,
                 List.not_mem_nil, or_false] at he
      rcases he with (rfl | rfl) | he
      · exact ⟨rfl, rfl, x, List.mem_cons_self .., rfl, Or.inl rfl⟩
      · exact ⟨rfl, rfl, x, List.mem_cons_self .., rfl, Or.inr rfl⟩
      · obtain ⟨h1, h2, pm, hpm, h3⟩ := hm e he
        exact ⟨h1, h2, pm, List.mem_cons_of_mem _ hpm, h3⟩

/-- `WIR-42`: "Attribution MUST be idempotent per deposit" — with the target persisted, a second
call, to any tenant, appends nothing. -/
@[req "WIR-42"]
theorem attribution_idempotent_per_deposit (p : Params) (w : World) (d : Deposit)
    (h : d.attributedTo.isSome = true) (t : TenantId) :
    attribution p w d t = w := by
  simp [attribution, h]

/-- `LDG-43`: "a payment settling after that call is credited to that tenant directly as an
ordinary `topup` — no correction pair". -/
@[req "LDG-43"]
theorem settle_after_attribution_is_a_topup (p : Params) (hp : p.keyFrom = .payment) (w : World)
    (d : Deposit) (t : TenantId) (ha : d.attributedTo = some t) (ref : PaymentRef) (rail : Rail)
    (sats : Int) (hk : hasKey w t (.payment ref) = false)
    (hr : w.payments.any (·.ref = ref) = false) :
    (credit p w d ref rail sats).entries =
      w.entries ++ [{ tenant := t, kind := .topup, sats := sats, key := .payment ref,
                      deposit := some d.id, corrects := none }] := by
  simp [credit, topupKey, hp, Deposit.creditedTenant, ha, hk, hr, activate]

/-- "A `correction` leaves the meter's state untouched" (`LDG-38`): an attribution, applied or
refused, moves neither `r`, the mark nor the commitment's remainder — `LDG-72`: "A `correction`
does **not** touch this record". -/
@[req "LDG-38"]
theorem attribution_leaves_meter_untouched (p : Params) (w : World) (d : Deposit) (t : TenantId) :
    (attribution p w d t).roundingCredit = w.roundingCredit ∧
    (attribution p w d t).mark = w.mark ∧ (attribution p w d t).remaining = w.remaining := by
  simp only [attribution]; split
  · exact ⟨rfl, rfl, rfl⟩
  · split
    · exact ⟨rfl, rfl, rfl⟩
    · exact ⟨rfl, rfl, rfl⟩

/-- An attribution writes no `usage_debit` key: every one it could collide with is where it was. -/
theorem attribution_hasKey_usage (p : Params) (w : World) (d : Deposit) (t x : TenantId)
    (s : Subject) (period : Nat) (k : Kind) (n : Nat) :
    hasKey (attribution p w d t) x (.usage s period k n) = hasKey w x (.usage s period k n) := by
  simp only [attribution]; split
  · rfl
  · split
    · rfl
    · simp only [hasKey, activate, List.any_append, Bool.or_eq_left_iff_imp]
      intro hc
      simp only [List.any_eq_true, List.mem_flatMap, correctionPair] at hc
      obtain ⟨e, ⟨pm, _, he⟩, hk⟩ := hc
      simp only [List.mem_cons, List.not_mem_nil, or_false] at he
      rcases he with rfl | rfl <;> split at hk <;> simp at hk

/-- The same, composed: "the next increment posts `ceil(exact − r)` exactly as it would have" — the
increment after a correction leaves the same credit and debits the subject the same amount as
the increment without it, under the stated key. `hk` is the statement's scope, not a weakening:
the world is arbitrary, and under the posting index the key `post` derives is the entry count,
which an attribution that posts a pair changes, so the two posts derive different keys — and a
world holding one and not the other can refuse one post and admit the other. -/
@[req "LDG-38"]
theorem correction_then_post_posts_the_same (p : Params) (hk : p.usageKeyFrom = .incrementEnd)
    (w : World) (d : Deposit) (t : TenantId) (observedFrom incrementEnd : Nat) (rate : Rat) :
    let w₁ := post p (attribution p w d t) observedFrom incrementEnd rate
    let w₂ := post p w observedFrom incrementEnd rate
    w₁.roundingCredit = w₂.roundingCredit ∧ w₁.remaining = w₂.remaining ∧
    sumFor w.tenant w₁.entries - sumFor w.tenant (attribution p w d t).entries =
      sumFor w.tenant w₂.entries - sumFor w.tenant w.entries := by
  obtain ⟨hc, hm, hr⟩ := attribution_leaves_meter_untouched p w d t
  have hs : (attribution p w d t).subject = w.subject ∧ (attribution p w d t).period = w.period ∧
      (attribution p w d t).tenant = w.tenant ∧
      (attribution p w d t).periodStart = w.periodStart := by
    simp only [attribution]; split
    · exact ⟨rfl, rfl, rfl, rfl⟩
    · split <;> exact ⟨rfl, rfl, rfl, rfl⟩
  obtain ⟨hs, hp, ht, hps⟩ := hs
  have hch : charge p (attribution p w d t) observedFrom incrementEnd rate =
      charge p w observedFrom incrementEnd rate := by simp only [charge, start, hm, hps]
  simp only [post, refuses, usageKey, hch, hk, hc, hm, hr, hs, hp, ht,
             attribution_hasKey_usage, Ledger.clamp]
  split <;> simp_all [sumFor_append]; omega

/-! ## The increment key and the high-water mark -/

/-- An increment either is refused whole or leaves the mark at least its own end. -/
theorem post_refused_or_marked (p : Params) (w : World) (observedFrom incrementEnd : Nat)
    (rate : Rat) : post p w observedFrom incrementEnd rate = w ∨
      (post p w observedFrom incrementEnd rate).mark = some (max (w.mark.getD 0) incrementEnd) := by
  simp only [post, Ledger.clamp]; split
  · exact Or.inl rfl
  · exact Or.inr rfl

/-- With the discard, an increment ending at or before the mark is refused whole, on every
world. -/
theorem post_discarded (p : Params) (hp : p.markDiscards = true) (w : World)
    (observedFrom incrementEnd : Nat) (rate : Rat) (h : w.mark.any (incrementEnd ≤ ·) = true) :
    post p w observedFrom incrementEnd rate = w := by
  simp [post, refuses, hp, h]

/-- `LDG-38`: "an increment whose end instant is at or before that mark MUST be discarded, not
posted" — with the discard, a replayed increment is a no-op on every world, whatever key the first
posting took and whether or not it wrote an entry. -/
@[req "LDG-38"]
theorem post_replay_discarded (p : Params) (hp : p.markDiscards = true) (w : World)
    (observedFrom incrementEnd : Nat) (rate : Rat) :
    step p (step p w (.post observedFrom incrementEnd rate))
        (.post observedFrom incrementEnd rate) =
      step p w (.post observedFrom incrementEnd rate) := by
  simp only [step]
  rcases post_refused_or_marked p w observedFrom incrementEnd rate with h | h
  · rw [h]; exact h
  · exact post_discarded p hp _ observedFrom incrementEnd rate (by simp [h]; omega)

/-- `LDG-72`'s one-sided check is kept by every step: an increment leaves the mark at least its
own end whether or not it writes an entry, and no other step writes a `usage_debit` key or moves
the mark. Under the posting index the key an increment writes encodes no end, so there the step
adds nothing for the check to cover. -/
@[req "LDG-72"]
theorem mark_covers_every_key (p : Params) (w : World) (e : Event) (h : w.markCovers) :
    (step p w e).markCovers := by
  have hcredit : ∀ (dep : Deposit) ref rail sats, (credit p w dep ref rail sats).markCovers := by
    intro dep ref rail sats
    unfold World.markCovers at h ⊢
    simp only [credit]; split
    · exact h
    · intro e he n hn
      simp only [activate, List.mem_append, List.mem_singleton] at he
      rcases he with he | rfl
      · exact h e he n hn
      · simp only [topupKey] at hn; split at hn <;> simp at hn
  cases e with
  | advance n => exact h
  | enrol t => simp only [step]; split <;> exact h
  | mint d t x => simp only [step]; split <;> exact h
  | settle d ref rail sats =>
    simp only [step]; split
    · split
      · exact hcredit _ _ _ _
      · exact h
    · exact h
  | lateOnchain d ref sats =>
    simp only [step]; split
    · exact hcredit _ _ _ _
    · exact h
  | reap t => simp only [step]; split <;> (try split) <;> exact h
  | attribution d t =>
    unfold World.markCovers at h ⊢
    simp only [step]; split
    · simp only [attribution]; split
      · exact h
      · split
        · exact h
        · intro e he n hn
          simp only [activate, List.mem_append] at he
          rcases he with he | he
          · exact h e he n hn
          · simp only [List.mem_flatMap, correctionPair] at he
            obtain ⟨pm, _, he⟩ := he
            simp only [List.mem_cons, List.not_mem_nil, or_false] at he
            rcases he with rfl | rfl <;> split at hn <;> simp at hn
    · exact h
  | billable at_ =>
    unfold World.markCovers at h ⊢
    simp only [step, seed]; split
    · split
      · rename_i u hu
        intro e he n hn
        obtain ⟨m, hm, -⟩ := h e he n hn
        have := (firstUnit_some p w at_ u hu).1
        simp [this] at hm
      · intro e he n hn
        obtain ⟨m, hm, hle⟩ := h e he n hn
        exact ⟨_, rfl, by simp [hm]; omega⟩
    · exact h
  | post observedFrom incrementEnd rate =>
    unfold World.markCovers at h ⊢
    simp only [step, post, Ledger.clamp]; split
    · exact h
    · intro e he n hn
      simp only [List.mem_append] at he
      rcases he with he | he
      · obtain ⟨m, hm, hle⟩ := h e he n hn
        exact ⟨_, rfl, by simp [hm]; omega⟩
      · split at he
        · simp at he
        · simp only [List.mem_singleton] at he
          subst he
          simp only [usageKey] at hn
          split at hn
          · simp only [Key.usage.injEq] at hn
            exact ⟨_, rfl, by omega⟩
          · simp at hn

/-! ## Where an increment starts -/

/-- `LDG-38`: "the discard above is the case with nothing left after the mark" — under the start
rule an increment ending at or before the mark has no seconds and no charge, whatever it observed
and at any rate. -/
@[req "LDG-38"]
theorem nothing_left_at_or_before_the_mark (p : Params) (hp : p.startsAtMark = true) (w : World)
    (m : Nat) (hm : w.mark = some m) (observedFrom incrementEnd : Nat) (rate : Rat)
    (h : incrementEnd ≤ m) : charge p w observedFrom incrementEnd rate = 0 := by
  simp [charge, Period.Increment.exact, start, hp, hm, Nat.sub_eq_zero_of_le h]

/-- The charged intervals lie in posting order, each ending where or before the next starts, and
none ends past the mark. -/
def World.chargedInOrder (w : World) : Prop :=
  w.charged.Pairwise (fun a b => a.2 ≤ b.1) ∧ ∀ i ∈ w.charged, ∃ m, w.mark = some m ∧ i.2 ≤ m

/-- Under the start rule every step keeps `World.chargedInOrder`: a posting's interval starts at
the mark, which no earlier interval ends past, and a seed only raises the mark. -/
theorem charged_in_order_step (p : Params) (hp : p.startsAtMark = true) (w : World) (e : Event)
    (h : w.chargedInOrder) : (step p w e).chargedInOrder := by
  have hcredit : ∀ (dep : Deposit) ref rail sats,
      (credit p w dep ref rail sats).chargedInOrder := by
    intro dep ref rail sats
    simp only [credit]; split <;> exact h
  cases e with
  | advance n => exact h
  | enrol t => simp only [step]; split <;> exact h
  | mint d t x => simp only [step]; split <;> exact h
  | settle d ref rail sats =>
    simp only [step]; split
    · split
      · exact hcredit _ _ _ _
      · exact h
    · exact h
  | lateOnchain d ref sats =>
    simp only [step]; split
    · exact hcredit _ _ _ _
    · exact h
  | reap t => simp only [step]; split <;> (try split) <;> exact h
  | attribution d t =>
    simp only [step]; split
    · simp only [attribution]; split
      · exact h
      · split <;> exact h
    · exact h
  | billable at_ =>
    simp only [step, seed]; split
    · split
      · rename_i u hu
        refine ⟨h.1, fun i hi => ?_⟩
        obtain ⟨m, hm, -⟩ := h.2 i hi
        have := (firstUnit_some p w at_ u hu).1
        simp [this] at hm
      · refine ⟨h.1, fun i hi => ?_⟩
        obtain ⟨m, hm, hle⟩ := h.2 i hi
        exact ⟨_, rfl, by simp [hm]; omega⟩
    · exact h
  | post observedFrom incrementEnd rate =>
    simp only [step, post, Ledger.clamp]; split
    · exact h
    · obtain ⟨ho, hb⟩ := h
      unfold World.chargedInOrder
      simp only [start, hp, ↓reduceIte]
      split
      · rename_i hlt
        refine ⟨List.pairwise_append.mpr ⟨ho, by simp, fun a ha b hb' => ?_⟩, fun i hi => ?_⟩
        · simp only [List.mem_singleton] at hb'
          subst hb'
          obtain ⟨m, hm, hle⟩ := hb a ha
          simpa [hm] using hle
        · simp only [List.mem_append, List.mem_singleton] at hi
          rcases hi with hi | rfl
          · obtain ⟨m, hm, hle⟩ := hb i hi
            exact ⟨_, rfl, by simp [hm]; omega⟩
          · exact ⟨_, rfl, by simp; omega⟩
      · simp only [List.append_nil]
        refine ⟨ho, fun i hi => ?_⟩
        obtain ⟨m, hm, hle⟩ := hb i hi
        exact ⟨_, rfl, by simp [hm]; omega⟩

/-- `LDG-38`: "An increment MUST start at the subject's latest high-water mark" — under the rule,
from any world whose charged intervals are in order (one that has charged nothing is), through any
events, no second lies inside two charged intervals: nothing is charged twice, whatever each
posting observed, whether or not the discard or the seed is on, and under either key.

What it does not cover: `World.charged` is the seconds each posting priced, not the satoshis, so it
says nothing of the rounding or the clamp; one subject, one open period and one rate per increment,
so not the split at a boundary or the latest mark read across rows (`LDG-72`); a mark moved back by
a restore (`STO-54`), after which the same seconds are priced again against a ledger that rolled
back with it. This theorem alone is one-sided; `lifecycle_coverage` below adds coverage for
well-formed entry/tick/exit traces. Without the rule it is false:
`Provisiond.Witnesses.remeter_charged_twice_without_the_start_rule`. -/
@[req "LDG-38"]
theorem no_second_charged_twice (p : Params) (hp : p.startsAtMark = true) (w : World)
    (h : w.chargedInOrder) (evs : List Event) :
    (run p w evs).charged.Pairwise
      (fun a b => ∀ t, ¬ (a.1 ≤ t ∧ t < a.2 ∧ b.1 ≤ t ∧ t < b.2)) := by
  have hrun : (run p w evs).chargedInOrder := by
    unfold run
    induction evs generalizing w with
    | nil => exact h
    | cons e es ih => exact ih _ (charged_in_order_step p hp w e h)
  exact hrun.1.imp (fun hab t ht => by omega)


/-! ## Completed billable spans

`LifecycleTrace` is the validity relation: chronological entries, ticks only while billable,
exit only while billable, re-entry only after exit, release only after a stop. The seed and
posting operations are the existing ones. The trace requires a non-quarantined initial subject and
contains no outage, restore, period change or provider calls. Its rates are nonnegative and each posting has one rate.
The initial world has an empty priced-interval history and a consistent mark/key relation. It
may have a mark at the initial cursor or no mark before its first entry; that entry executes
`seed`. These are input-state hypotheses, not an assumed coverage conclusion. -/

/-- The exit's meter write (`LDG-38`), before any commitment release. The off position retains
an executable stop without posting. Stop recording itself is the `LifecycleTrace.exit` transition.
A quarantined exit records its stop externally and leaves this money/meter world untouched. -/
@[req "LDG-38"]
def exitSubject (p : Params) (w : World) (boundary : Nat) (rate : Rat) : World :=
  if w.quarantined then w else if p.exitPosts then post p w boundary boundary rate else w

/-- `LDG-38`: "posted entries stand" when a supplied stop boundary falls at or behind the
subject's mark. This one-subject model leaves the entire money/meter world unchanged in that
case; it does not establish how the boundary was learned, or specify a future corrective credit. -/
@[req "LDG-38"]
theorem late_stop_preserves_posted (p : Params) (hp : p.markDiscards = true) (w : World)
    (boundary : Nat) (rate : Rat) (h : w.mark.any (boundary ≤ ·) = true) :
    exitSubject p w boundary rate = w := by
  by_cases hq : w.quarantined
  · simp [exitSubject, hq]
  · by_cases hx : p.exitPosts
    · simpa [exitSubject, hq, hx] using post_discarded p hp w boundary boundary rate h
    · simp [exitSubject, hq, hx]

/-- `LDG-72`: a quarantined exit changes no entry, commitment or meter state. Stop recording
and deletion completion are external to this one-subject money world. -/
@[req "LDG-72"]
theorem quarantined_exit_untouched (p : Params) (w : World) (boundary : Nat) (rate : Rat)
    (hq : w.quarantined = true) : exitSubject p w boundary rate = w := by
  simp [exitSubject, hq]

theorem post_quarantined (p : Params) (w : World) (observed at_ : Nat) (rate : Rat) :
    (post p w observed at_ rate).quarantined = w.quarantined := by
  simp only [post]; split <;> rfl

/-- The one-subject release (`LDG-32`), used by the ordered trace and by `exitAndRelease`. -/
@[req "LDG-32"]
def release (w : World) : World := { w with remaining := 0 }

/-- The exit that also releases authority (`LDG-38`, `LDG-32`). Both orders execute the same
money operations; only their order differs. With the guard off a still-funded tail meets the
clamp after release has removed its authority. This operation does not assume a stopped world. -/
@[req "LDG-38", req "LDG-32"]
def exitAndRelease (p : Params) (w : World) (boundary : Nat) (rate : Rat) : World :=
  if p.closeBeforeRelease then release (exitSubject p w boundary rate)
  else exitSubject p (release w) boundary rate

/-- Enabled ordering preserves the input authority for the entire closing post. -/
@[req "LDG-38", req "LDG-32"]
theorem exit_closes_before_release (p : Params) (h : p.closeBeforeRelease = true)
    (w : World) (boundary : Nat) (rate : Rat) :
    exitAndRelease p w boundary rate = release (exitSubject p w boundary rate) := by
  simp [exitAndRelease, h]

/-- A second is in a half-open interval; this records pricing coverage, not a satoshi debit. -/
def Inside (t : Nat) (i : Nat × Nat) : Prop := i.1 ≤ t ∧ t < i.2

def Covered (xs : List (Nat × Nat)) (t : Nat) : Prop := ∃ i ∈ xs, Inside t i

/-- Well-formed sequences of entries, ticks, exits and optional releases for one non-quarantined
subject. `cursor` orders observations; `active` is the current seed; `spans` records completed
seed-to-stop spans; `stopped` admits release only after an exit, never on an active subject.
Temporary exits do not require release before re-entry. -/
@[req "LDG-38"]
inductive LifecycleTrace (p : Params) (initial : World) (origin : Nat) :
    World → Nat → Option Nat → List (Nat × Nat) → Option Nat → Prop
  | initial (notQuarantined : initial.quarantined = false) :
      LifecycleTrace p initial origin initial origin none [] none
  | enter {w cursor spans stopped} (prior : LifecycleTrace p initial origin w cursor none spans stopped)
      (at_ : Nat) (ordered : cursor ≤ at_) :
      LifecycleTrace p initial origin (seed p w at_) at_ (some at_) spans none
  | tick {w cursor begin spans} (prior : LifecycleTrace p initial origin w cursor (some begin) spans none)
      (at_ : Nat) (rate : Rat) (ordered : cursor ≤ at_) (priced : 0 ≤ rate) :
      LifecycleTrace p initial origin (post p w cursor at_ rate) at_ (some begin) spans none
  | exit {w cursor begin spans} (prior : LifecycleTrace p initial origin w cursor (some begin) spans none)
      (at_ : Nat) (rate : Rat) (ordered : cursor ≤ at_) (priced : 0 ≤ rate) :
      LifecycleTrace p initial origin (exitSubject p w at_ rate) at_ none (spans ++ [(begin, at_)]) (some at_)
  | release {w cursor spans boundary}
      (prior : LifecycleTrace p initial origin w cursor none spans (some boundary)) :
      LifecycleTrace p initial origin (release w) cursor none spans (some boundary)

/-- The posting at a boundary, from any mark: it leaves the mark at the greater of the mark and the
boundary, and adds the interval from the mark to the boundary where there is one. A boundary at or
before the mark is a whole-state discard, including zero-entry postings. -/
theorem post_partition (p : Params) (hs : p.startsAtMark = true)
    (hk : p.usageKeyFrom = .incrementEnd) (hd : p.markDiscards = true)
    (w : World) (M at_ observed : Nat) (rate : Rat)
    (hm : w.mark = some M) (hc : w.markCovers) :
    (post p w observed at_ rate).mark = some (max M at_) ∧
    (post p w observed at_ rate).charged =
      w.charged ++ (if M < at_ then [(M, at_)] else []) := by
  by_cases h : M < at_
  · have hn := not_refused_past_the_mark p hk w hc at_ (charge p w observed at_ rate)
        (by simp [hm, h])
    simp [post, hn, start, hs, hm, h]
  · have he : at_ ≤ M := by omega
    rw [post_discarded p hd w observed at_ rate (by simp [hm, he])]
    simp [hm, h, Nat.max_eq_left he]

/-- A posting writes no unit and reads none: `prepaid` is the first seed's alone. -/
theorem post_prepaid (p : Params) (w : World) (observed at_ : Nat) (rate : Rat) :
    (post p w observed at_ rate).prepaid = w.prepaid := by
  simp only [post]; split <;> rfl

/-- Splitting at any chronological tick preserves precisely the covered seconds. -/
theorem covered_split (xs : List (Nat × Nat)) (a b t : Nat) :
    Covered (xs ++ (if a < b then [(a,b)] else [])) t ↔
      Covered xs t ∨ (a ≤ t ∧ t < b) := by
  by_cases h : a < b
  · simp [Covered, h, Inside]
  · simp [Covered, h]; omega

/-- The instant the meter starts from under `ADR-0033`: the end of the prepaid unit the world
records, or 0 where it records none. -/
def World.unitEnd (w : World) : Nat := (w.prepaid.map (·.2)).getD 0

/-- A second inside the prepaid first unit the world records: machine time the customer paid for
at acceptance (`LDG-39`) and the meter never prices. -/
def Prepaid (w : World) (t : Nat) : Prop := ∃ u, w.prepaid = some u ∧ Inside t u

theorem unitEnd_of_prepaid (w : World) (u : Nat × Nat) (h : w.prepaid = some u) :
    w.unitEnd = u.2 := by simp [World.unitEnd, h]

theorem unitEnd_of_none (w : World) (h : w.prepaid = none) : w.unitEnd = 0 := by
  simp [World.unitEnd, h]

/-- Invariant derived from transitions, under `ADR-0033`. The mark is the greater of the cursor and
the prepaid unit's end; coverage is the completed spans plus the active prefix, less every second
inside the unit — "the meter starts where the unit ends" — with all priced intervals ordered; and
the unit the world records, if any, was written from an unmarked initial world at the first entry,
so it starts no later than any span. The mark/key hypotheses prevent an unrelated key conflict from
silently refusing a fresh closing posting. The alternative to a mark at the cursor is only the
untouched initial world before any entry, so an unmarked first entry loses no span. -/
theorem lifecycle_initial_invariant (p : Params) (hs : p.startsAtMark = true)
    (hk : p.usageKeyFrom = .incrementEnd) (hd : p.markDiscards = true)
    (he : p.seedOnBillable = true) (hx : p.exitPosts = true)
    (initial : World) (origin : Nat) (hm : initial.mark = some origin ∨ initial.mark = none)
    (hc : initial.markCovers) (hempty : initial.charged = []) (hu : initial.prepaid = none)
    {w cursor active spans stopped}
    (trace : LifecycleTrace p initial origin w cursor active spans stopped) :
    w.quarantined = false ∧
    (w.mark = some (max cursor w.unitEnd) ∨
      (w = initial ∧ cursor = origin ∧ active = none ∧ spans = [] ∧ stopped = none)) ∧
    w.markCovers ∧ w.chargedInOrder ∧
    (∀ begin, active = some begin → begin ≤ cursor) ∧
    (∀ boundary, stopped = some boundary → boundary = cursor) ∧
    (∀ u, w.prepaid = some u → initial.mark = none ∧ u.1 ≤ u.2 ∧ u.1 ≤ cursor ∧
      (∀ sp ∈ spans, u.1 ≤ sp.1) ∧ (∀ begin, active = some begin → u.1 ≤ begin)) ∧
    (∀ t, Covered w.charged t ↔ w.unitEnd ≤ t ∧ (Covered spans t ∨
      ∃ begin, active = some begin ∧ begin ≤ t ∧ t < cursor)) := by
  induction trace with
  | initial hnq =>
    refine ⟨hnq, Or.inr ⟨rfl, rfl, rfl, rfl, rfl⟩, hc, ?_, by simp, by simp, ?_, ?_⟩
    · simp [World.chargedInOrder, hempty]
    · intro u hu'; rw [hu] at hu'; cases hu'
    · simp [Covered, hempty]
  | @enter w cursor spans stopped prior at_ ordered ih =>
    obtain ⟨hnq, hmark, hkeys, horder, -, -, hunit, hcover⟩ := ih
    have hkeys' := mark_covers_every_key p w (.billable at_) hkeys
    have horder' := charged_in_order_step p hs w (.billable at_) horder
    simp only [step] at hkeys' horder'
    obtain ⟨hent, hch, -, -, hq⟩ := seed_entries p w at_
    rcases hmark with hmark | ⟨hwi, rfl, -, rfl, -⟩
    · -- a marked world: the plain seed
      have hseed := seed_later_unoffset p he w _ at_ hmark
      refine ⟨by rw [hq]; exact hnq, Or.inl ?_, hkeys', horder', by simp, by simp, ?_, ?_⟩
      · rw [hseed]; simp [World.unitEnd] <;> omega
      · intro u hu'
        rw [hseed] at hu'; simp only at hu'
        obtain ⟨h1, h2, h3, h4, -⟩ := hunit u hu'
        exact ⟨h1, h2, by omega, h4, fun b hb => by cases hb; omega⟩
      · intro t
        rw [hseed]; simp only [World.unitEnd]
        have hem : ¬ (at_ ≤ t ∧ t < at_) := by omega
        have := hcover t
        simp only [World.unitEnd] at this
        simpa [hem] using this
    · -- the initial world: the first entry
      subst hwi
      rcases hm with hm | hm
      · have hseed := seed_later_unoffset p he w _ at_ hm
        refine ⟨by rw [hq]; exact hnq, Or.inl ?_, hkeys', horder', by simp, by simp, ?_, ?_⟩
        · rw [hseed]; simp [World.unitEnd, hu] <;> omega
        · intro u hu'; rw [hseed] at hu'; simp [hu] at hu'
        · intro t
          rw [hseed]; simp [World.unitEnd, hu, hempty, Covered] <;> omega
      · cases hf : firstUnit p w at_ with
        | some u =>
          obtain ⟨-, rfl, -, -⟩ := firstUnit_some p w at_ u hf
          have hseed : seed p w at_ =
              { w with mark := some (at_ + w.unitSeconds),
                       prepaid := some (at_, at_ + w.unitSeconds) } := by
            simp [seed, he, hf]
          refine ⟨by rw [hq]; exact hnq, Or.inl ?_, hkeys', horder', by simp, by simp, ?_, ?_⟩
          · rw [hseed]; simp [World.unitEnd] <;> omega
          · intro u hu'
            rw [hseed] at hu'; simp only at hu'
            cases hu'
            exact ⟨hm, by omega, Nat.le_refl _, by simp, fun b hb => by cases hb; exact Nat.le_refl _⟩
          · intro t
            rw [hseed]; simp [World.unitEnd, hempty, Covered] <;> omega
        | none =>
          have hseed : seed p w at_ = { w with mark := some (max 0 at_) } := by
            simp [seed, he, hf, hm]
          refine ⟨by rw [hq]; exact hnq, Or.inl ?_, hkeys', horder', by simp, by simp, ?_, ?_⟩
          · rw [hseed]; simp [World.unitEnd, hu] <;> omega
          · intro u hu'; rw [hseed] at hu'; simp [hu] at hu'
          · intro t
            rw [hseed]; simp [World.unitEnd, hu, hempty, Covered] <;> omega
  | @tick w cursor begin spans prior at_ rate ordered priced ih =>
    obtain ⟨hnq, hmark, hkeys, horder, hbegin, -, hunit, hcover⟩ := ih
    have hmark := hmark.resolve_right (by rintro ⟨-, -, h, -, -⟩; cases h)
    obtain ⟨hm', hcharged⟩ := post_partition p hs hk hd w _ at_ cursor rate hmark hkeys
    have hpre := post_prepaid p w cursor at_ rate
    have hue : (post p w cursor at_ rate).unitEnd = w.unitEnd := by
      simp only [World.unitEnd, hpre]
    have hb := hbegin begin rfl
    refine ⟨by simpa using (post_quarantined p w _ _ rate).trans hnq, Or.inl ?_,
      mark_covers_every_key p w (.post cursor at_ rate) hkeys,
      charged_in_order_step p hs w (.post cursor at_ rate) horder, ?_, by simp, ?_, ?_⟩
    · rw [hm', hue]; congr 1; omega
    · intro b hb'; cases hb'; omega
    · intro u hu'
      rw [hpre] at hu'
      obtain ⟨h1, h2, h3, h4, h5⟩ := hunit u hu'
      exact ⟨h1, h2, by omega, h4, fun b hb' => by cases hb'; exact h5 begin rfl⟩
    · intro t
      rw [hcharged, covered_split, hcover, hue]
      simp
      by_cases hcovered : Covered spans t <;> simp [hcovered] <;> omega
  | @exit w cursor begin spans prior at_ rate ordered priced ih =>
    obtain ⟨hnq, hmark, hkeys, horder, hbegin, -, hunit, hcover⟩ := ih
    simp only [exitSubject, hnq, Bool.false_eq_true, ↓reduceIte, hx]
    have hmark := hmark.resolve_right (by rintro ⟨-, -, h, -, -⟩; cases h)
    obtain ⟨hm', hcharged⟩ := post_partition p hs hk hd w _ at_ at_ rate hmark hkeys
    have hpre := post_prepaid p w at_ at_ rate
    have hue : (post p w at_ at_ rate).unitEnd = w.unitEnd := by
      simp only [World.unitEnd, hpre]
    have hb := hbegin begin rfl
    refine ⟨by simpa using (post_quarantined p w _ _ rate).trans hnq, Or.inl ?_,
      mark_covers_every_key p w (.post at_ at_ rate) hkeys,
      charged_in_order_step p hs w (.post at_ at_ rate) horder, by simp, by simp_all, ?_, ?_⟩
    · rw [hm', hue]; congr 1; omega
    · intro u hu'
      rw [hpre] at hu'
      obtain ⟨h1, h2, h3, h4, h5⟩ := hunit u hu'
      refine ⟨h1, h2, by omega, ?_, by simp⟩
      intro sp hsp
      simp only [List.mem_append, List.mem_singleton] at hsp
      rcases hsp with hsp | rfl
      · exact h4 sp hsp
      · exact h5 begin rfl
    · intro t
      rw [hcharged, covered_split, hcover, hue]
      have happ : Covered (spans ++ [(begin, at_)]) t ↔
          Covered spans t ∨ (begin ≤ t ∧ t < at_) := by simp [Covered, Inside]
      rw [happ]
      simp
      by_cases hcovered : Covered spans t <;> simp [hcovered] <;> omega
  | @release w cursor spans boundary prior ih =>
    obtain ⟨hnq, hmark, rest⟩ := ih
    have hmark := hmark.resolve_right (by rintro ⟨-, -, -, -, h⟩; cases h)
    exact ⟨hnq, Or.inl hmark, rest⟩

/-- A world seeded before the trace, and recording no unit, records none through it: with a mark
in place no seed in the trace is a first seed, so the world ends with the unit it began with.
`initial.prepaid = none` is an added hypothesis that narrows the earlier domain, not a
consequence of the mark. The 2026-10-08 formal-scope note in `ADR-0033` owns the limitation:
`seed_prepays_the_first_unit` leaves a marked world with `prepaid = some u`, which this theorem
and the three below do not reach; what they describe is a world rebuilt from the store, where
`World.prepaid` is "Not a column" and starts empty. -/
theorem marked_trace_records_no_unit (p : Params) (hs : p.startsAtMark = true)
    (hk : p.usageKeyFrom = .incrementEnd) (hd : p.markDiscards = true)
    (he : p.seedOnBillable = true) (hx : p.exitPosts = true)
    (initial : World) (origin : Nat) (hm : initial.mark = some origin)
    (hc : initial.markCovers) (hempty : initial.charged = []) (hu : initial.prepaid = none)
    {w cursor active spans stopped}
    (trace : LifecycleTrace p initial origin w cursor active spans stopped) :
    w.prepaid = none ∧ w.unitEnd = 0 := by
  obtain ⟨-, -, -, -, -, -, hunit, -⟩ := lifecycle_initial_invariant p hs hk hd he hx initial origin
    (Or.inl hm) hc hempty hu trace
  have hp : w.prepaid = none := by
    cases h : w.prepaid with
    | none => rfl
    | some u => have := (hunit u h).1; rw [hm] at this; cases this
  exact ⟨hp, unitEnd_of_none w hp⟩

/-- The marked-initial-state invariant, narrowed as recorded in the 2026-10-08 formal-scope note
in `ADR-0033`: on a world that begins
marked and recording no unit (`marked_trace_records_no_unit`'s assumption) there is no unit, and
the mark is at the cursor. -/
@[req "LDG-38"]
theorem lifecycle_invariant (p : Params) (hs : p.startsAtMark = true)
    (hk : p.usageKeyFrom = .incrementEnd) (hd : p.markDiscards = true)
    (he : p.seedOnBillable = true) (hx : p.exitPosts = true)
    (initial : World) (origin : Nat) (hm : initial.mark = some origin)
    (hc : initial.markCovers) (hempty : initial.charged = []) (hu : initial.prepaid = none)
    {w cursor active spans stopped}
    (trace : LifecycleTrace p initial origin w cursor active spans stopped) :
    w.quarantined = false ∧ w.mark = some cursor ∧ w.markCovers ∧ w.chargedInOrder ∧
    (∀ begin, active = some begin → begin ≤ cursor) ∧
    (∀ boundary, stopped = some boundary → boundary = cursor) ∧
    (∀ t, Covered w.charged t ↔ Covered spans t ∨
      ∃ begin, active = some begin ∧ begin ≤ t ∧ t < cursor) := by
  obtain ⟨hnq, hmark, hkeys, horder, hbegin, hstop, -, hcover⟩ :=
    lifecycle_initial_invariant p hs hk hd he hx initial origin (Or.inl hm) hc hempty hu trace
  obtain ⟨-, hue⟩ := marked_trace_records_no_unit p hs hk hd he hx initial origin hm hc hempty hu trace
  refine ⟨hnq, ?_, hkeys, horder, hbegin, hstop, fun t => ?_⟩
  · rcases hmark with hmark | ⟨rfl, rfl, -, -, -⟩
    · rw [hmark, hue]; simp
    · exact hm
  · rw [hcover t, hue]; simp

/-- Every second in each completed seed-to-stop span belongs to exactly one priced increment:
coverage is an equivalence (so nonbillable gaps are excluded), and pairwise disjointness rules out
multiple occurrences. Hypotheses are the specified guards, a valid non-quarantined trace and a
clean initial interval history with a consistent mark/key relation, on a world already marked and
recording no unit — `marked_trace_records_no_unit`'s assumption and the narrowing recorded in
`ADR-0033`'s 2026-10-08 formal-scope note;
the marked world `seed_prepays_the_first_unit` leaves, its unit still ahead, is not such a world,
and `unmarked_lifecycle_coverage` is the statement that holds the first seed. Rounding and clamp
may still post zero satoshis. -/
@[req "LDG-38"]
theorem lifecycle_coverage (p : Params) (hs : p.startsAtMark = true)
    (hk : p.usageKeyFrom = .incrementEnd) (hd : p.markDiscards = true)
    (he : p.seedOnBillable = true) (hx : p.exitPosts = true)
    (initial : World) (origin : Nat) (hm : initial.mark = some origin)
    (hc : initial.markCovers) (hempty : initial.charged = []) (hu : initial.prepaid = none)
    {w cursor spans stopped}
    (trace : LifecycleTrace p initial origin w cursor none spans stopped) :
    (∀ t, Covered w.charged t ↔ Covered spans t) ∧
    w.charged.Pairwise (fun a b => ∀ t, ¬ (Inside t a ∧ Inside t b)) := by
  obtain ⟨_, _, _, ho, _, _, hcov⟩ :=
    lifecycle_invariant p hs hk hd he hx initial origin hm hc hempty hu trace
  refine ⟨by simpa using hcov, ho.1.imp ?_⟩
  intro a b hab t ht
  simp only [Inside] at ht
  omega

/-- Any admitted release follows an exit that already closed the meter at its stop boundary.
This holds for arbitrary valid traces, including ticks and repeated exit/re-entry without release,
on a world already marked and recording no unit (`marked_trace_records_no_unit`'s assumption,
a narrowing recorded in `ADR-0033`'s 2026-10-08 formal-scope note;
`unmarked_release_follows_close` holds the first seed); `release` cannot itself advance the mark
or append a priced interval. -/
@[req "LDG-32", req "LDG-38"]
theorem release_follows_close (p : Params) (hs : p.startsAtMark = true)
    (hk : p.usageKeyFrom = .incrementEnd) (hd : p.markDiscards = true)
    (he : p.seedOnBillable = true) (hx : p.exitPosts = true)
    (initial : World) (origin : Nat) (hm : initial.mark = some origin)
    (hc : initial.markCovers) (hempty : initial.charged = []) (hu : initial.prepaid = none)
    {w cursor spans boundary}
    (trace : LifecycleTrace p initial origin w cursor none spans (some boundary)) :
    w.mark = some boundary ∧ (release w).mark = w.mark ∧
      (release w).charged = w.charged ∧ (release w).remaining = 0 := by
  obtain ⟨_, hmark, _, _, _, hstop, _⟩ :=
    lifecycle_invariant p hs hk hd he hx initial origin hm hc hempty hu trace
  exact ⟨by simpa [hstop boundary rfl] using hmark, rfl, rfl, rfl⟩

/-- Coverage from an initially unmarked subject, including its first completed span, under
`ADR-0033`. The trace executes the existing seed on first entry — for a machine on an offer with a
debited unit, the seed that records its interval — and admits arbitrary later ticks, exits, re-entries and releases.
Empty initial history, no recorded unit and a consistent key relation are premises; coverage is
derived: the meter prices exactly the span seconds outside the prepaid unit, so every second of
every completed span is priced once — by a charged interval, or by the unit the customer paid for
at acceptance — and no second is priced by both. *Until 2026-10-08 this theorem said every span
second lay in exactly one charged interval; the seconds inside the unit no longer do, because the
unit bought them, and the statement changed to say so.* As for `lifecycle_coverage`, this covers
intervals, including zero-entry increments, not satoshis. -/
@[req "LDG-38"]
theorem unmarked_lifecycle_coverage (p : Params) (hs : p.startsAtMark = true)
    (hk : p.usageKeyFrom = .incrementEnd) (hd : p.markDiscards = true)
    (he : p.seedOnBillable = true) (hx : p.exitPosts = true)
    (initial : World) (origin : Nat) (hm : initial.mark = none)
    (hc : initial.markCovers) (hempty : initial.charged = []) (hu : initial.prepaid = none)
    {w cursor spans stopped}
    (trace : LifecycleTrace p initial origin w cursor none spans stopped) :
    (∀ t, Covered w.charged t ↔ Covered spans t ∧ ¬ Prepaid w t) ∧
    (∀ t, Covered spans t → Covered w.charged t ∨ Prepaid w t) ∧
    (∀ t, Prepaid w t → ¬ Covered w.charged t) ∧
    w.charged.Pairwise (fun a b => ∀ t, ¬ (Inside t a ∧ Inside t b)) := by
  obtain ⟨-, -, -, ho, -, -, hunit, hcov⟩ := lifecycle_initial_invariant p hs hk hd he hx initial
    origin (Or.inr hm) hc hempty hu trace
  have hmain : ∀ t, Covered w.charged t ↔ Covered spans t ∧ ¬ Prepaid w t := by
    intro t
    rw [hcov t]
    simp only [reduceCtorEq, false_and, exists_false, or_false]
    constructor
    · rintro ⟨hle, hsp⟩
      refine ⟨hsp, ?_⟩
      rintro ⟨u, hpu, hin⟩
      rw [unitEnd_of_prepaid w u hpu] at hle
      simp only [Inside] at hin
      omega
    · rintro ⟨hsp, hnp⟩
      refine ⟨?_, hsp⟩
      cases hpu : w.prepaid with
      | none => rw [unitEnd_of_none w hpu]; exact Nat.zero_le t
      | some u =>
        rw [unitEnd_of_prepaid w u hpu]
        obtain ⟨-, -, -, h4, -⟩ := hunit u hpu
        obtain ⟨sp, hsp', hin⟩ := hsp
        have := h4 sp hsp'
        simp only [Inside] at hin
        rcases Nat.lt_or_ge t u.2 with hlt | hge
        · exact absurd ⟨u, hpu, by simp only [Inside]; omega⟩ hnp
        · exact hge
  refine ⟨hmain, fun t hsp => ?_, fun t hp hc' => ?_, ho.1.imp ?_⟩
  · by_cases hp : Prepaid w t
    · exact Or.inr hp
    · exact Or.inl ((hmain t).2 ⟨hsp, hp⟩)
  · exact ((hmain t).1 hc').2 hp
  · intro a b hab t ht
    simp only [Inside] at ht
    omega

/-- The release ordering also holds from an unmarked initial world: the first entry seeds, and a
stopped trace has already advanced the mark to its boundary before release — or, where the exit
fell inside the prepaid unit, left it at the unit's end, the increment the exit would have closed
being one `LDG-38` discards. -/
@[req "LDG-32", req "LDG-38"]
theorem unmarked_release_follows_close (p : Params) (hs : p.startsAtMark = true)
    (hk : p.usageKeyFrom = .incrementEnd) (hd : p.markDiscards = true)
    (he : p.seedOnBillable = true) (hx : p.exitPosts = true)
    (initial : World) (origin : Nat) (hm : initial.mark = none)
    (hc : initial.markCovers) (hempty : initial.charged = []) (hu : initial.prepaid = none)
    {w cursor spans boundary}
    (trace : LifecycleTrace p initial origin w cursor none spans (some boundary)) :
    w.mark = some (max boundary w.unitEnd) ∧ (release w).mark = w.mark ∧
      (release w).charged = w.charged ∧ (release w).remaining = 0 := by
  obtain ⟨-, hmark, -, -, -, hstop, -, -⟩ := lifecycle_initial_invariant p hs hk hd he hx initial
    origin (Or.inr hm) hc hempty hu trace
  have hmark := hmark.resolve_right (by rintro ⟨-, -, -, -, h⟩; cases h)
  exact ⟨by simpa [hstop boundary rfl] using hmark, rfl, rfl, rfl⟩

end Provisiond.Funding
