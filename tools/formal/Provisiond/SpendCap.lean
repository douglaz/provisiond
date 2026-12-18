import Provisiond.PayFirstPilot
import Provisiond.Period
import Provisiond.Restore
import Provisiond.RecoveryEntry
/-! Ceilings on what a pilot may make payable (`OVR-20`, `OVR-21`, `ADR-0054`).

One ledger of approvals serves two rules. `OVR-20`'s wallet option says "For each approval, count
prior gross spend once and reserve for unresolved payments and the proposed order without
overlap. Their sum MUST fit within the cap", and `OVR-21` gives the opt-in's payable invoices "a
UTC day ceiling and a UTC month ceiling, per provider account". A `Ceiling` is a list of window
boundaries and a limit. The wallet's cap is the ceiling with no boundary, one window for the whole
pilot; a day or a month ceiling carries its boundaries, and an instant's window is
`Provisiond.Period.key`'s, so `OVR-21`'s "An instant on a boundary belongs to the window it opens"
is that function's half-open reading.

An approval is counted from the moment it is recorded and stays counted, at the amount approved.
That is stricter than `OVR-20`, which lets an unresolved payment's reserve become its actual
spend; nothing here lowers a count.

`World` holds the durable record, the entries this process recorded itself, whether a recovery
incident is open, and `handed`: every entry ever recorded, which no restart or promotion takes
back. `handed` is what the payer may have acted on, and the bound is stated on it.

What the model omits: routing fees and the wallet's own balance (`OVR-20` keeps them with the
payer); the calendar, since the boundaries are a given as in `Provisiond.Period`; the
serialization of decisions and record retention, since decisions are one at a time here and
entries are never pruned by time; the refused decision's own record entry, which counts for
nothing; startup validation of the two values; and the closing of an
incident, which is the operator's (`STO-56`), so an incident once open stays open. -/

namespace Provisiond.SpendCap

/-- See `Provisiond.Witnesses` for the guard witnesses.

* `countGross` (`OVR-20`, `OVR-21`): `OVR-20` says "No projected refund, credit return or customer
  debit reduces gross spend." Without it money that comes back is netted against the count.
* `countFromRecord` (`OVR-21`, 2026-12-18): the count is read "from the durable record, never from
  a count held in process memory". Without it a process counts only what it recorded itself.
* `incidentRefuses` (`OVR-21`, 2026-12-18): while a recovery incident's record is open "the
  deployment MUST record every invoice for the provider account refused". -/
structure Guards where
  countGross : Bool
  countFromRecord : Bool
  incidentRefuses : Bool
  deriving DecidableEq, Repr

/-- The rules as they stand. One field per line: `ci.yml`'s controls flip one each. -/
@[req "OVR-21"]
def current : Guards := {
    countGross := true,
    countFromRecord := true,
    incidentRefuses := true }

/-- What an entry records: an approval, or money that came back. -/
inductive Kind
  | payable | refund | returnedCredit | customerDebit
  deriving DecidableEq, Repr

/-- One entry of the record: its kind, provider account, instant and amount in millisatoshis. -/
structure Entry where
  kind : Kind
  account : Nat
  instant : Nat
  msat : Nat
  deriving DecidableEq, Repr

/-- A limit over the windows a list of boundaries cuts time into. -/
structure Ceiling where
  boundaries : List Nat
  limitMsat : Nat
  deriving DecidableEq, Repr

/-- The pilot requires its day and month ceilings independently. -/
structure PilotCeilings where
  day : Option Ceiling
  month : Option Ceiling
  deriving DecidableEq, Repr

/-- `OVR-21`'s two ceilings over the given UTC day and UTC month boundaries, from whole satoshis. -/
@[req "OVR-21"]
def pilotCeilings (days months : List Nat) (maxDailySats maxMonthlySats : Nat) : PilotCeilings :=
  ⟨some ⟨days, PayFirstPilot.exactMsat maxDailySats⟩,
    some ⟨months, PayFirstPilot.exactMsat maxMonthlySats⟩⟩

/-- The entries of one kind class for one provider account in window `k`. -/
def inWindow (payable : Bool) (account : Nat) (bs : List Nat) (k : Nat) (e : Entry) : Bool :=
  (e.kind == .payable) == payable && e.account == account && Period.key bs e.instant == k

/-- `OVR-21`: "A window's counted spend is the sum, in exact millisatoshis, of the decoded amounts
of the invoices recorded payable for that provider account whose decision instant lies in the
window." -/
@[req "OVR-21"]
def gross (es : List Entry) (account : Nat) (bs : List Nat) (k : Nat) : Nat :=
  ((es.filter (inWindow true account bs k)).map (·.msat)).sum

/-- What came back in the same window: refunds, returned credit and customer debits. -/
def returned (es : List Entry) (account : Nat) (bs : List Nat) (k : Nat) : Nat :=
  ((es.filter (inWindow false account bs k)).map (·.msat)).sum

/-- The count a decision reads. Without `countGross` it is net of what came back. -/
@[req "OVR-21"]
def counted (g : Guards) (es : List Entry) (account : Nat) (bs : List Nat) (k : Nat) : Nat :=
  if g.countGross then gross es account bs k else gross es account bs k - returned es account bs k

structure World where
  /-- The durable record (`STO-61`). -/
  record : List Entry
  /-- What this process recorded itself. A new process starts with none. -/
  memory : List Entry
  /-- A recovery incident's record is open (`STO-56`). -/
  incidentOpen : Bool
  /-- Every entry ever recorded. No restart or promotion takes one back. -/
  handed : List Entry
  deriving DecidableEq, Repr

/-- A deployment that has recorded nothing. -/
def World.empty : World := ⟨[], [], false, []⟩

def World.append (w : World) (e : Entry) : World :=
  { w with record := w.record ++ [e], memory := w.memory ++ [e], handed := w.handed ++ [e] }

/-- Where a decision reads its count from. -/
@[req "OVR-21"]
def World.source (g : Guards) (w : World) : List Entry :=
  if g.countFromRecord then w.record else w.memory

/-- `OVR-20`: "Their sum MUST fit within the cap". Check each supplied ceiling. -/
@[req "OVR-20"]
def fits (g : Guards) (cs : List Ceiling) (w : World) (account instant msat : Nat) : Bool :=
  cs.all fun c =>
    0 < c.limitMsat &&
      counted g (w.source g) account c.boundaries (Period.key c.boundaries instant) + msat ≤
        c.limitMsat

/-- The approval: it fits every ceiling, and no recovery incident is open. -/
@[req "OVR-20"]
def approve (g : Guards) (cs : List Ceiling) (w : World) (account instant msat : Nat) : Bool :=
  !(g.incidentRefuses && w.incidentOpen) && fits g cs w account instant msat

/-- `OVR-21`: "A missing ceiling refuses every invoice." Check the counted spend plus
the invoice amount against each ceiling when both are present. -/
@[req "OVR-21"]
def approvePilot (g : Guards) (cs : PilotCeilings) (w : World) (account instant msat : Nat) : Bool :=
  match cs.day, cs.month with
  | some day, some month => approve g [day, month] w account instant msat
  | _, _ => false

inductive Event
  /-- An invoice is decided, or an order put up for approval. -/
  | decide (account instant msat : Nat)
  /-- Money comes back: a refund, returned provider credit or a customer debit. -/
  | giveBack (kind : Kind) (account instant msat : Nat)
  /-- A process comes up after `event`. A promotion or history replacement may have lost the last
  `lost` entries of the record; a restart on the same history loses none. -/
  | comeUp (event : RecoveryEntry.Event) (lost : Nat)
  deriving DecidableEq, Repr

/-- One event. How a process comes up is `Provisiond.RecoveryEntry.classify`'s: a restart reads
the record its predecessor left, and anything else opens or continues an incident. -/
private def stepWith (allows : World → Nat → Nat → Nat → Bool) (w : World) : Event → World
  | .decide account instant msat =>
    if allows w account instant msat then w.append ⟨.payable, account, instant, msat⟩ else w
  | .giveBack kind account instant msat =>
    if kind = .payable then w else w.append ⟨kind, account, instant, msat⟩
  | .comeUp event lost =>
    let entry := RecoveryEntry.classify event w.incidentOpen
    { w with
      memory := [],
      record :=
        if entry = .restart ∨ entry = .continueIncident then w.record
        else w.record.take (w.record.length - lost),
      incidentOpen := decide (entry ≠ .restart) }

@[req "OVR-20"]
def step (g : Guards) (cs : List Ceiling) : World → Event → World := stepWith (approve g cs)

@[req "OVR-21"]
def stepPilot (g : Guards) (cs : PilotCeilings) : World → Event → World :=
  stepWith (approvePilot g cs)

@[req "OVR-20"]
def run (g : Guards) (cs : List Ceiling) (w : World) (events : List Event) : World :=
  events.foldl (step g cs) w

@[req "OVR-21"]
def runPilot (g : Guards) (cs : PilotCeilings) (w : World) (events : List Event) : World :=
  events.foldl (stepPilot g cs) w

theorem gross_append (es fs : List Entry) (account : Nat) (bs : List Nat) (k : Nat) :
    gross (es ++ fs) account bs k = gross es account bs k + gross fs account bs k := by
  simp [gross, List.filter_append, List.sum_append]

theorem returned_append (es fs : List Entry) (account : Nat) (bs : List Nat) (k : Nat) :
    returned (es ++ fs) account bs k = returned es account bs k + returned fs account bs k := by
  simp [returned, List.filter_append, List.sum_append]

/-- `OVR-20`: "Their sum MUST fit within the cap". An approval is given only where, under every
ceiling, what is already counted in the approval's window plus the new amount is within the
limit. -/
@[req "OVR-20"]
theorem approval_fits_cap (g : Guards) (cs : List Ceiling) (w : World) (account instant msat : Nat)
    (h : approve g cs w account instant msat = true) :
    ∀ c ∈ cs,
      counted g (w.source g) account c.boundaries (Period.key c.boundaries instant) + msat ≤
        c.limitMsat := by
  intro c hc
  simp only [approve, fits, Bool.and_eq_true, List.all_eq_true, decide_eq_true_eq] at h
  exact (h.2 c hc).2

theorem zero_ceiling_refuses (g : Guards) (cs : List Ceiling) (w : World) (c : Ceiling)
    (hc : c ∈ cs) (h0 : c.limitMsat = 0) (account instant msat : Nat) :
    approve g cs w account instant msat = false := by
  cases h : approve g cs w account instant msat
  · rfl
  · simp only [approve, fits, Bool.and_eq_true, List.all_eq_true, decide_eq_true_eq] at h
    have := (h.2 c hc).1
    omega

/-- `OVR-21`: "A missing ceiling refuses every invoice." -/
@[req "OVR-21"]
theorem missing_ceiling_refuses (g : Guards) (cs : PilotCeilings)
    (h : cs.day = none ∨ cs.month = none) (w : World) (account instant msat : Nat) :
    approvePilot g cs w account instant msat = false := by
  rcases h with hday | hmonth
  · simp [approvePilot, hday]
  · cases hday : cs.day <;> simp [approvePilot, hday, hmonth]

/-- `OVR-21`: "While any recovery incident record is open (`STO-56`), the deployment MUST
record every invoice for the provider account refused." -/
@[req "OVR-21"]
theorem open_incident_refuses (g : Guards) (hi : g.incidentRefuses = true) (cs : List Ceiling)
    (w : World) (hw : w.incidentOpen = true) (account instant msat : Nat) :
    approve g cs w account instant msat = false := by
  simp [approve, hi, hw]

/-- `OVR-20`: "No projected refund, credit return or customer debit reduces gross spend." Money
that comes back, in whatever window, leaves every later approval as it would have been. -/
@[req "OVR-20"]
theorem refund_never_frees_cap (g : Guards) (hg : g.countGross = true) (cs : List Ceiling)
    (w : World) (kind : Kind) (backAccount backInstant backMsat account instant msat : Nat) :
    approve g cs (step g cs w (.giveBack kind backAccount backInstant backMsat)) account instant
      msat = approve g cs w account instant msat := by
  by_cases hk : kind = .payable
  · simp [step, stepWith, hk]
  · have hgross : ∀ es : List Entry, ∀ bs k,
        gross (es ++ [⟨kind, backAccount, backInstant, backMsat⟩]) account bs k =
          gross es account bs k := by
      intro es bs k
      simp [gross, inWindow, hk]
    simp only [step, stepWith, hk, if_false, approve, fits, counted, hg, if_true, World.append, World.source]
    split <;> simp only [hgross]

/-- The bound and what keeps it through a promotion: outside an incident the record is everything
that was handed out. -/
def Bounded (cs : List Ceiling) (w : World) : Prop :=
  (w.incidentOpen = false → w.record = w.handed) ∧
    ∀ c ∈ cs, ∀ account k, gross w.handed account c.boundaries k ≤ c.limitMsat

theorem step_bounded (g : Guards) (hg : g.countGross = true) (hr : g.countFromRecord = true)
    (hi : g.incidentRefuses = true) (cs : List Ceiling) (w : World) (e : Event)
    (h : Bounded cs w) : Bounded cs (step g cs w e) := by
  obtain ⟨hsame, hbound⟩ := h
  cases e with
  | decide account instant msat =>
    simp only [step, stepWith]
    split
    · rename_i happ
      have hfit := approval_fits_cap g cs w account instant msat happ
      simp only [approve, hi, Bool.true_and, Bool.and_eq_true, Bool.not_eq_true'] at happ
      have hrec := hsame happ.1
      refine ⟨fun _ => by simp [World.append, hrec], ?_⟩
      intro c hc account' k
      have hfit := hfit c hc
      simp only [counted, hg, if_true, World.source, hr, hrec] at hfit
      have hold := hbound c hc account' k
      simp only [World.append, gross_append]
      by_cases hwin : account = account' ∧ Period.key c.boundaries instant = k
      · obtain ⟨rfl, rfl⟩ := hwin
        simp only [gross, inWindow, List.filter_cons, List.filter_nil] at hfit ⊢
        simp only [beq_self_eq_true, Bool.and_self, if_true, List.map_cons, List.map_nil,
          List.sum_cons, List.sum_nil]
        omega
      · have hzero : gross [⟨.payable, account, instant, msat⟩] account' c.boundaries k = 0 := by
          simp only [gross, inWindow, List.filter_cons, List.filter_nil]
          split
          · rename_i hin
            simp only [beq_self_eq_true, Bool.true_and, Bool.and_eq_true, beq_iff_eq] at hin
            exact absurd hin hwin
          · rfl
        omega
    · exact ⟨hsame, hbound⟩
  | giveBack kind account instant msat =>
    simp only [step, stepWith]
    split
    · exact ⟨hsame, hbound⟩
    · rename_i hk
      refine ⟨fun hopen => by simp [World.append, hsame hopen], ?_⟩
      intro c hc account' k
      have hold := hbound c hc account' k
      have hzero : gross [⟨kind, account, instant, msat⟩] account' c.boundaries k = 0 := by
        simp [gross, inWindow, hk]
      simp only [World.append, gross_append]
      omega
  | comeUp event lost =>
    refine ⟨?_, hbound⟩
    simp only [step, stepWith, decide_eq_false_iff_not, Decidable.not_not]
    intro hrestart
    have hclosed : w.incidentOpen = false := by
      cases hopen : w.incidentOpen
      · rfl
      · rw [hopen] at hrestart
        cases event <;> simp [RecoveryEntry.classify] at hrestart
    simp [hrestart, hsame hclosed]

/-- `OVR-20`: "Their sum MUST fit within the cap". Kept at every approval, the rule bounds the
total: under any list of ceilings, from a deployment that has recorded nothing and through every
sequence of decisions, money coming back, restarts and promotions that lose entries, what was
handed out in any window of any provider account stays within that window's limit. The cap of
`OVR-20`'s wallet option is the ceiling with no boundary. This bounds what the deployment
approves and says nothing of the wallet, which is outside it. -/
@[req "OVR-20"]
theorem gross_never_exceeds_cap (g : Guards) (hg : g.countGross = true)
    (hr : g.countFromRecord = true) (hi : g.incidentRefuses = true) (cs : List Ceiling)
    (events : List Event) :
    ∀ c ∈ cs, ∀ account k,
      gross (run g cs World.empty events).handed account c.boundaries k ≤ c.limitMsat := by
  suffices key : ∀ (events : List Event) (w : World), Bounded cs w →
      Bounded cs (run g cs w events) by
    exact (key events World.empty ⟨fun _ => rfl, fun _ _ _ _ => Nat.zero_le _⟩).2
  intro events
  induction events with
  | nil => intro w h; exact h
  | cons e rest ih => intro w h; exact ih _ (step_bounded g hg hr hi cs w e h)

/-- `OVR-21`'s two ceilings: for every provider account, the invoices made payable in any one UTC
day stay within `max_daily_invoice_sats` and those of any one UTC month within
`max_monthly_invoice_sats`, each window being `Provisiond.Period.key`'s over its boundaries. -/
@[req "OVR-21"]
theorem window_total_bounded (g : Guards) (hg : g.countGross = true)
    (hr : g.countFromRecord = true) (hi : g.incidentRefuses = true) (days months : List Nat)
    (maxDailySats maxMonthlySats : Nat) (events : List Event) (account day month : Nat) :
    let handed := (runPilot g (pilotCeilings days months maxDailySats maxMonthlySats) World.empty
      events).handed
    gross handed account days day ≤ PayFirstPilot.exactMsat maxDailySats ∧
      gross handed account months month ≤ PayFirstPilot.exactMsat maxMonthlySats := by
  let daily : Ceiling := ⟨days, PayFirstPilot.exactMsat maxDailySats⟩
  let monthly : Ceiling := ⟨months, PayFirstPilot.exactMsat maxMonthlySats⟩
  have h := gross_never_exceeds_cap g hg hr hi [daily, monthly] events
  exact ⟨h daily List.mem_cons_self account day,
    h monthly (List.mem_cons_of_mem _ List.mem_cons_self) account month⟩

/-- `OVR-21`: "A restarted process counts what its predecessor counted, because the count is the
record's." A process that restarts on a restart trace's store (`Provisiond.Restore.bootRestart`)
is in an incident exactly where that store holds an open restore record. Either way it reads the
record its predecessor left, counts every window as its predecessor did and approves exactly what
its predecessor would have. A promotion that lost nothing keeps the record too and enters an
incident all the same (`Provisiond.RecoveryEntry.lossless_promotion_enters`), under which nothing
is approved. -/
@[req "OVR-21"]
theorem restart_preserves_counted_spend (g : Guards) (hr : g.countFromRecord = true)
    (cs : List Ceiling) (w : World) (lost : Nat) (t : Restore.RestartTrace)
    (ht : w.incidentOpen = t.history.initial.record.isSome) :
    (step g cs w (.comeUp .processRestart lost)).record = w.record ∧
      (step g cs w (.comeUp .processRestart lost)).incidentOpen =
        (Restore.bootRestart t).store.record.isSome ∧
      (∀ account bs k,
        counted g ((step g cs w (.comeUp .processRestart lost)).source g) account bs k =
          counted g (w.source g) account bs k) ∧
      (∀ account instant msat,
        approve g cs (step g cs w (.comeUp .processRestart lost)) account instant msat =
          approve g cs w account instant msat) ∧
      (w.incidentOpen = false →
        (step g cs w (.comeUp .promotion 0)).record = w.record ∧
          (g.incidentRefuses = true → ∀ account instant msat,
            approve g cs (step g cs w (.comeUp .promotion 0)) account instant msat = false)) := by
  have hboot : (Restore.bootRestart t).store.record = t.history.initial.record := by
    simp [Restore.bootRestart, Restore.boot, Restore.History.final, Restore.foldl_record]
  have hclosed := RecoveryEntry.same_history_closed_restarts.1
  have hopen := RecoveryEntry.same_history_open_continues.1
  have hpromotion := RecoveryEntry.lossless_promotion_enters.1
  have hrecord : (step g cs w (.comeUp .processRestart lost)).record = w.record := by
    cases hw : w.incidentOpen <;> simp [step, stepWith, hw, hclosed, hopen]
  have hincident : (step g cs w (.comeUp .processRestart lost)).incidentOpen = w.incidentOpen := by
    cases hw : w.incidentOpen <;> simp [step, stepWith, hw, hclosed, hopen]
  refine ⟨hrecord, by rw [hincident, hboot, ht], fun account bs k => ?_,
    fun account instant msat => ?_, fun hw => ⟨?_, fun hi account instant msat => ?_⟩⟩
  · simp [World.source, hr, hrecord]
  · simp [approve, fits, World.source, hr, hrecord, hincident]
  · simp [step, stepWith, hw, hpromotion]
  · simp [step, stepWith, approve, hw, hpromotion, hi]

end Provisiond.SpendCap
