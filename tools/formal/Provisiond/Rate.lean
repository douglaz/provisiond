import Provisiond.Req
/-! `LDG-58`'s rate over a window of accepted observations, and `LDG-59`'s two ways there is none —
the formal home `ADR-0027` names for `LDG-16`'s promise: *replacing any one observation in the
window cannot move the median past a value another observation in the window carries.* It is a
theorem about the median over plain lists, not about the lifecycle; what makes it bind every
reader of the rate is that it is a property of the input every reader reads, which is why
`Provisiond.Fence` takes its rate from here rather than carrying a second estimator.

An observation contains a price, its `observed_at`, and its stamped staleness bound.
`LDG-58`'s window is selected at an accepting pass. `acceptPass` captures its computed verdict
and its newest-by-observation-time staleness input. `rate` consumes that immutable snapshot,
with no current window or staleness setting argument (amended 2026-10-04, `pv-gip.28`).
A caller supplies snapshots in descending acceptance order. `rateAt` selects only snapshots
accepted by the queried instant (2026-10-04, Q13); tied timestamps use that supplied order.
The newest observation within a snapshot need not be the observation accepted last. Settings affect future `acceptPass`
calls, never the held snapshot. Prices are whole satoshis per second, as in `Provisiond.Runway`.

`countedQuotes` and `stampedBound` are `LDG-59`'s age of a price, and the outage section replays
the start and gives a machine its own where the history has none (2026-12-27, `ADR-0061`). A row of
an outage that ended does not give it (2026-12-28, `ADR-0064`).

What the model omits: the source median, quorum and the outlier exclusion; per-currency storage; persistence
of stamps, transaction-clock publication and construction of the ordered snapshot list; the completed
outages and subject rows of `STO-37`'s replay, of which only the start of an outage still open and the
latest ended row's window are here; the write that records an outage's end on every row;
and `STO-49` retention, including restore left edges. `Provisiond.Fence` takes
outage starts and effective spans as inputs and its pass takes an already selected price window.
Neither module proves retention or database serialization.
The promise is bounded exactly as `ADR-0027`'s *What this does not promise* bounds it: a value
carried by half the window confirms itself, one observation can still land the rate on its own
value where that lies between two honest ones, and nothing here sizes a reserve to the window's
spread. `one_observation_stays_in_range` claims the range and no tighter. -/

namespace Provisiond.Rate

/-- One accepted observation, `STO-49`'s row: its price, its `observed_at` and its stamped bound. -/
structure Observation where
  price      : Nat
  observedAt : Nat
  staleness : Nat
  deriving DecidableEq, Repr

/-- Insertion into a price-ordered list. Structural, so a witness closes by `decide`. -/
def insert (x : Nat) : List Nat → List Nat
  | [] => [x]
  | y :: ys => if x ≤ y then x :: y :: ys else y :: insert x ys

/-- Prices in price order. -/
def sort : List Nat → List Nat
  | [] => []
  | x :: xs => insert x (sort xs)

theorem insert_perm (x : Nat) (l : List Nat) : (insert x l).Perm (x :: l) := by
  induction l with
  | nil => exact List.Perm.refl _
  | cons y ys ih =>
    unfold insert
    split
    · exact List.Perm.refl _
    · exact (List.Perm.cons y ih).trans (List.Perm.swap x y ys)

theorem sort_perm (l : List Nat) : (sort l).Perm l := by
  induction l with
  | nil => exact List.Perm.refl _
  | cons x xs ih => exact (insert_perm x (sort xs)).trans (List.Perm.cons x ih)

theorem insert_sorted (x : Nat) (l : List Nat) (h : l.Pairwise (· ≤ ·)) :
    (insert x l).Pairwise (· ≤ ·) := by
  induction l with
  | nil => simp [insert]
  | cons y ys ih =>
    rw [List.pairwise_cons] at h
    unfold insert
    split
    · rename_i hxy
      rw [List.pairwise_cons, List.pairwise_cons]
      refine ⟨fun z hz => ?_, h⟩
      rw [List.mem_cons] at hz
      rcases hz with rfl | hz
      · exact hxy
      · exact Nat.le_trans hxy (h.1 z hz)
    · rename_i hxy
      rw [List.pairwise_cons]
      refine ⟨fun z hz => ?_, ih h.2⟩
      rw [(insert_perm x ys).mem_iff, List.mem_cons] at hz
      rcases hz with rfl | hz
      · exact Nat.le_of_lt (Nat.lt_of_not_le hxy)
      · exact h.1 z hz

theorem sort_sorted (l : List Nat) : (sort l).Pairwise (· ≤ ·) := by
  induction l with
  | nil => simp [sort]
  | cons x xs ih => exact insert_sorted x (sort xs) ih

/-- `LDG-58`: "the middle value of those observations in price order, or the lower of the two
middle values where their count is even". Index `(n − 1) / 2` in price order is the middle of an
odd count and the lower middle of an even one; `none` on an empty list. -/
@[req "LDG-58"]
def lowerMedian (prices : List Nat) : Option Nat :=
  (sort prices)[(prices.length - 1) / 2]?

/-- `LDG-58`'s window as of a pass at `passAt`: the observations "whose `observed_at` lies inside
the last window-length before the pass that computed the rate" — observed at or before the pass,
and less than one window-length before it. A row observed after the pass (`STO-49`: "a pass that
reads early and commits late") is not in that pass's window. -/
@[req "LDG-58"]
def window (length passAt : Nat) (obs : List Observation) : List Observation :=
  obs.filter fun o => o.observedAt ≤ passAt && passAt < o.observedAt + length

/-- `LDG-59`'s thinness, on the pass's clock: "Fewer than three observations inside the window is
no rate", "tested at the pass that computes the rate, over the window as of that pass and not
between passes". Otherwise the rate is the window's lower median. -/
@[req "LDG-59"]
def atPass (window : List Nat) : Option Nat :=
  if window.length < 3 then none else lowerMedian window

/-- The latest accepting pass's immutable inputs to the live reader. `STO-49` stores the
verdict, acceptance instant and per-observation bounds; persistence is outside this model. -/
structure AcceptedPass where
  verdict : Option Nat
  newest : Option Observation
  acceptedAt : Nat
  deriving DecidableEq, Repr

/-- Newest by observation time, independently of the order the input rows were accepted. -/
def newestObservation (obs : List Observation) : Option Observation :=
  obs.foldl (fun newest o => match newest with
    | none => some o
    | some prev => if prev.observedAt < o.observedAt then some o else some prev) none

/-- Capture `LDG-58`'s verdict at acceptance, including a null thin-window verdict.
`length` is the setting for this pass; existing observations already carry their own bounds. -/
@[req "LDG-58"]
def acceptPass (length passAt acceptedAt : Nat) (obs : List Observation) : AcceptedPass :=
  let w := window length passAt obs
  ⟨atPass (w.map (·.price)), newestObservation w, acceptedAt⟩

/-- `LDG-59`'s stamped pass verdict and newest observation's own bound. No invocation with
current window/staleness settings can reinterpret a held verdict. `LDG-59` says "from the instant
the newest observation's stamped bound runs out there is no rate", so that instant has none. -/
@[req "LDG-59"]
def rate (held : AcceptedPass) (now : Nat) : Option Nat :=
  if held.newest.any (fun o => now < o.observedAt + o.staleness) then held.verdict else none

@[req "LDG-59"]
theorem thin_verdict_cannot_return (held : AcceptedPass) (h : held.verdict = none) (now : Nat) :
    rate held now = none := by simp [rate, h]

@[req "LDG-59"]
theorem fresh_reads_stamped_verdict (held : AcceptedPass) (now : Nat)
    (h : held.newest.any (fun o => now < o.observedAt + o.staleness) = true) :
    rate held now = held.verdict := by simp [rate, h]

/-- The rules dated amendments added, one field each, with the pair of each in
`Provisiond.Witnesses`. `acceptanceBoundary` (Q13, 2026-10-04): the off position dates a verdict by
its observation evidence instead. `stampFromOldestQuote` (`LDG-59`, 2026-12-27, `ADR-0061`): off, a
row carries the whole bound in force, whatever the age of its quotes when they were read.
`startFromLastCharge` (`LDG-64`, 2026-12-27, `ADR-0061`): off, an outage whose history gives no
start has none, and so no deadline. `endedRowGivesNoStart` (`LDG-64`, 2026-12-28, `ADR-0064`): "A row
of an outage that has ended never gives the start"; off, an ended row with no later charge gives the
start of the present outage, as it did until that day. -/
structure Guards where
  acceptanceBoundary   : Bool
  stampFromOldestQuote : Bool
  startFromLastCharge  : Bool
  endedRowGivesNoStart : Bool

@[req "LDG-58"]
def current : Guards :=
  {
    acceptanceBoundary   := true,
    stampFromOldestQuote := true,
    startFromLastCharge  := true,
    endedRowGivesNoStart := true }

/-! ## The age of a price (2026-12-27, `ADR-0061`) -/

/-- The quote times a pass counts, from what each source gave. `LDG-59` excludes "a source whose
quote carries no time or a time later than the pass's `observed_at`", and "A quote is stale once
its age reaches the bound". -/
@[req "LDG-59"]
def countedQuotes (bound observedAt : Nat) (quotes : List (Option Nat)) : List Nat :=
  quotes.filterMap fun quote => quote.bind fun q =>
    if q ≤ observedAt ∧ observedAt < q + bound then some q else none

/-- `LDG-59`: the row's stamp is "the bound in force less the quote's age at `observed_at`", for the
oldest counted quote. Without the guard it is the whole bound in force. -/
@[req "LDG-59"]
def stampedBound (g : Guards) (bound observedAt : Nat) (counted : List Nat) : Nat :=
  if g.stampFromOldestQuote then
    counted.foldr (fun q left => min (q + bound - observedAt) left) bound
  else bound

theorem stamped_bound_within_each_quote (g : Guards) (hg : g.stampFromOldestQuote = true)
    (bound observedAt : Nat) (counted : List Nat) :
    stampedBound g bound observedAt counted ≤ bound ∧
    ∀ q ∈ counted, stampedBound g bound observedAt counted ≤ q + bound - observedAt := by
  induction counted with
  | nil => simp [stampedBound]
  | cons x xs ih =>
    have unfolded : stampedBound g bound observedAt (x :: xs) =
        min (x + bound - observedAt) (stampedBound g bound observedAt xs) := by
      simp [stampedBound, hg]
    rw [unfolded]
    refine ⟨Nat.le_trans (Nat.min_le_right _ _) ih.1, fun q hq => ?_⟩
    rcases List.mem_cons.mp hq with rfl | hq
    · exact Nat.min_le_left _ _
    · exact Nat.le_trans (Nat.min_le_right _ _) (ih.2 q hq)

/-- `LDG-59`: "no rate is used once a quote that its newest observation counted has reached the
bound". The newest observation carries the stamp of its own pass; whichever quote that pass
counted, a rate in use is younger than the bound measured from that quote's own time. The hypothesis
`hg` is the guard: `Witnesses.whole_bound_outlives_its_quotes` refutes the statement without it. -/
@[req "LDG-59"]
theorem no_rate_past_a_counted_quote (g : Guards) (hg : g.stampFromOldestQuote = true) (held : AcceptedPass) (o : Observation) (bound : Nat)
    (quotes : List (Option Nat)) (newest : held.newest = some o)
    (stamp : o.staleness = stampedBound g bound o.observedAt
      (countedQuotes bound o.observedAt quotes))
    (q : Nat) (counted : q ∈ countedQuotes bound o.observedAt quotes)
    (now : Nat) (inUse : (rate held now).isSome = true) : now < q + bound := by
  have fresh : now < o.observedAt + o.staleness := by
    unfold rate at inUse
    rw [newest] at inUse
    by_cases h : now < o.observedAt + o.staleness
    · exact h
    · simp [h] at inUse
  have within := (stamped_bound_within_each_quote g hg bound o.observedAt
    (countedQuotes bound o.observedAt quotes)).2 q counted
  have live : o.observedAt < q + bound := by
    unfold countedQuotes at counted
    obtain ⟨quote, -, picked⟩ := List.mem_filterMap.mp counted
    cases quote with
    | none => simp at picked
    | some x =>
      simp only [Option.bind_some] at picked
      split at picked
      · rename_i kept
        cases picked
        exact kept.2
      · cases picked
  omega

/-- The accepting transaction clamps its clock against the preceding row, STO-49. -/
@[req "STO-49"]
def acceptanceTime (clock previous : Nat) : Nat := max clock previous

@[req "STO-49"]
theorem acceptance_time_never_regresses (clock previous : Nat) :
    previous ≤ acceptanceTime clock previous := Nat.le_max_right _ _

/-- `LDG-58`: "every pass verdict MUST take effect at its row's `accepted_at`".
History is supplied in descending acceptance order; no database publication is modelled. -/
@[req "LDG-58"]
def rateAt (g : Guards) (history : List AcceptedPass) (now : Nat) : Option Nat :=
  match history with
  | [] => none
  | row :: rest =>
    let effective := if g.acceptanceBoundary then row.acceptedAt
      else (row.newest.map (·.observedAt)).getD 0
    if effective ≤ now then rate row now else rateAt g rest now

@[req "LDG-58"]
theorem later_row_preserves_past (g : Guards) (hg : g.acceptanceBoundary = true)
    (row : AcceptedPass) (history : List AcceptedPass) (now : Nat)
    (later : now < row.acceptedAt) :
    rateAt g (row :: history) now = rateAt g history now := by
  simp [rateAt, hg, Nat.not_le.mpr later]

/-! ## The outage's start (2026-12-27, `ADR-0061`) -/

/-- The instant a row's freshness ends: its newest observation's `observed_at` plus that
observation's stamped bound. Zero with no observation, which is fresh at no instant. -/
def AcceptedPass.expiry (row : AcceptedPass) : Nat :=
  (row.newest.map fun o => o.observedAt + o.staleness).getD 0

/-- `STO-37`'s replayed start of the outage a reader at `limit` stands in: the end of the last span
before `limit` that had a rate. A row's span runs from its acceptance to its expiry or to the next
row's acceptance. `none` where the history shows no earlier rate, which includes an empty one. -/
@[req "STO-37"]
def outageStart : List AcceptedPass → Nat → Option Nat
  | [], _ => none
  | row :: rest, limit =>
    if row.verdict.isSome && row.acceptedAt < min limit row.expiry then
      some (min limit row.expiry)
    else outageStart rest (min limit row.acceptedAt)

theorem rate_of_live_row (row : AcceptedPass) (now : Nat) (verdict : row.verdict.isSome = true)
    (fresh : now < row.expiry) : rate row now ≠ none := by
  unfold AcceptedPass.expiry at fresh
  cases h : row.newest with
  | none => simp [h] at fresh
  | some o =>
    simp only [h, Option.map_some, Option.getD_some] at fresh
    intro contra
    simp [rate, h, fresh] at contra
    simp [contra] at verdict

/-- The replayed start is one instant for the whole outage: with no rate from `now` up to `later`,
a reader at either instant computes the same start, or both find none. Rows accepted in between
are part of the history and change nothing, being themselves without a rate. `STO-37` says "The
start is a function of that history alone". The hypothesis `hg` is the acceptance boundary:
`Witnesses.observation_boundary_moves_the_start` refutes the statement without it. -/
@[req "STO-37"]
theorem outage_start_is_fixed (g : Guards) (hg : g.acceptanceBoundary = true)
    (history : List AcceptedPass) (now later : Nat) (order : now ≤ later)
    (dark : ∀ t, now ≤ t → t < later → rateAt g history t = none) :
    outageStart history now = outageStart history later := by
  induction history generalizing now later with
  | nil => rfl
  | cons row rest ih =>
    have below : ∀ t, now ≤ t → t < later → t < row.acceptedAt →
        rateAt g rest t = none := by
      intro t h1 h2 h3
      have h := dark t h1 h2
      rwa [later_row_preserves_past g hg row rest t h3] at h
    have from_row : ∀ t, now ≤ t → t < later → row.acceptedAt ≤ t → rate row t = none := by
      intro t h1 h2 h3
      have h := dark t h1 h2
      simpa [rateAt, hg, h3] using h
    have recurse : outageStart rest (min now row.acceptedAt) =
        outageStart rest (min later row.acceptedAt) := by
      refine ih _ _ (by omega) fun t h1 h2 => ?_
      exact below t (by omega) (by omega) (by omega)
    unfold outageStart
    by_cases verdict : row.verdict.isSome = true
    · by_cases early : row.acceptedAt < min now row.expiry
      · have same : min now row.expiry = min later row.expiry := by
          by_cases expired : row.expiry ≤ now
          · omega
          · by_cases equal : now = later
            · rw [equal]
            · exact absurd (from_row now (Nat.le_refl _) (by omega) (by omega))
                (rate_of_live_row row now verdict (by omega))
        have late : row.acceptedAt < min later row.expiry := by omega
        simp only [verdict, late, decide_true, Bool.and_self, if_true, same]
      · by_cases late : row.acceptedAt < min later row.expiry
        · exact absurd (from_row row.acceptedAt (by omega) (by omega) (Nat.le_refl _))
            (rate_of_live_row row row.acceptedAt verdict (by omega))
        · simp only [early, late, decide_false, Bool.and_false, Bool.false_eq_true, if_false]
          exact recurse
    · simp only [verdict, Bool.false_and, Bool.false_eq_true, if_false]
      exact recurse

/-- A machine's `rate_outage` rows of an outage not known to have ended, one for each billable span
(`STO-37`). `start` is the `absorbed_from` of the earliest. `closed` is the `absorbed_until` of the
latest where an exit closed it, and `none` while that row is open. -/
structure HeldRow where
  start : Nat
  closed : Option Nat
  deriving DecidableEq, Repr

/-- The same rows once their outage has ended: the earliest `absorbed_from` and the latest
`absorbed_until`. -/
structure EndedRow where
  start : Nat
  absorbedUntil : Nat
  deriving DecidableEq, Repr

/-- What `LDG-64` reads of a machine where the history gives no start. `mark` is its latest mark.
`held` is its rows of an outage not known to have ended. `ended` is its rows of an ended outage with
no later charge. -/
structure Meter where
  mark : Nat
  held : Option HeldRow
  ended : Option EndedRow
  deriving DecidableEq, Repr

/-- `LDG-64`: the start is the held row's `absorbed_from`. "Where no row gives the start, it is the
latest mark, or the end of the machine's latest closed window where that is later". -/
@[req "LDG-64"]
def Meter.start (g : Guards) (m : Meter) : Nat :=
  let present := (m.held.map (·.start)).getD (max m.mark ((m.ended.map (·.absorbedUntil)).getD 0))
  if g.endedRowGivesNoStart then present else (m.ended.map (·.start)).getD present

/-- What the meter writes while there is no rate: a posting, the posting of an exit at its meter-stop
instant, or a re-entry's seed. -/
inductive DarkWrite
  | posting (at_ : Nat)
  | exit (at_ : Nat)
  | seed (at_ : Nat)
  deriving DecidableEq, Repr

/-- `LDG-64`: "the posting that first moves it also opens the machine's `rate_outage` row at the
mark it moved from". An increment ending at or before the mark is discarded (`LDG-38`). A posting
after a re-entry opens that span's own row, and the earliest row still holds the start. -/
@[req "LDG-64"]
def Meter.post (g : Guards) (m : Meter) (t : Nat) : Meter :=
  if t ≤ m.mark then m else { m with mark := t, held := some ⟨m.start g, none⟩ }

/-- One write. `LDG-64`: "An exit while no qualifying return exists closes at its valid meter-stop
instant", and no write may "overwrite an earlier closure". A seed moves the mark and opens no row. -/
@[req "LDG-64"]
def Meter.write (g : Guards) (m : Meter) : DarkWrite → Meter
  | .posting t => m.post g t
  | .exit t =>
    let posted := m.post g t
    { posted with held := posted.held.map fun row => { row with closed := some (row.closed.getD t) } }
  | .seed t => { m with mark := max m.mark t }

/-- `LDG-64`: "That start MUST NOT move while the outage lasts." No posting moves it, an exit's
included, and no write at all moves it once a row holds it. -/
@[req "LDG-64"]
theorem dark_write_keeps_the_start (g : Guards) (m : Meter) (w : DarkWrite)
    (h : (∃ t, w = .posting t ∨ w = .exit t) ∨ m.held.isSome = true) :
    (m.write g w).start g = m.start g ∧
      (m.held.isSome = true → (m.write g w).held.isSome = true) := by
  cases w with
  | posting t =>
    simp only [Meter.write, Meter.post]
    split
    · simp
    · cases hg : g.endedRowGivesNoStart <;> cases he : m.ended <;> simp [Meter.start, hg, he]
  | exit t =>
    simp only [Meter.write, Meter.post]
    split
    · cases hs : m.held <;> simp [Meter.start, hs]
    · cases hg : g.endedRowGivesNoStart <;> cases he : m.ended <;> simp [Meter.start, hg, he]
  | seed t =>
    rcases h with ⟨t', h | h⟩ | h
    · cases h
    · cases h
    · obtain ⟨start, hs⟩ := Option.isSome_iff_exists.mp h
      simp [Meter.write, Meter.start, hs]

/-- A qualifying return accepted at `at_`. `STO-37`'s `outage_ended_at` is set on the machine's rows,
"including a row an exit already closed", and "changes no other column". So a row an exit closed
keeps its `absorbed_until`, and an open one closes at `max(accepted_at, the subject's mark)`
(`LDG-64`). -/
@[req "STO-37"]
def Meter.returned (m : Meter) (at_ : Nat) : Meter :=
  match m.held with
  | some row =>
    { m with held := none, ended := some ⟨row.start, row.closed.getD (max at_ m.mark)⟩ }
  | none => m

/-- `LDG-64`: "A row of an outage that has ended never gives the start". After the return, the start of
a later outage is the machine's last mark or the end of its ended window, whichever is later, and so
the ended row's own start only where one of those two is that instant. A row an exit closed keeps its
end, which can be before the return. Only for a row the return itself closed is the start no earlier
than the return. The hypothesis `hg` is the guard:
`Witnesses.ended_row_cancels_early_without_the_rule` refutes the statement without it. -/
@[req "LDG-64"]
theorem ended_outage_gives_no_start (g : Guards) (hg : g.endedRowGivesNoStart = true) (m : Meter)
    (at_ : Nat) (row : HeldRow) (h : m.held = some row) :
    ∃ window, (m.returned at_).ended = some window ∧
      (∀ stop, row.closed = some stop → window.absorbedUntil = stop) ∧
      (row.closed = none → at_ ≤ (m.returned at_).start g) ∧
      window.absorbedUntil ≤ (m.returned at_).start g ∧ m.mark ≤ (m.returned at_).start g ∧
      ((m.returned at_).start g = m.mark ∨ (m.returned at_).start g = window.absorbedUntil) := by
  refine ⟨⟨row.start, row.closed.getD (max at_ m.mark)⟩, by simp [Meter.returned, h], ?_⟩
  cases hc : row.closed <;>
    simp only [Meter.returned, h, hc, Meter.start, hg, if_true, Option.map_none, Option.map_some,
      Option.getD_none, Option.getD_some, Option.some.injEq, reduceCtorEq, false_implies,
      implies_true, forall_const, forall_eq', true_and] <;>
    omega

/-- `LDG-64`'s deadline for one machine the bound reaches; `Provisiond.Fence` holds which it does
not. `meter` is `none` before the machine's first seed. -/
@[req "LDG-64"]
def deadline (g : Guards) (history : List AcceptedPass) (meter : Option Meter)
    (maxOutage now : Nat) : Option Nat :=
  match outageStart history now with
  | some start => some (start + maxOutage)
  | none => if g.startFromLastCharge then meter.map fun m => m.start g + maxOutage else none

/-- `LDG-64`: "every metered machine the bound reaches has a deadline", whatever the history holds,
an empty one included. The hypothesis is the guard:
`Witnesses.lost_history_cancels_nobody_without_the_last_charge` refutes the statement without it. -/
@[req "LDG-64"]
theorem metered_machine_has_a_deadline (g : Guards) (hg : g.startFromLastCharge = true)
    (history : List AcceptedPass) (m : Meter) (maxOutage now : Nat) :
    (deadline g history (some m) maxOutage now).isSome = true := by
  unfold deadline
  cases outageStart history now <;> simp [hg]

/-- The deadline does not depend on when it is computed: with no rate from `now` up to `later`, and
any number of meter postings between the two reads, both reads give one instant. `hg` is
`outage_start_is_fixed`'s. -/
@[req "LDG-64"]
theorem deadline_is_the_same_throughout (g : Guards) (hg : g.acceptanceBoundary = true)
    (history : List AcceptedPass) (m : Meter)
    (postings : List Nat) (maxOutage now later : Nat) (order : now ≤ later)
    (dark : ∀ t, now ≤ t → t < later → rateAt g history t = none) :
    deadline g history (some m) maxOutage now =
      deadline g history (some (postings.foldl (fun m t => m.write g (.posting t)) m))
        maxOutage later := by
  have start : (postings.foldl (fun m t => m.write g (.posting t)) m).start g = m.start g := by
    induction postings generalizing m with
    | nil => rfl
    | cons t ts ih =>
      rw [List.foldl_cons, ih]
      exact (dark_write_keeps_the_start g m (.posting t) (Or.inl ⟨t, Or.inl rfl⟩)).1
  unfold deadline
  rw [outage_start_is_fixed g hg history now later order dark]
  cases outageStart history later <;> simp [start]

/-! ## The promise -/

/-- What a window's prices are, once one of them is replaced: the others, and the replacement. -/
theorem count_set (l : List Nat) (i : Nat) (hi : i < l.length) (x v : Nat) :
    (l.set i x).count v = (l.eraseIdx i).count v + if x == v then 1 else 0 := by
  rw [List.set_eq_take_append_cons_drop, if_pos hi, List.eraseIdx_eq_take_drop_succ,
    List.count_append, List.count_append, List.count_cons]
  omega

theorem mem_of_mem_set (l : List Nat) (i : Nat) (hi : i < l.length) (x v : Nat)
    (h : v ∈ l.set i x) : v ∈ l.eraseIdx i ∨ v = x := by
  rw [List.set_eq_take_append_cons_drop, if_pos hi, List.mem_append, List.mem_cons] at h
  rw [List.eraseIdx_eq_take_drop_succ, List.mem_append]
  rcases h with h | h | h
  · exact Or.inl (Or.inl h)
  · exact Or.inr h
  · exact Or.inl (Or.inr h)

/-- `LDG-16`: "No single rate observation moves the rate outside the range the window's other
observations carry". The theorem `ADR-0027` names: *replacing any one observation in the window
cannot move the median past a value another observation in the window carries.* Over a window of
at least three — `LDG-59`'s thin case is no rate — replacing the observation at any one position
by any value leaves the lower median at or above some other observation and at or below some
other observation. One observation, not two: `ADR-0027` says "more poisoned observations can move
it further while they stay under half the window", and nothing here bounds that. -/
@[req "LDG-16"]
theorem one_observation_stays_in_range (l : List Nat) (i x m : Nat) (hi : i < l.length)
    (h3 : 3 ≤ l.length) (hm : lowerMedian (l.set i x) = some m) :
    (∃ a ∈ l.eraseIdx i, a ≤ m) ∧ (∃ b ∈ l.eraseIdx i, m ≤ b) := by
  unfold lowerMedian at hm
  rw [List.length_set] at hm
  obtain ⟨hk, hsk⟩ := List.getElem?_eq_some_iff.mp hm
  have hperm := sort_perm (l.set i x)
  have hsorted := sort_sorted (l.set i x)
  have hlen : (sort (l.set i x)).length = l.length := by rw [hperm.length_eq, List.length_set]
  -- The sorted window split at the median: everything before is at most `m`, everything from
  -- `m` on is at least `m`.
  have hsplit := List.take_append_drop ((l.length - 1) / 2) (sort (l.set i x))
  have hdrop := List.drop_eq_getElem_cons hk
  rw [hsk] at hdrop
  have hpw := hsorted
  rw [← hsplit, List.pairwise_append] at hpw
  obtain ⟨-, hpwdrop, hcross⟩ := hpw
  have hge : ∀ b ∈ (sort (l.set i x)).drop ((l.length - 1) / 2), m ≤ b := by
    intro b hb
    rw [hdrop, List.mem_cons] at hb
    rcases hb with rfl | hb
    · exact Nat.le_refl _
    · rw [hdrop, List.pairwise_cons] at hpwdrop
      exact hpwdrop.1 b hb
  have hle : ∀ a ∈ (sort (l.set i x)).take ((l.length - 1) / 2), a ≤ m :=
    fun a ha => hcross a ha m (by rw [hdrop]; exact List.mem_cons_self)
  have hmem : ∀ v ∈ sort (l.set i x), v ∈ l.eraseIdx i ∨ v = x :=
    fun v hv => mem_of_mem_set l i hi x v (hperm.mem_iff.mp hv)
  have hm_mem : m ∈ sort (l.set i x) := by
    rw [← hsplit, List.mem_append, hdrop]; exact Or.inr List.mem_cons_self
  -- The replacement is counted once in the window: `x` is one position of it.
  have hcount : (sort (l.set i x)).count x = (l.eraseIdx i).count x + 1 := by
    rw [hperm.count_eq, count_set l i hi x x]; simp
  constructor
  · -- Below: the `(n − 1) / 2 + 1 ≥ 2` positions at or below the median cannot all be the one
    -- replaced observation.
    apply Classical.byContradiction
    intro hno
    have hgt : ∀ a ∈ l.eraseIdx i, m < a := by
      intro a ha
      exact Nat.lt_of_not_le fun h => hno ⟨a, ha, h⟩
    have hmx : m = x := by
      rcases hmem m hm_mem with h | h
      · exact absurd (hgt m h) (Nat.lt_irrefl m)
      · exact h
    have hallx : ∀ a ∈ (sort (l.set i x)).take ((l.length - 1) / 2), x = a := by
      intro a ha
      rcases hmem a (List.mem_of_mem_take ha) with h | h
      · exact absurd (Nat.lt_of_lt_of_le (hgt a h) (hle a ha)) (Nat.lt_irrefl _)
      · exact h.symm
    have hxnot : x ∉ l.eraseIdx i := fun h => Nat.lt_irrefl x (hmx ▸ hgt x h)
    have hzero := List.count_eq_zero.mpr hxnot
    have htake : ((sort (l.set i x)).take ((l.length - 1) / 2)).count x =
        ((sort (l.set i x)).take ((l.length - 1) / 2)).length :=
      List.count_eq_length.mpr hallx
    have hlentake : ((sort (l.set i x)).take ((l.length - 1) / 2)).length = (l.length - 1) / 2 := by
      rw [List.length_take, hlen]; omega
    have hc2 : (sort (l.set i x)).count x =
        ((sort (l.set i x)).take ((l.length - 1) / 2)).count x +
        ((sort (l.set i x)).drop ((l.length - 1) / 2)).count x := by
      rw [← List.count_append, hsplit]
    rw [hdrop, List.count_cons, hmx] at hc2
    simp only [beq_self_eq_true, ↓reduceIte] at hc2
    omega
  · -- Above: the `n − (n − 1) / 2 ≥ 2` positions at or above the median cannot all be the one
    -- replaced observation.
    apply Classical.byContradiction
    intro hno
    have hlt : ∀ b ∈ l.eraseIdx i, b < m := by
      intro b hb
      exact Nat.lt_of_not_le fun h => hno ⟨b, hb, h⟩
    have hallx : ∀ b ∈ (sort (l.set i x)).drop ((l.length - 1) / 2), x = b := by
      intro b hb
      rcases hmem b (List.mem_of_mem_drop hb) with h | h
      · exact absurd (Nat.lt_of_lt_of_le (hlt b h) (hge b hb)) (Nat.lt_irrefl _)
      · exact h.symm
    have hmx : m = x := by
      rcases hmem m hm_mem with h | h
      · exact absurd (hlt m h) (Nat.lt_irrefl m)
      · exact h
    have hxnot : x ∉ l.eraseIdx i := fun h => Nat.lt_irrefl x (hmx ▸ hlt x h)
    have hzero := List.count_eq_zero.mpr hxnot
    have hdropc : ((sort (l.set i x)).drop ((l.length - 1) / 2)).count x =
        ((sort (l.set i x)).drop ((l.length - 1) / 2)).length :=
      List.count_eq_length.mpr hallx
    have hlendrop : ((sort (l.set i x)).drop ((l.length - 1) / 2)).length =
        l.length - (l.length - 1) / 2 := by
      rw [List.length_drop, hlen]
    have hsub := List.Sublist.count_le x (List.drop_sublist ((l.length - 1) / 2) (sort (l.set i x)))
    omega

/-- The edges of the promise, as `ADR-0027` and `LDG-16` state them, on the numbers they use.
`ADR-0026`'s sources `100, 100, 104` with one corrupted to `103` read `100`: the poison is one
value among many. Honest `100, 103, 104` with the `103` replaced by `101.5` — in tenths — reads
`101.5`, "which is why the bound is a range and not a membership". A poisoned value below every
honest one moves the rate "to the nearest honest value". And half a window carries itself:
`LDG-16` says "a plausible price carried by half the window can move the rate to itself", and
"It promises no more than that." Two of four at `50` read `50`. -/
@[req "LDG-16"]
theorem promise_edges :
    lowerMedian [100, 100, 103] = some 100 ∧
    lowerMedian [1000, 1015, 1040] = some 1015 ∧
    lowerMedian [100, 100, 50] = some 100 ∧
    lowerMedian [100, 100, 50, 50] = some 50 := by decide

/-- The two clocks, on one history: three observations at `0`, `10` and `20`, window length `25`,
staleness bound `15`. A pass at `20` sees all three and computes `100`; at `30` the newest is
still inside the bound, at `36` it is not, with no pass between — staleness is continuous. A pass
at `30` sees two inside its window, the ones at `10` and `20`, and at `30` the newest is still
inside the bound: no rate at that pass is thinness, not staleness — thinness is the pass's. A
pass at `12` sees two too: below three is no rate whatever the instant. -/
@[req "LDG-59"]
theorem two_clocks :
    let obs : List Observation := [⟨100, 0, 15⟩, ⟨104, 10, 15⟩, ⟨100, 20, 15⟩]
    (window 25 30 obs).length = 2 ∧
    rate (acceptPass 25 20 20 obs) 30 = some 100 ∧
    rate (acceptPass 25 20 20 obs) 36 = none ∧
    rate (acceptPass 25 30 30 obs) 30 = none ∧
    rate (acceptPass 25 12 12 obs) 12 = none := by decide

/-- `LDG-59` keeps observation time distinct from acceptance order. The same history
with a fourth row observed at `100` — `STO-49`'s "a pass that reads early and commits late" —
which the pass at `20` does not see: at `40` that pass's window is stale, and the late row keeps
its rate no more alive than its absence does. At `30` the same window is still fresh. -/
@[req "LDG-59"]
theorem late_row_keeps_nothing_alive :
    let obs : List Observation := [⟨100, 0, 15⟩, ⟨104, 10, 15⟩, ⟨100, 20, 15⟩]
    let late : List Observation := obs ++ [⟨100, 100, 15⟩]
    window 25 20 late = obs ∧
    rate (acceptPass 25 20 20 late) 40 = none ∧
    rate (acceptPass 25 20 20 obs) 40 = none ∧
    rate (acceptPass 25 20 20 late) 30 = some 100 := by decide

/-- Actual rate verdict, not a thick/thin flag: a different subsequent window cannot change
an existing snapshot. A new pass may compute a different verdict. -/
@[req "LDG-58"]
theorem settings_only_affect_a_new_pass :
    let obs : List Observation := [⟨100, 0, 60⟩, ⟨104, 10, 60⟩, ⟨100, 20, 60⟩]
    let held := acceptPass 25 20 20 obs
    rate held 30 = some 100 ∧
    rate (acceptPass 10 30 30 obs) 30 = none ∧
    rate held 40 = some 100 := by decide

/-- A later-accepted earlier observation does not supply the newest observation's bound. -/
@[req "LDG-59"]
theorem acceptance_and_observation_clocks_differ :
    let obs : List Observation := [⟨100, 0, 15⟩, ⟨104, 10, 15⟩,
      ⟨100, 20, 100⟩, ⟨100, 15, 1⟩]
    rate (acceptPass 30 25 25 obs) 40 = some 100 ∧
    rate (acceptPass 30 25 25 obs) 121 = none := by decide

end Provisiond.Rate
