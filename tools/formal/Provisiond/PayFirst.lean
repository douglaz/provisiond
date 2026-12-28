import Provisiond.PayFirstPilot
import Provisiond.StopRecord
import Provisiond.Restore
import Provisiond.Funding
import Provisiond.Ledger
/-! One pay-first create from its claim to its resolution (`PRV-51`, `STO-61`, `LDG-39`).

`State` is the create's `operations` row (`Provisiond.Claim.Row`), `STO-61`'s restricted record
as flat fields in step order, the money the create can move, what the running process knows and
the durable store does not, and one fact of the provider's: how many invoice requests it was
sent. `Event` is `PRV-51`'s steps as the worker, the payer, the provider's record and the
operator each produce them, then a restart and a restore.

What is composed and not restated:

* the claim and the settlement transaction are `Provisiond.Claim.claim` and
  `Provisiond.Claim.retryWhole`, so a lost commit reply is one of the settlement's outcomes;
* a restart and a restore put the row through `Provisiond.Restore.passOp`, `OPS-15`'s pass;
* the debit against a commitment still open is `Provisiond.PayFirstPilot.customerDebitAuthorized`;
* the meter over the paid period is `Provisiond.Funding.LifecycleTrace`;
* the deficiency's distance from a tenant balance is `Provisiond.Ledger`'s.

The invoice decision arrives as its verdict: the price ceiling and the caps are
`Provisiond.PayFirstPilot.payable`'s, the ceilings `Provisiond.SpendCap.approvePilot`'s and the opt-in
`Provisiond.PilotStop`'s. The payer's authorizations are `Provisiond.PayFirstPilot.step`'s.
The settings reads represent a channel that offers both renewal and credit auto-apply.

What the model omits. A restore lands on `backup`, any earlier state of the record, and keeps the
provider's count of requests; nothing here says which states a backup can hold. The move to
`needs_reconciliation` that follows a refusal or a lost invoice reply is outside these events.
A deficiency is one amount in
millisatoshis, the confirmed payment of a matching-currency invoice; its valuation across
currencies, its two components and its once-per-hash key are
`Provisiond.PayFirstPilot.recordDeficiency`'s. The commitment is open or released and has no
amount. For a paid create, the event supplies evidence already qualified under `OPS-27`.
One order, one tenant, one provider account. -/

namespace Provisiond.PayFirst

/-- See `Provisiond.Witnesses` for the guard witnesses.

* `renewalReadGates` (`PRV-51` step 2): "Where the reading does not show it off, no invoice is
  requested."
* `creditReadGates` (`PRV-51` step 2): "An enabled or unreadable setting refuses the invoice."
* `markerBeforeRequest` (`PRV-51` step 3, `STO-61`): the request leaves only behind the marker
  this process committed. Without it a request is sent wherever no invoice is recorded.
* `restartRecovers` (`STO-61`): "An ordinary restart MUST recover the same request marker and
  recorded invoice." Without it the marker and the invoice are the process's own.
* `refusedIsFinal` (`PRV-51` step 3): a decision is written once. Without it a refused invoice
  can be decided again.
* `paidOnProviderRecord` (`PRV-51` step 5): without it the payer's report marks the invoice paid.
* `debitNeedsPaid` (`PRV-51` step 1): "An accepted unpaid order has bought nothing: it licenses
  no customer debit."
* `unapprovedPathBlocks` (`PRV-51`): evidence of "a change, applied credit, or any settlement
  outside the approved payer" blocks handoff and customer debit.
* `deliveryBeforeExpiry` (`PRV-51`): "A machine first observed delivered at or after expiry MUST
  NOT authorize the customer debit."
* `absentNeedsUnsettleable` (`PRV-51` step 6): an unpaid create resolves `absent` only once no
  listed invoice can still settle, or, where the provider lists none although one was recorded, on
  the paying node's evidence.
* `creditIsNotRefund` (`PRV-51`): "Unused paid time a provider returns as account credit is not a
  refund." -/
structure Guards where
  renewalReadGates : Bool
  creditReadGates : Bool
  markerBeforeRequest : Bool
  restartRecovers : Bool
  refusedIsFinal : Bool
  paidOnProviderRecord : Bool
  debitNeedsPaid : Bool
  unapprovedPathBlocks : Bool
  deliveryBeforeExpiry : Bool
  absentNeedsUnsettleable : Bool
  creditIsNotRefund : Bool
  deriving DecidableEq, Repr

/-- The rules as they stand. One field per line: `ci.yml`'s controls flip one each. -/
@[req "PRV-51"]
def current : Guards := {
    renewalReadGates := true,
    creditReadGates := true,
    markerBeforeRequest := true,
    restartRecovers := true,
    refusedIsFinal := true,
    paidOnProviderRecord := true,
    debitNeedsPaid := true,
    unapprovedPathBlocks := true,
    deliveryBeforeExpiry := true,
    absentNeedsUnsettleable := true,
    creditIsNotRefund := true }

/-- `STO-61`: "Retain the decoded invoice amount, currency, network, payment hash and expiry". -/
structure Invoice where
  hash : Nat
  msat : Nat
  expiry : Nat
  deriving DecidableEq, Repr

structure SettingsReadings where
  renewalOff : Bool
  creditOff : Bool
  deriving DecidableEq, Repr

structure Handoff where
  invoice : Invoice
  readings : SettingsReadings
  deriving DecidableEq, Repr

/-- Qualified resource absence supplied by the `OPS-27` evidence path. -/
inductive ResourceAbsence
  /-- An authoritative empty search across every channel after the negative window. -/
  | authoritativeSearch
  /-- A direct read of the matched resource shows it gone past the visibility window. -/
  | matchedResourceGone
  deriving DecidableEq, Repr

/-- What the paying node's complete record shows for one payment hash (`WIR-35`). -/
inductive NodePayment
  | none | failed | inFlight | succeeded | unknown
  deriving DecidableEq, Repr

/-- `PRV-51`: the operator's evidence for an unpaid order the provider removed. `machineAbsent` is
the provider's own reads showing no machine for the order. -/
structure NodeEvidence where
  hash : Nat
  payment : NodePayment
  noAuthorizationSince : Nat
  readAt : Nat
  margin : Nat
  machineAbsent : Bool
  deriving DecidableEq, Repr

inductive Decision
  | payable | refused
  deriving DecidableEq, Repr

/-- One invoice the provider's record lists for the order, as a read shows it. -/
structure Listed where
  hash : Nat
  expiry : Nat
  paid : Bool
  deriving DecidableEq, Repr

structure State where
  /-- The `operations` row. -/
  row : Claim.Row
  /-- `operations.about_to_order_at` is set (`OPS-43`). -/
  aboutToOrder : Bool
  /-- Step 1: the provider accepted the unpaid order. -/
  accepted : Bool
  /-- Step 2: the latest read-back shows renewal off. -/
  renewalOff : Bool
  /-- Step 2: the latest read shows credit auto-apply off. -/
  creditOff : Bool
  /-- `STO-61`'s "marker committed before the invoice request". -/
  marker : Bool
  /-- The recorded invoice. -/
  invoice : Option Invoice
  /-- Readings recorded for the invoice request, preserved with the reply. -/
  requestReadings : SettingsReadings
  /-- Step 3's payable or refused decision. -/
  decision : Option Decision
  /-- UTC instant of the transaction recording the decision (`STO-61`). -/
  decisionAt : Option Nat
  /-- Evidence that the settings changed or that payment used an unapproved path. -/
  unapprovedPath : Bool
  /-- The provider's record shows the matching invoice paid, with the paid period's expiry. -/
  paidExpiry : Option Nat
  /-- The instant delivery was first observed. -/
  deliveredAt : Option Nat
  resolution : Option PayFirstPilot.Resolution
  /-- The create's own commitment is still open (`LDG-32`). -/
  commitmentOpen : Bool
  /-- The customer debit authorized at the create, in satoshis. -/
  debitSats : Nat
  /-- The settlement or resolution already authorized and posted the customer debit. -/
  customerDebited : Bool
  /-- The tenant's ledger sum, in satoshis. -/
  ledger : Int
  /-- The recorded provider cost of the confirmed payment. -/
  costMsat : Nat
  /-- The operator deficiency recorded for this create. -/
  deficiencyMsat : Nat
  /-- Provider credit the deployment treats as its own to spend. -/
  spendableCreditMsat : Nat
  /-- Not durable: this process committed the marker and has not yet sent the request. -/
  mayRequest : Bool
  /-- Not durable: this process sent the request and has no reply yet. -/
  awaitingReply : Bool
  /-- Not durable: settlement retry exhaustion made the worker process exit. -/
  workerExited : Bool
  /-- The provider's fact: invoice requests it was sent. No restore rewinds it. -/
  requests : Nat
  deriving DecidableEq, Repr

/-- A create just admitted: queued, nothing recorded, its commitment open. -/
def State.fresh (debitSats : Nat) : State :=
  { row := { status := .queued, claim := ⟨0⟩, record := 0, revision := 0 },
    aboutToOrder := false, accepted := false, renewalOff := false, creditOff := false,
    marker := false, invoice := none, requestReadings := ⟨false, false⟩, decision := none,
    decisionAt := none, unapprovedPath := false, paidExpiry := none, deliveredAt := none,
    resolution := none, commitmentOpen := true, debitSats := debitSats, customerDebited := false,
    ledger := 0, costMsat := 0, deficiencyMsat := 0, spendableCreditMsat := 0, mayRequest := false,
    awaitingReply := false, workerExited := false, requests := 0 }

/-- The row as `Provisiond.Restore` reads it: a create, with the provider's fact about its order. -/
def asOp (s : State) : Restore.Op :=
  { kind := .createMachine, status := s.row.status, applied := s.accepted,
    aboutToOrder := s.aboutToOrder }

/-- The process that comes up on this create's store after `fault`. -/
def bootWorld (fault : Restore.Fault) (s : State) : Restore.World :=
  Restore.boot fault
    { ops := fun _ => asOp s, machine := ⟨0, false⟩, credentialGen := 0, record := none } 0 0

/-- `OPS-15`'s pass on the create's row, by `Provisiond.Restore.passOp`. -/
@[req "OPS-15"]
def startupPass (p : Restore.Params) (fault : Restore.Fault) (s : State) : Claim.Status :=
  (Restore.passOp p (bootWorld fault s) (asOp s)).status

/-- A worker holds the create. -/
def working (s : State) : Bool := s.row.status == .running && !s.workerExited

/-- `PRV-51`: "the driver MUST refuse a payable handoff and put the order in reconciliation
with that evidence." Keep any already settled row and disable outstanding worker actions. -/
@[req "PRV-51"]
def blockPaymentPath (g : Guards) (s : State) : State :=
  if g.unapprovedPathBlocks then
    { s with
      row := if s.row.status == .running || s.row.status == .queued then
          { s.row with status := .needsReconciliation }
        else s.row,
      unapprovedPath := true,
      mayRequest := false,
      awaitingReply := false }
  else s

/-- Step 2 before step 3: the order is accepted and both settings read off. -/
@[req "PRV-51"]
def readsAllow (g : Guards) (s : State) : Bool :=
  s.accepted && (!g.renewalReadGates || s.renewalOff) && (!g.creditReadGates || s.creditOff)

/-- The settings still read off and either this process holds the marker or the marker guard
is off and there is no recorded invoice. -/
def maySend (g : Guards) (s : State) : Bool :=
  readsAllow g s && (if g.markerBeforeRequest then s.mayRequest else s.invoice.isNone)

/-- Whether a decision may be written: once, or without `refusedIsFinal` over a refusal. -/
def mayDecide (g : Guards) (s : State) : Bool :=
  if g.refusedIsFinal then s.decision.isNone else s.decision != some .payable

/-- The provider's record shows the invoice paid, or `debitNeedsPaid` is off. -/
def paidOnRecord (g : Guards) (s : State) : Bool := !g.debitNeedsPaid || s.paidExpiry.isSome

/-- Delivery was observed, and strictly before the paid expiry where one is recorded. -/
def deliveredInTime (g : Guards) (s : State) : Bool :=
  match s.deliveredAt, s.paidExpiry with
  | none, _ => false
  | some _, none => true
  | some d, some x => !g.deliveryBeforeExpiry || d < x

/-- `PRV-51`: "Settlement or resolution `observed` requires the provider's record of the matching
invoice paid and retained evidence that delivery was observed strictly before the recorded paid
expiry." -/
@[req "PRV-51"]
def settlementEvidence (g : Guards) (s : State) : Bool := paidOnRecord g s && deliveredInTime g s

/-- The customer debit: the evidence, an invoice the deployment made payable, and the original
commitment still open. `PRV-51` says "A settlement known to have used provider credit or another
unapproved payment path MUST remain out of ordinary settlement and MUST NOT authorize a customer
debit." `LDG-39` says "Debit against the original commitment." -/
@[req "LDG-39"]
def debitAuthorized (g : Guards) (s : State) : Bool :=
  settlementEvidence g s && s.decision == some .payable && !s.unapprovedPath &&
    PayFirstPilot.customerDebitAuthorized .observed s.commitmentOpen

/-- The settlement transaction: the guarded status write, then the one customer debit. -/
def settlement (s : State) : Claim.Txn :=
  { status := ⟨.succeeded, s.row.record, s.row.claim⟩, money := [-(s.debitSats : Int)] }

/-- `PRV-51` step 6: "a provider read made after the latest expiry any of them carries shows each
unpaid and expired or cancelled, and the payer's record shows no payment to any of their hashes
pending or succeeded". `payerOpen` is the hashes the payer's record shows pending or succeeded. -/
@[req "PRV-51"]
def unsettleable (listed : List Listed) (readAt : Nat) (payerOpen : List Nat) : Bool :=
  listed.all fun i => i.expiry < readAt && !i.paid && !payerOpen.contains i.hash

/-- `PRV-51`'s conditions for an unpaid order the provider removed. "A payment that succeeded, is in
flight or has an unknown state refuses the resolution". -/
@[req "PRV-51"]
def removedOrderUnsettleable (invoice : Invoice) (node : NodeEvidence) : Bool :=
  node.hash == invoice.hash && invoice.expiry + node.margin < node.readAt &&
    node.noAuthorizationSince ≤ node.readAt &&
    (node.payment == .none || node.payment == .failed) && node.machineAbsent

/-- The evidence for an unpaid absence. `PRV-51` step 6: "Where the provider's record stops listing a
recorded invoice before such a read was made, an empty listing proves nothing", so it then needs the
paying node's evidence. Every other case reads the listed invoices, as one retained read shows them. -/
@[req "PRV-51"]
def unpaidAbsence (invoice : Option Invoice) (listed : List Listed) (readAt : Nat)
    (payerOpen : List Nat) (node : Option NodeEvidence) : Bool :=
  match listed, invoice with
  | [], some i => node.any (removedOrderUnsettleable i)
  | _, _ => unsettleable listed readAt payerOpen

/-- Paid absence takes qualified resource evidence. Unpaid absence checks the invoices. -/
@[req "PRV-51"]
def absenceAllowed (g : Guards) (s : State) (listed : List Listed) (readAt : Nat)
    (payerOpen : List Nat) (resourceAbsence : Option ResourceAbsence)
    (node : Option NodeEvidence := none) : Bool :=
  if s.paidExpiry.isSome then resourceAbsence.isSome
  else !g.absentNeedsUnsettleable || unpaidAbsence s.invoice listed readAt payerOpen node

/-- What the payer's read returns at `now`. `PRV-51` step 4: "The read MUST return only the
current payable invoice, with the renewal and any required credit readings recorded for its
request, while the create is unresolved, the invoice unexpired, and provider payment unrecorded." -/
@[req "PRV-51"]
def payerHandoff (s : State) (now : Nat) : Option Handoff :=
  match s.invoice with
  | some inv =>
    if s.decision = some .payable ∧ s.unapprovedPath = false ∧ s.resolution = none ∧
        s.paidExpiry = none ∧ now < inv.expiry
    then some ⟨inv, s.requestReadings⟩ else none
  | none => none

inductive Event
  /-- `OPS-5`: a worker claims the queued create. -/
  | claim
  /-- Step 1: the provider accepts the unpaid order. -/
  | orderAccepted
  /-- Step 2: the renewal read-back, and whether it shows renewal off. -/
  | renewalRead (shownOff : Bool)
  /-- Step 2: the credit auto-apply read. An unreadable setting is `false`. -/
  | creditRead (shownOff : Bool)
  /-- `STO-61`: the marker is committed. -/
  | requestMarker
  /-- Step 3: the invoice request leaves. -/
  | invoiceRequest
  /-- Its reply arrives and the invoice is recorded. A lost reply is this event never coming. -/
  | recordedInvoice (invoice : Invoice)
  /-- Step 3's verdict and the UTC instant of its recording transaction. -/
  | decideInvoice (payable : Bool) (instant : Nat)
  /-- Evidence of a settings change, applied credit or payment outside the approved payer. -/
  | unapprovedPaymentPath
  /-- The payer says it paid, and what expiry it expects. -/
  | payerReports (expiry : Nat)
  /-- Step 5: the provider's record shows the invoice with this hash paid through `expiry`. -/
  | providerPaid (hash expiry : Nat)
  /-- Delivery is observed at an instant. -/
  | delivery (at_ : Nat)
  /-- The worker's settlement, under the store outcomes its tries meet (`OPS-49`). -/
  | settle (outcomes : List StoreOutcome)
  /-- A resolution with invoice and payer reads for an unpaid absence, qualified resource evidence
  for a paid absence, and the paying node's evidence for an order the provider removed. -/
  | resolve (resolution : PayFirstPilot.Resolution) (listed : List Listed) (readAt : Nat)
      (payerOpen : List Nat) (resourceAbsence : Option ResourceAbsence := none)
      (node : Option NodeEvidence := none)
  /-- The provider returns unused paid time as account credit on delete. -/
  | deleteCredit (msat : Nat)
  /-- A process restart on the same store (`STO-5`). -/
  | restart
  /-- A restore: the store is `backup`'s (`STO-54`). -/
  | restore (backup : State)
  deriving DecidableEq, Repr

def Event.isRestore : Event → Bool
  | .restore _ => true
  | _ => false

/-- One event. Each worker step needs the row `running`, and each records its outcome before the
next reads it. -/
@[req "PRV-51"]
def step (g : Guards) (cg : Claim.Guards) (p : Restore.Params) (s : State) : Event → State
  | .claim => if s.workerExited then s else { s with row := (Claim.claim true s.row).1 }
  | .orderAccepted => if working s then { s with aboutToOrder := true, accepted := true } else s
  | .renewalRead shownOff =>
    if working s && s.accepted then
      let read := { s with renewalOff := shownOff, creditOff := false }
      if !shownOff && (s.renewalOff || s.marker || s.requests > 0 || s.invoice.isSome) then
        blockPaymentPath g read
      else read
    else s
  | .creditRead shownOff =>
    if working s && s.accepted then
      let read := { s with creditOff := shownOff }
      if !shownOff && (s.creditOff || s.marker || s.requests > 0 || s.invoice.isSome) then
        blockPaymentPath g read
      else read
    else s
  | .requestMarker =>
    if working s && readsAllow g s && !s.marker then { s with marker := true, mayRequest := true }
    else s
  | .invoiceRequest =>
    if working s && maySend g s then
      { s with
        requests := s.requests + 1,
        requestReadings := ⟨s.renewalOff, s.creditOff⟩,
        mayRequest := false,
        awaitingReply := true }
    else s
  | .recordedInvoice invoice =>
    if working s && s.awaitingReply && s.invoice.isNone then
      { s with invoice := some invoice, awaitingReply := false }
    else s
  | .decideInvoice payable instant =>
    if working s && s.invoice.isSome && mayDecide g s then
      { s with decision := some (if payable then .payable else .refused), decisionAt := some instant }
    else s
  | .unapprovedPaymentPath => blockPaymentPath g s
  | .payerReports expiry =>
    if !g.paidOnProviderRecord && s.invoice.isSome && s.paidExpiry.isNone then
      { s with paidExpiry := some expiry }
    else s
  | .providerPaid hash expiry =>
    match s.invoice with
    | some inv =>
      if inv.hash = hash ∧ s.paidExpiry = none then
        { s with
          paidExpiry := some expiry,
          costMsat := inv.msat,
          deficiencyMsat := if s.resolution.isSome && !s.customerDebited then inv.msat
            else s.deficiencyMsat }
      else s
    | none => s
  | .delivery at_ => if s.deliveredAt.isNone then { s with deliveredAt := some at_ } else s
  | .settle outcomes =>
    if working s && debitAuthorized g s then
      let (store, result) := Claim.retryWhole cg ⟨s.row, s.ledger⟩ (settlement s) outcomes
      { s with
        row := store.row,
        ledger := store.ledger,
        customerDebited := s.customerDebited || store.row.status == .succeeded,
        workerExited := result.isNone }
    else s
  | .resolve resolution listed readAt payerOpen resourceAbsence node =>
    if s.row.status == .needsReconciliation && s.resolution.isNone then
      match resolution with
      | .observed =>
        if settlementEvidence g s then
          { s with
            row := { s.row with status := .succeeded },
            resolution := some .observed,
            commitmentOpen := false,
            ledger := if debitAuthorized g s then s.ledger - s.debitSats else s.ledger,
            customerDebited := s.customerDebited || debitAuthorized g s,
            deficiencyMsat := if debitAuthorized g s then s.deficiencyMsat else s.costMsat }
        else s
      | .absent =>
        if absenceAllowed g s listed readAt payerOpen resourceAbsence node then
          { s with
            row := { s.row with status := .failed },
            resolution := some .absent,
            commitmentOpen := false,
            deficiencyMsat := s.costMsat }
        else s
      | .abandoned =>
        { s with
          row := { s.row with status := .failed },
          resolution := some .abandoned,
          commitmentOpen := false,
          deficiencyMsat := s.costMsat }
    else s
  | .deleteCredit msat =>
    if g.creditIsNotRefund then s
    else
      { s with
        ledger := s.ledger + (msat / 1000 : Nat),
        costMsat := s.costMsat - msat,
        spendableCreditMsat := s.spendableCreditMsat + msat }
  | .restart =>
    { s with
      row := { s.row with status := startupPass p .restart s },
      marker := g.restartRecovers && s.marker,
      invoice := if g.restartRecovers then s.invoice else none,
      mayRequest := false,
      awaitingReply := false,
      workerExited := false }
  | .restore backup =>
    { backup with
      row := { backup.row with status := startupPass p .restore backup },
      mayRequest := false,
      awaitingReply := false,
      workerExited := false,
      requests := s.requests }

@[req "PRV-51"]
def run (g : Guards) (cg : Claim.Guards) (p : Restore.Params) (s : State) (events : List Event) :
    State :=
  events.foldl (step g cg p) s

/-! ## The startup pass on a create -/

theorem startupPass_not_running (p : Restore.Params) (fault : Restore.Fault) (s : State) :
    startupPass p fault s ≠ .running := by
  cases hs : s.row.status <;> simp [startupPass, asOp, Restore.passOp, hs] <;> split <;> simp

theorem startupPass_restart_queued (p : Restore.Params) (s : State)
    (h : startupPass p .restart s = .queued) : s.row.status = .queued := by
  cases hs : s.row.status <;>
    simp [startupPass, asOp, bootWorld, Restore.boot, Restore.passOp, Restore.Fault.isRestore,
      hs] at h ⊢
  split at h <;> simp at h

theorem startupPass_settled (p : Restore.Params) (fault : Restore.Fault) (s : State)
    (h : s.row.status = .succeeded) : startupPass p fault s = .succeeded := by
  simp [startupPass, asOp, Restore.passOp, h]

/-- A restore leaves no create queued: `Provisiond.Restore.passOp_restore_quarantines`, read for
the kind that orders. -/
theorem startupPass_restore_not_queued (p : Restore.Params) (hq : p.quarantineOnRestore = true)
    (s : State) : startupPass p .restore s ≠ .queued := by
  intro h
  have hkind := Restore.passOp_restore_quarantines p hq (bootWorld .restore s) rfl (asOp s) h
  rw [Restore.passOp_kind] at hkind
  simp [asOp, Restore.irreversible] at hkind

/-! ## One invoice request -/

/-- What keeps the request single: a process that may still send has sent nothing, and a create
that holds no marker has had nothing sent for it. -/
def Single (s : State) : Prop :=
  s.requests ≤ 1 ∧ (s.mayRequest = true → s.requests = 0 ∧ s.marker = true) ∧
    (s.row.status = .queued → s.requests = 0 ∧ s.marker = false ∧ s.mayRequest = false) ∧
    (s.row.status = .running → s.marker = false → s.requests = 0)

theorem Single.congr {s t : State} (h : Single s) (hr : t.requests = s.requests)
    (hm : t.mayRequest = s.mayRequest) (hk : t.marker = s.marker)
    (hs : t.row.status = s.row.status) : Single t := by
  simpa [Single, hr, hm, hk, hs] using h

/-- The settlement records process exit separately from the store. The row and ledger stay put
or the authorized debit commits on a running row and leaves it succeeded. -/
theorem settle_outcome (g : Guards) (cg : Claim.Guards) (p : Restore.Params) (s : State)
    (outcomes : List StoreOutcome) :
    step g cg p s (.settle outcomes) =
      { s with workerExited := (step g cg p s (.settle outcomes)).workerExited } ∨
      (debitAuthorized g s = true ∧ s.row.status = .running ∧
        (step g cg p s (.settle outcomes)).row.status = .succeeded ∧
        step g cg p s (.settle outcomes) =
          { s with
            row := (step g cg p s (.settle outcomes)).row,
            ledger := s.ledger - s.debitSats,
            customerDebited := true,
            workerExited := (step g cg p s (.settle outcomes)).workerExited }) := by
  by_cases hw : working s = true ∧ debitAuthorized g s = true
  · obtain ⟨hw, ha⟩ := hw
    have hrun : s.row.status = .running := by
      simp only [working, Bool.and_eq_true, beq_iff_eq] at hw
      exact hw.1
    rcases StopRecord.settlement_store cg ⟨s.row, s.ledger⟩ (settlement s) outcomes with h | h
    · left; simp [step, hw, ha, h, hrun]
    · by_cases hm : Claim.workerGuard cg s.row (settlement s).status = .moved
      · right
        have hstore : (Claim.retryWhole cg ⟨s.row, s.ledger⟩ (settlement s) outcomes).1 =
            ⟨{ s.row with status := .succeeded, revision := s.row.revision + 1 },
              s.ledger - s.debitSats⟩ := by
          have hrunTxn : Claim.runTxn cg ⟨s.row, s.ledger⟩ (settlement s) =
              ({ row := Claim.workerWrite cg s.row (settlement s).status,
                 ledger := s.ledger + (settlement s).money.sum }, .moved) := by
            simp [Claim.runTxn, hm]
          rw [h, hrunTxn, Claim.workerWrite_of_moved cg _ _ hm]
          simp [settlement, Claim.Written.status, Int.sub_eq_add_neg]
        refine ⟨ha, hrun, ?_, ?_⟩ <;> simp [step, hw, ha, hstore]
      · left
        have hsame : Claim.runTxn cg ⟨s.row, s.ledger⟩ (settlement s) =
            (⟨s.row, s.ledger⟩, Claim.workerGuard cg s.row (settlement s).status) := by
          unfold Claim.runTxn; split <;> simp_all
        simp [step, hw, ha, h, hsame, hrun]
  · left; simp [step, Bool.and_eq_true, hw]

theorem blockPaymentPath_single (g : Guards) (s : State) (h : Single s) :
    Single (blockPaymentPath g s) := by
  by_cases hb : g.unapprovedPathBlocks = true
  · obtain ⟨h1, _, _, _⟩ := h
    cases hs : s.row.status <;> simp [blockPaymentPath, hb, hs, Single, h1]
  · simpa [blockPaymentPath, hb] using h

theorem step_single (g : Guards) (hm : g.markerBeforeRequest = true) (cg : Claim.Guards)
    (p : Restore.Params) (hq : p.quarantineOnRestore = true) (s : State) (e : Event)
    (h : Single s) : Single (step g cg p s e) := by
  obtain ⟨h1, h2, h3, h4⟩ := h
  cases e with
  | claim =>
    by_cases hqd : s.row.status = .queued
    · obtain ⟨hr, hk, hmr⟩ := h3 hqd
      cases he : s.workerExited <;> simp [step, Claim.claim, hqd, Single, hr, hk, hmr, he]
    · have : step g cg p s .claim = s := by simp [step, Claim.claim, hqd]
      rw [this]; exact ⟨h1, h2, h3, h4⟩
  | orderAccepted => simp only [step]; split <;> exact ⟨h1, h2, h3, h4⟩
  | renewalRead shownOff =>
    simp only [step]
    split
    · split
      · exact blockPaymentPath_single g _ ⟨h1, h2, h3, h4⟩
      · exact ⟨h1, h2, h3, h4⟩
    · exact ⟨h1, h2, h3, h4⟩
  | creditRead shownOff =>
    simp only [step]
    split
    · split
      · exact blockPaymentPath_single g _ ⟨h1, h2, h3, h4⟩
      · exact ⟨h1, h2, h3, h4⟩
    · exact ⟨h1, h2, h3, h4⟩
  | requestMarker =>
    simp only [step]
    split
    · rename_i hc
      simp only [working, Bool.and_eq_true, beq_iff_eq, Bool.not_eq_true'] at hc
      have hr := h4 hc.1.1.1 hc.2
      simp [Single, hr, hc.1.1.1]
    · exact ⟨h1, h2, h3, h4⟩
  | invoiceRequest =>
    simp only [step]
    split
    · rename_i hc
      simp only [working, maySend, hm, if_true, Bool.and_eq_true, beq_iff_eq] at hc
      obtain ⟨hr, hk⟩ := h2 hc.2.2
      simp [Single, hr, hk, hc.1.1]
    · exact ⟨h1, h2, h3, h4⟩
  | recordedInvoice invoice => simp only [step]; split <;> exact ⟨h1, h2, h3, h4⟩
  | decideInvoice payable instant => simp only [step]; split <;> exact ⟨h1, h2, h3, h4⟩
  | unapprovedPaymentPath => exact blockPaymentPath_single g s ⟨h1, h2, h3, h4⟩
  | payerReports expiry => simp only [step]; split <;> exact ⟨h1, h2, h3, h4⟩
  | providerPaid hash expiry =>
    simp only [step]; split <;> (try split) <;> exact ⟨h1, h2, h3, h4⟩
  | delivery at_ => simp only [step]; split <;> exact ⟨h1, h2, h3, h4⟩
  | settle outcomes =>
    rcases settle_outcome g cg p s outcomes with hs | ⟨-, -, hdone, hs⟩
    · rw [hs]; exact ⟨h1, h2, h3, h4⟩
    · rw [hs] at hdone ⊢
      simp only at hdone
      exact ⟨h1, h2, fun hqd => by simp [hdone] at hqd, fun hrn => by simp [hdone] at hrn⟩
  | resolve resolution listed readAt payerOpen resourceAbsence node =>
    simp only [step]
    split
    · cases resolution <;> dsimp only <;> (try split) <;>
        first
        | exact ⟨h1, h2, h3, h4⟩
        | exact ⟨h1, h2, fun hqd => by simp at hqd, fun hrn => by simp at hrn⟩
    · exact ⟨h1, h2, h3, h4⟩
  | deleteCredit msat => simp only [step]; split <;> exact ⟨h1, h2, h3, h4⟩
  | restart =>
    refine ⟨h1, fun hmr => by simp [step] at hmr, fun hqd => ?_, fun hrn => ?_⟩
    · obtain ⟨hr, hk, -⟩ := h3 (startupPass_restart_queued p s hqd)
      simp [step, hr, hk]
    · exact absurd hrn (startupPass_not_running p .restart s)
  | restore backup =>
    refine ⟨h1, fun hmr => by simp [step] at hmr, fun hqd => ?_, fun hrn => ?_⟩
    · exact absurd hqd (startupPass_restore_not_queued p hq backup)
    · exact absurd hrn (startupPass_not_running p .restore backup)

/-- `PRV-51` step 6: "The engine never requests a second invoice for an order." From a create
with nothing sent and no marker, through every sequence of claims, reads, markers, requests,
lost replies, decisions, payments, settlements, resolutions, restarts and restores, the provider
is sent at most one invoice request. `Provisiond.Witnesses.lost_reply_requests_again` is the sequence that
sends two without `markerBeforeRequest`, and
`Provisiond.Witnesses.unquarantined_restore_requests_again` the one that does without
`Provisiond.Restore`'s quarantine. -/
@[req "PRV-51"]
theorem at_most_one_invoice_request (g : Guards) (hm : g.markerBeforeRequest = true)
    (cg : Claim.Guards) (p : Restore.Params) (hq : p.quarantineOnRestore = true) (s : State)
    (hr : s.requests = 0) (hk : s.marker = false) (hmr : s.mayRequest = false)
    (events : List Event) :
    (run g cg p s events).requests ≤ 1 := by
  suffices key : ∀ (events : List Event) (s : State), Single s → Single (run g cg p s events) by
    exact (key events s ⟨by omega, by simp [hmr], fun _ => ⟨hr, hk, hmr⟩, fun _ _ => hr⟩).1
  intro events
  induction events with
  | nil => intro s h; exact h
  | cons e rest ih => intro s h; exact ih _ (step_single g hm cg p hq s e h)

/-- `PRV-51` step 2: "Where the reading does not show it off, no invoice is requested", and "An
enabled or unreadable setting refuses the invoice." The marker, behind which alone a request
leaves, is committed only for an accepted order whose latest renewal and credit readings both
show the setting off. -/
@[req "PRV-51"]
theorem marker_needs_both_readings_off (g : Guards) (hr : g.renewalReadGates = true)
    (hc : g.creditReadGates = true) (cg : Claim.Guards) (p : Restore.Params) (s : State)
    (h0 : s.marker = false) (h : (step g cg p s .requestMarker).marker = true) :
    s.accepted = true ∧ s.renewalOff = true ∧ s.creditOff = true := by
  simp only [step] at h
  split at h
  · rename_i hcond
    simp only [readsAllow, hr, hc, Bool.not_true, Bool.false_or, Bool.and_eq_true] at hcond
    exact ⟨hcond.1.2.1.1, hcond.1.2.1.2, hcond.1.2.2⟩
  · simp [h0] at h

/-! ## Restart and restore -/

/-- `STO-61`: "An ordinary restart MUST recover the same request marker and recorded invoice." The
restart also preserves the decision and its UTC transaction instant, the provider's count of
requests and what the payer's read returns. -/
@[req "STO-61"]
theorem restart_recovers_marker_and_invoice (g : Guards) (hr : g.restartRecovers = true)
    (cg : Claim.Guards) (p : Restore.Params) (s : State) :
    (step g cg p s .restart).marker = s.marker ∧ (step g cg p s .restart).invoice = s.invoice ∧
      (step g cg p s .restart).requestReadings = s.requestReadings ∧
      (step g cg p s .restart).decision = s.decision ∧
      (step g cg p s .restart).decisionAt = s.decisionAt ∧
      (step g cg p s .restart).requests = s.requests ∧
      ∀ now, payerHandoff (step g cg p s .restart) now = payerHandoff s now := by
  simp [step, hr, payerHandoff]

/-- No worker holds the create and none can claim it. -/
def Parked (s : State) : Prop :=
  s.row.status ≠ .queued ∧ s.row.status ≠ .running ∧ s.mayRequest = false

theorem step_parked (g : Guards) (cg : Claim.Guards) (p : Restore.Params)
    (hq : p.quarantineOnRestore = true) (s : State) (e : Event) (h : Parked s) :
    Parked (step g cg p s e) ∧ (step g cg p s e).requests = s.requests := by
  obtain ⟨hnq, hnr, hmr⟩ := h
  have hidle : working s = false := by simp [working, hnr]
  cases e with
  | claim =>
    have : step g cg p s .claim = s := by simp [step, Claim.claim, hnq]
    rw [this]; exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | orderAccepted => simp only [step, hidle]; exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | renewalRead shownOff => simp only [step, hidle]; exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | creditRead shownOff => simp only [step, hidle]; exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | requestMarker => simp only [step, hidle]; exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | invoiceRequest => simp only [step, hidle]; exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | recordedInvoice invoice => simp only [step]; split <;> exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | decideInvoice payable instant => simp only [step, hidle]; exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | unapprovedPaymentPath =>
    simp [step, blockPaymentPath, hnq, hnr]
    split <;> exact ⟨⟨hnq, hnr, by first | rfl | exact hmr⟩, rfl⟩
  | payerReports expiry => simp only [step]; split <;> exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | providerPaid hash expiry =>
    simp only [step]; split <;> (try split) <;> exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | delivery at_ => simp only [step]; split <;> exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | settle outcomes => simp [step, hidle, Parked, hnq, hnr, hmr]
  | resolve resolution listed readAt payerOpen resourceAbsence node =>
    simp only [step]
    split
    · cases resolution <;> dsimp only <;> (try split) <;>
        first
        | exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
        | exact ⟨⟨by simp, by simp, hmr⟩, rfl⟩
    · exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | deleteCredit msat => simp only [step]; split <;> exact ⟨⟨hnq, hnr, hmr⟩, rfl⟩
  | restart =>
    refine ⟨⟨fun hqd => hnq (startupPass_restart_queued p s hqd),
      startupPass_not_running p .restart s, rfl⟩, rfl⟩
  | restore backup =>
    exact ⟨⟨startupPass_restore_not_queued p hq backup, startupPass_not_running p .restore backup,
      rfl⟩, rfl⟩

/-- `PRV-51` step 6: "The engine never requests a second invoice for an order", across a restore.
Whatever the backup holds, a marker or none, the restored create is neither `queued` nor
`running`: `Provisiond.Restore.passOp_restore_quarantines` takes the queued one and the pass over
`running` rows the other. No later event, a further restart or restore included, sends the
provider a request for it. -/
@[req "PRV-51"]
theorem restore_never_requests_again (g : Guards) (cg : Claim.Guards) (p : Restore.Params)
    (hq : p.quarantineOnRestore = true) (s backup : State) (events : List Event) :
    (run g cg p (step g cg p s (.restore backup)) events).requests = s.requests := by
  suffices key : ∀ (events : List Event) (t : State), Parked t →
      (run g cg p t events).requests = t.requests by
    exact key events _ ⟨startupPass_restore_not_queued p hq backup,
      startupPass_not_running p .restore backup, rfl⟩
  intro events
  induction events with
  | nil => intro t _; rfl
  | cons e rest ih =>
    intro t ht
    obtain ⟨hp, hreq⟩ := step_parked g cg p hq t e ht
    exact (ih _ hp).trans hreq

/-! ## The decision -/

theorem step_keeps_refusal (g : Guards) (hf : g.refusedIsFinal = true) (cg : Claim.Guards)
    (p : Restore.Params) (s : State) (e : Event) (he : e.isRestore = false)
    (h : s.decision = some .refused) : (step g cg p s e).decision = some .refused := by
  cases e with
  | restore backup => simp [Event.isRestore] at he
  | decideInvoice payable instant => simp [step, mayDecide, hf, h]
  | unapprovedPaymentPath => simp [step, blockPaymentPath]; split <;> exact h
  | settle outcomes =>
    rcases settle_outcome g cg p s outcomes with hs | ⟨-, -, -, hs⟩ <;> rw [hs] <;> exact h
  | resolve resolution listed readAt payerOpen resourceAbsence node =>
    simp only [step]
    split
    · cases resolution <;> dsimp only <;> (try split) <;> exact h
    · exact h
  | providerPaid hash expiry => simp only [step]; split <;> (try split) <;> exact h
  | claim => simp only [step]; split <;> exact h
  | restart => exact h
  | orderAccepted => simp only [step]; split <;> exact h
  | renewalRead shownOff | creditRead shownOff =>
    simp only [step, blockPaymentPath]
    repeat' split
    all_goals exact h
  | requestMarker => simp only [step]; split <;> exact h
  | invoiceRequest => simp only [step]; split <;> exact h
  | recordedInvoice invoice => simp only [step]; split <;> exact h
  | payerReports expiry => simp only [step]; split <;> exact h
  | delivery at_ => simp only [step]; split <;> exact h
  | deleteCredit msat => simp only [step]; split <;> exact h

/-- `PRV-51`: "A refused invoice is recorded as refused, and step 4 never pays it." Once the
decision is refused, no sequence of worker, payer, provider and operator events and restarts
changes it: the payer's read returns no invoice at any instant, and nothing authorizes a
customer debit. A restore replaces the record with a backup's, and
`restore_never_requests_again` covers what follows one. -/
@[req "PRV-51"]
theorem refused_is_absorbing (g : Guards) (hf : g.refusedIsFinal = true) (cg : Claim.Guards)
    (p : Restore.Params) (events : List Event) (hno : ∀ e ∈ events, e.isRestore = false)
    (s : State) (h : s.decision = some .refused) :
    (run g cg p s events).decision = some .refused ∧
      (∀ now, payerHandoff (run g cg p s events) now = none) ∧
      debitAuthorized g (run g cg p s events) = false := by
  have key : (run g cg p s events).decision = some .refused := by
    induction events generalizing s with
    | nil => exact h
    | cons e rest ih =>
      exact ih (fun e' he' => hno e' (List.mem_cons_of_mem _ he')) _
        (step_keeps_refusal g hf cg p s e (hno e List.mem_cons_self) h)
  refine ⟨key, fun now => ?_, by simp [debitAuthorized, key]⟩
  simp only [payerHandoff, key]
  split <;> simp

/-! ## Paid, delivered, debited -/

/-- `PRV-51`: with evidence of a change or unapproved payment, "the driver MUST refuse a payable
handoff", and the settlement "MUST NOT authorize a customer debit". Without
`unapprovedPathBlocks`, `Provisiond.Witnesses.unapproved_path_hands_off_and_debits` does both. -/
@[req "PRV-51"]
theorem unapproved_path_blocks_handoff_and_debit (g : Guards) (hb : g.unapprovedPathBlocks = true)
    (cg : Claim.Guards) (p : Restore.Params) (s : State) (now : Nat) :
    payerHandoff (step g cg p s .unapprovedPaymentPath) now = none ∧
      debitAuthorized g (step g cg p s .unapprovedPaymentPath) = false := by
  cases hinv : s.invoice <;> simp [step, blockPaymentPath, hb, payerHandoff, hinv, debitAuthorized]

/-- `PRV-51` step 5: "The create treats the invoice as paid only on the provider's record showing
it paid; the payer's report alone does not." The record of payment appears only with the
provider's record of the recorded invoice's own hash, or in a restored backup. -/
@[req "PRV-51"]
theorem paid_only_on_provider_record (g : Guards) (hp : g.paidOnProviderRecord = true)
    (cg : Claim.Guards) (p : Restore.Params) (s : State) (e : Event) (he : e.isRestore = false)
    (h0 : s.paidExpiry = none) (expiry : Nat) (h : (step g cg p s e).paidExpiry = some expiry) :
    ∃ invoice, s.invoice = some invoice ∧ e = .providerPaid invoice.hash expiry := by
  cases e with
  | restore backup => simp [Event.isRestore] at he
  | providerPaid hash expiry' =>
    simp only [step] at h
    split at h
    · rename_i inv hinv
      split at h
      · rename_i hc
        simp only [Option.some.injEq] at h
        exact ⟨inv, hinv, by rw [hc.1, h]⟩
      · simp [h0] at h
    · simp [h0] at h
  | payerReports expiry' => simp [step, hp, h0] at h
  | settle outcomes =>
    rcases settle_outcome g cg p s outcomes with hs | ⟨-, -, -, hs⟩ <;> rw [hs] at h <;>
      simp [h0] at h
  | resolve resolution listed readAt payerOpen resourceAbsence node =>
    simp only [step] at h
    split at h
    · cases resolution <;> simp only at h <;> (try split at h) <;> simp [h0] at h
    · simp [h0] at h
  | claim => simp only [step] at h; split at h <;> simp [h0] at h
  | restart => simp [step, h0] at h
  | orderAccepted => simp only [step] at h; split at h <;> simp [h0] at h
  | renewalRead shownOff | creditRead shownOff =>
    simp only [step, blockPaymentPath] at h
    repeat' split at h
    all_goals simp [h0] at h
  | requestMarker => simp only [step] at h; split at h <;> simp [h0] at h
  | invoiceRequest => simp only [step] at h; split at h <;> simp [h0] at h
  | recordedInvoice invoice => simp only [step] at h; split at h <;> simp [h0] at h
  | decideInvoice payable instant => simp only [step] at h; split at h <;> simp [h0] at h
  | unapprovedPaymentPath =>
    simp only [step, blockPaymentPath] at h
    split at h <;> simp [h0] at h
  | delivery at_ => simp only [step] at h; split at h <;> simp [h0] at h
  | deleteCredit msat => simp only [step] at h; split at h <;> simp [h0] at h

/-- What an authorized debit rests on. -/
theorem debitAuthorized_evidence (g : Guards) (hp : g.debitNeedsPaid = true)
    (hd : g.deliveryBeforeExpiry = true) (s : State) (h : debitAuthorized g s = true) :
    ∃ delivered expiry, s.deliveredAt = some delivered ∧ s.paidExpiry = some expiry ∧
      delivered < expiry ∧ s.decision = some .payable ∧ s.commitmentOpen = true := by
  simp only [debitAuthorized, settlementEvidence, paidOnRecord, deliveredInTime, hp, hd,
    PayFirstPilot.customerDebitAuthorized, Bool.and_eq_true, beq_iff_eq, Bool.not_true,
    Bool.false_or] at h
  obtain ⟨⟨⟨⟨hpaid, hdel⟩, hdec⟩, -⟩, hopen⟩ := h
  cases hda : s.deliveredAt with
  | none => simp [hda] at hdel
  | some delivered =>
    cases hpe : s.paidExpiry with
    | none => simp [hpe] at hpaid
    | some expiry =>
      simp only [hda, hpe, decide_eq_true_eq] at hdel
      exact ⟨delivered, expiry, rfl, rfl, hdel, hdec, hopen⟩

/-- An event that is not a restore lowers the tenant's ledger only where the debit is authorized. -/
theorem step_ledger (g : Guards) (cg : Claim.Guards) (p : Restore.Params) (s : State) (e : Event)
    (he : e.isRestore = false) :
    s.ledger ≤ (step g cg p s e).ledger ∨ debitAuthorized g s = true := by
  cases e with
  | restore backup => simp [Event.isRestore] at he
  | settle outcomes =>
    rcases settle_outcome g cg p s outcomes with hs | ⟨ha, -, -, -⟩
    · left; rw [hs]; exact Int.le_refl _
    · exact Or.inr ha
  | resolve resolution listed readAt payerOpen resourceAbsence node =>
    by_cases ha : debitAuthorized g s = true
    · exact Or.inr ha
    · left
      simp only [step]
      split
      · cases resolution <;> dsimp only <;> (try split) <;> simp
      · exact Int.le_refl _
  | deleteCredit msat =>
    left
    simp only [step]
    split
    · exact Int.le_refl _
    · dsimp only; omega
  | _ =>
    left
    simp only [step, blockPaymentPath]
    repeat' split
    all_goals exact Int.le_refl _

/-- `PRV-51`: "Settlement or resolution `observed` requires the provider's record of the matching
invoice paid and retained evidence that delivery was observed strictly before the recorded paid
expiry." No event lowers the tenant's ledger unless, before it, the provider's record showed the
invoice paid, delivery had been observed strictly before the paid expiry, the invoice was one
the deployment made payable, and the create's own commitment was open. A restore sets the ledger
to a backup's and is not a debit. -/
@[req "PRV-51"]
theorem debit_requires_paid_and_delivered (g : Guards) (hp : g.debitNeedsPaid = true)
    (hd : g.deliveryBeforeExpiry = true) (cg : Claim.Guards) (p : Restore.Params) (s : State)
    (e : Event) (he : e.isRestore = false) (h : (step g cg p s e).ledger < s.ledger) :
    ∃ delivered expiry, s.deliveredAt = some delivered ∧ s.paidExpiry = some expiry ∧
      delivered < expiry ∧ s.decision = some .payable ∧ s.commitmentOpen = true := by
  rcases step_ledger g cg p s e he with hle | ha
  · omega
  · exact debitAuthorized_evidence g hp hd s ha

/-- The ledger is where it started, or one debit below it on a create that has settled. -/
def DebitedOnce (ledger : Int) (debitSats : Nat) (s : State) : Prop :=
  s.debitSats = debitSats ∧
    (s.ledger = ledger ∨ (s.ledger = ledger - debitSats ∧ s.row.status = .succeeded))

theorem step_debited_once (g : Guards) (hc : g.creditIsNotRefund = true) (cg : Claim.Guards)
    (p : Restore.Params) (ledger : Int) (debitSats : Nat) (s : State) (e : Event)
    (he : e.isRestore = false) (h : DebitedOnce ledger debitSats s) :
    DebitedOnce ledger debitSats (step g cg p s e) := by
  obtain ⟨hdeb, hled⟩ := h
  cases e with
  | restore backup => simp [Event.isRestore] at he
  | settle outcomes =>
    rcases settle_outcome g cg p s outcomes with hs | ⟨-, hrun, hdone, hs⟩
    · rw [hs]; exact ⟨hdeb, hled⟩
    · rw [hs] at hdone ⊢
      refine ⟨hdeb, ?_⟩
      rcases hled with hl | ⟨-, hst⟩
      · exact Or.inr ⟨by simp [hl, hdeb], hdone⟩
      · simp [hst] at hrun
  | resolve resolution listed readAt payerOpen resourceAbsence node =>
    simp only [step]
    split
    · rename_i hcond
      simp only [Bool.and_eq_true, beq_iff_eq] at hcond
      have hl : s.ledger = ledger := by
        rcases hled with hl | ⟨-, hst⟩
        · exact hl
        · simp [hst] at hcond
      cases resolution <;> dsimp only <;> (try split) <;>
        first
        | exact ⟨hdeb, hled⟩
        | exact ⟨hdeb, Or.inl hl⟩
        | (refine ⟨hdeb, ?_⟩; split
           · exact Or.inr ⟨by simp [hl, hdeb], rfl⟩
           · exact Or.inl hl)
    · exact ⟨hdeb, hled⟩
  | deleteCredit msat => simp only [step, hc, if_true]; exact ⟨hdeb, hled⟩
  | claim =>
    simp only [step]
    split
    · exact ⟨hdeb, hled⟩
    · refine ⟨hdeb, ?_⟩
      rcases hled with hl | ⟨hl, hst⟩
      · exact Or.inl hl
      · exact Or.inr ⟨hl, by simp [Claim.claim, hst]⟩
  | restart =>
    refine ⟨hdeb, ?_⟩
    rcases hled with hl | ⟨hl, hst⟩
    · exact Or.inl hl
    · exact Or.inr ⟨hl, startupPass_settled p .restart s hst⟩
  | providerPaid hash expiry =>
    simp only [step]; split <;> (try split) <;> exact ⟨hdeb, hled⟩
  | orderAccepted => simp only [step]; split <;> exact ⟨hdeb, hled⟩
  | renewalRead shownOff | creditRead shownOff =>
    rcases hled with hl | ⟨hl, hst⟩
    · simp only [step, blockPaymentPath]
      repeat' split
      all_goals exact ⟨hdeb, Or.inl hl⟩
    · simp [step, working, hst]; exact ⟨hdeb, Or.inr ⟨hl, hst⟩⟩
  | requestMarker => simp only [step]; split <;> exact ⟨hdeb, hled⟩
  | invoiceRequest => simp only [step]; split <;> exact ⟨hdeb, hled⟩
  | recordedInvoice invoice => simp only [step]; split <;> exact ⟨hdeb, hled⟩
  | decideInvoice payable instant => simp only [step]; split <;> exact ⟨hdeb, hled⟩
  | unapprovedPaymentPath =>
    simp only [step, blockPaymentPath]
    split
    · refine ⟨hdeb, ?_⟩
      rcases hled with hl | ⟨hl, hst⟩
      · exact Or.inl hl
      · exact Or.inr ⟨hl, by simp [hst]⟩
    · exact ⟨hdeb, hled⟩
  | payerReports expiry => simp only [step]; split <;> exact ⟨hdeb, hled⟩
  | delivery at_ => simp only [step]; split <;> exact ⟨hdeb, hled⟩

/-- After a transaction has run once, the same write moves nothing. -/
theorem runTxn_settles (cg : Claim.Guards) (store : Claim.Store) (t : Claim.Txn) :
    Claim.workerGuard cg (Claim.runTxn cg store t).1.row t.status ≠ .moved := by
  by_cases hm : Claim.workerGuard cg store.row t.status = .moved
  · simp [Claim.runTxn, hm, Claim.workerWrite_of_moved cg _ _ hm, Claim.workerGuard_moved_iff,
      Claim.Written.status_ne_running]
  · have hsame : Claim.runTxn cg store t = (store, Claim.workerGuard cg store.row t.status) := by
      unfold Claim.runTxn; split <;> simp_all
    rw [hsame]; exact hm

/-- A try that commits, its reply received or lost, leaves the store as one run of the whole
transaction leaves it. -/
theorem commit_lands (cg : Claim.Guards) (store : Claim.Store) (t : Claim.Txn)
    (outcomes : List StoreOutcome) (acked : Bool) (h : StoreOutcome.committed acked ∈ outcomes) :
    (Claim.retryWhole cg store t outcomes).1 = (Claim.runTxn cg store t).1 := by
  induction outcomes with
  | nil => cases h
  | cons o rest ih =>
    cases o with
    | refused =>
      have hrest : StoreOutcome.committed acked ∈ rest := by simpa using h
      simpa [Claim.retryWhole, Claim.tryOnce] using ih hrest
    | committed a =>
      cases a
      · simpa [Claim.retryWhole, Claim.tryOnce] using
          Claim.retryWhole_fixed cg (Claim.runTxn cg store t).1 t rest (runTxn_settles cg store t)
      · simp [Claim.retryWhole, Claim.tryOnce]

/-- `LDG-39`: "Debit against the original commitment." The customer is debited once or not at
all, never twice: through every sequence of events without a restore, settlements repeated under
any store outcomes and an `observed` resolution included, the tenant's ledger ends where it
began or exactly one authorized debit below. `Provisiond.Claim.posts_at_most_once` is the
settlement's part of this, here through `Provisiond.StopRecord.settlement_store`. And once: for
an authorized debit on a `running` row, a settlement with any committing try, its reply received
or lost, posts the debit and leaves the row `succeeded`. The worker must still be live:
`Provisiond.Witnesses.exhausted_settlement_stops_worker` covers an exited worker's retry. -/
@[req "LDG-39"]
theorem paid_delivered_settles_exactly_once (g : Guards) (hc : g.creditIsNotRefund = true)
    (cg : Claim.Guards) (p : Restore.Params) (s : State) :
    (∀ events : List Event, (∀ e ∈ events, e.isRestore = false) →
      (run g cg p s events).ledger = s.ledger ∨
        (run g cg p s events).ledger = s.ledger - s.debitSats) ∧
      ∀ (outcomes : List StoreOutcome) (acked : Bool), debitAuthorized g s = true →
        working s = true → StoreOutcome.committed acked ∈ outcomes →
        (step g cg p s (.settle outcomes)).ledger = s.ledger - s.debitSats ∧
          (step g cg p s (.settle outcomes)).row.status = .succeeded := by
  constructor
  · intro events hno
    suffices key : ∀ (events : List Event) (t : State), (∀ e ∈ events, e.isRestore = false) →
        DebitedOnce s.ledger s.debitSats t → DebitedOnce s.ledger s.debitSats (run g cg p t events) by
      rcases (key events s hno ⟨rfl, Or.inl rfl⟩).2 with h | ⟨h, -⟩
      · exact Or.inl h
      · exact Or.inr h
    intro events
    induction events with
    | nil => intro t _ h; exact h
    | cons e rest ih =>
      intro t hno h
      exact ih _ (fun e' he' => hno e' (List.mem_cons_of_mem _ he'))
        (step_debited_once g hc cg p _ _ t e (hno e List.mem_cons_self) h)
  · intro outcomes acked ha hw hmem
    have hrun : s.row.status = .running := by
      simp only [working, Bool.and_eq_true, beq_iff_eq] at hw
      exact hw.1
    have hm : Claim.workerGuard cg s.row (settlement s).status = .moved := by
      rw [Claim.workerGuard_moved_iff]
      exact ⟨hrun, by simp [Claim.holds, settlement]⟩
    simp only [step, hw, ha, Bool.and_self, if_true, commit_lands cg _ _ outcomes acked hmem, Claim.runTxn, hm,
      Claim.workerWrite_of_moved cg _ _ hm]
    exact ⟨by simp [settlement, Int.sub_eq_add_neg], rfl⟩

/-! ## The paid period and what is left when it buys nothing -/

/-- `PRV-51`: "The meter stops by the recorded expiry." For an authorized debit, delivery lies
strictly before the paid expiry, and the meter entered at delivery and exited at that expiry
prices every second from the one to the other exactly once and no second outside them. This is
`Provisiond.Funding.lifecycle_coverage` on that one span, with its assumption: a subject already
marked and recording no prepaid unit. `first_seed_priced_through_paid_expiry` is the first seed
of a machine whose unit the customer prepaid. -/
@[req "PRV-51"]
theorem coverage_through_paid_expiry (g : Guards) (hp : g.debitNeedsPaid = true)
    (hd : g.deliveryBeforeExpiry = true) (s : State) (ha : debitAuthorized g s = true)
    (fp : Funding.Params) (hs : fp.startsAtMark = true) (hk : fp.usageKeyFrom = .incrementEnd)
    (hmd : fp.markDiscards = true) (he : fp.seedOnBillable = true) (hx : fp.exitPosts = true)
    (initial : Funding.World) (origin : Nat) (hm : initial.mark = some origin)
    (hcov : initial.markCovers) (hempty : initial.charged = []) (hu : initial.prepaid = none)
    (hnq : initial.quarantined = false) (rate : Rat) (hrate : 0 ≤ rate) :
    ∃ delivered expiry, s.deliveredAt = some delivered ∧ s.paidExpiry = some expiry ∧
      delivered < expiry ∧
      (origin ≤ delivered →
        (∀ t, Funding.Covered
            (Funding.exitSubject fp (Funding.seed fp initial delivered) expiry rate).charged t ↔
          delivered ≤ t ∧ t < expiry) ∧
        (Funding.exitSubject fp (Funding.seed fp initial delivered) expiry rate).charged.Pairwise
          (fun a b => ∀ t, ¬ (Funding.Inside t a ∧ Funding.Inside t b))) := by
  obtain ⟨delivered, expiry, hda, hpe, hlt, -, -⟩ := debitAuthorized_evidence g hp hd s ha
  refine ⟨delivered, expiry, hda, hpe, hlt, fun ho => ?_⟩
  have trace : Funding.LifecycleTrace fp initial origin
      (Funding.exitSubject fp (Funding.seed fp initial delivered) expiry rate) expiry none
      ([] ++ [(delivered, expiry)]) (some expiry) :=
    Funding.LifecycleTrace.exit
      (Funding.LifecycleTrace.enter (Funding.LifecycleTrace.initial (p := fp) hnq) delivered ho)
      expiry rate (Nat.le_of_lt hlt) hrate
  obtain ⟨hcovered, hdisjoint⟩ :=
    Funding.lifecycle_coverage fp hs hk hmd he hx initial origin hm hcov hempty hu trace
  refine ⟨fun t => ?_, hdisjoint⟩
  rw [hcovered t]
  simp [Funding.Covered, Funding.Inside]

/-- The same span from an unmarked subject's first seed
(`Provisiond.Funding.unmarked_lifecycle_coverage`): every second from delivery to the paid expiry
is priced once, by a metered interval or by the prepaid first unit when the funding state
records one. The meter prices no second outside that span. -/
@[req "PRV-51"]
theorem first_seed_priced_through_paid_expiry (g : Guards) (hp : g.debitNeedsPaid = true)
    (hd : g.deliveryBeforeExpiry = true) (s : State) (ha : debitAuthorized g s = true)
    (fp : Funding.Params) (hs : fp.startsAtMark = true) (hk : fp.usageKeyFrom = .incrementEnd)
    (hmd : fp.markDiscards = true) (he : fp.seedOnBillable = true) (hx : fp.exitPosts = true)
    (initial : Funding.World) (hm : initial.mark = none)
    (hcov : initial.markCovers) (hempty : initial.charged = []) (hu : initial.prepaid = none)
    (hnq : initial.quarantined = false) (rate : Rat) (hrate : 0 ≤ rate) :
    ∃ delivered expiry, s.deliveredAt = some delivered ∧ s.paidExpiry = some expiry ∧
      delivered < expiry ∧
      let w := Funding.exitSubject fp (Funding.seed fp initial delivered) expiry rate
      (∀ t, Funding.Covered w.charged t ↔
        delivered ≤ t ∧ t < expiry ∧ ¬ Funding.Prepaid w t) ∧
      (∀ t, delivered ≤ t → t < expiry → Funding.Covered w.charged t ∨ Funding.Prepaid w t) ∧
      w.charged.Pairwise (fun a b => ∀ t, ¬ (Funding.Inside t a ∧ Funding.Inside t b)) := by
  obtain ⟨delivered, expiry, hda, hpe, hlt, -, -⟩ := debitAuthorized_evidence g hp hd s ha
  refine ⟨delivered, expiry, hda, hpe, hlt, ?_⟩
  have trace : Funding.LifecycleTrace fp initial delivered
      (Funding.exitSubject fp (Funding.seed fp initial delivered) expiry rate) expiry none
      ([] ++ [(delivered, expiry)]) (some expiry) :=
    Funding.LifecycleTrace.exit
      (Funding.LifecycleTrace.enter (Funding.LifecycleTrace.initial (p := fp) hnq) delivered
        (Nat.le_refl _))
      expiry rate (Nat.le_of_lt hlt) hrate
  obtain ⟨hcovered, hpriced, _, hdisjoint⟩ :=
    Funding.unmarked_lifecycle_coverage fp hs hk hmd he hx initial delivered hm hcov hempty hu trace
  refine ⟨fun t => ?_, fun t h1 h2 => hpriced t (by simp [Funding.Covered, Funding.Inside, h1, h2]),
    hdisjoint⟩
  rw [hcovered t]
  simp [Funding.Covered, Funding.Inside, and_assoc]

/-- `LDG-39`: "If there is confirmed payment and no authorized customer debit on absent or
abandoned resolution, or on observed resolution after release, record the operator deficiency in
the offer's provider-native currency." A paid create resolved `absent` or `abandoned` is not
debited: the tenant's ledger stays where it was, the commitment is released, and the confirmed
payment's recorded cost becomes the operator's deficiency. `LDG-66` says the deficiency "MUST NOT
alter any tenant balance": by `Provisiond.Ledger.deficiency_is_not_a_balance`, no tenant's
available balance reads it. -/
@[req "LDG-39"]
theorem paid_undelivered_is_a_deficiency (g : Guards) (cg : Claim.Guards) (p : Restore.Params)
    (s : State) (expiry : Nat) (hpaid : s.paidExpiry = some expiry)
    (hst : s.row.status = .needsReconciliation) (hres : s.resolution = none)
    (resolution : PayFirstPilot.Resolution) (hne : resolution ≠ .observed)
    (listed : List Listed) (readAt : Nat) (payerOpen : List Nat)
    (resourceAbsence : Option ResourceAbsence) (node : Option NodeEvidence)
    (habsence : resolution = .absent → resourceAbsence.isSome = true) :
    (step g cg p s (.resolve resolution listed readAt payerOpen resourceAbsence node)).resolution = some resolution ∧
      (step g cg p s (.resolve resolution listed readAt payerOpen resourceAbsence node)).ledger = s.ledger ∧
      (step g cg p s (.resolve resolution listed readAt payerOpen resourceAbsence node)).commitmentOpen = false ∧
      (step g cg p s (.resolve resolution listed readAt payerOpen resourceAbsence node)).deficiencyMsat = s.costMsat ∧
      ∀ b : Ledger.Balances,
        ({ b with deficiency := b.deficiency + s.costMsat } : Ledger.Balances).available =
          b.available := by
  have hstep : step g cg p s (.resolve resolution listed readAt payerOpen resourceAbsence node) =
      { s with
        row := { s.row with status := .failed },
        resolution := some resolution,
        commitmentOpen := false,
        deficiencyMsat := s.costMsat } := by
    cases resolution with
    | observed => exact absurd rfl hne
    | absent => simp [step, hst, hres, absenceAllowed, hpaid, habsence rfl]
    | abandoned => simp [step, hst, hres]
  rw [hstep]
  exact ⟨rfl, rfl, rfl, rfl, fun b => Ledger.deficiency_is_not_a_balance b _⟩

/-- `PRV-51`: "An absence read may still supply evidence for a qualified resolution `absent`."
A confirmed payment cannot establish resource absence. -/
@[req "PRV-51"]
theorem paid_absent_requires_resource_evidence (g : Guards) (cg : Claim.Guards)
    (p : Restore.Params) (s : State) (hpaid : s.paidExpiry.isSome = true)
    (hres : s.resolution = none) (listed : List Listed) (readAt : Nat) (payerOpen : List Nat)
    (resourceAbsence : Option ResourceAbsence) (node : Option NodeEvidence)
    (h : (step g cg p s (.resolve .absent listed readAt payerOpen resourceAbsence node)).resolution =
      some .absent) :
    resourceAbsence.isSome = true := by
  by_cases hevidence : resourceAbsence.isSome = true
  · exact hevidence
  · simp [step, absenceAllowed, hpaid, hres, hevidence] at h

/-- `PRV-51` step 6: a create the provider's record does not show paid resolves `absent` "only
once every invoice the provider's record lists for the order is shown unable to settle". Where
the resolution is recorded, the read was made after every listed invoice's expiry, shows each
unpaid, and the payer's record shows no payment to any of their hashes pending or succeeded. -/
@[req "PRV-51"]
theorem absent_requires_all_unsettleable (g : Guards) (hg : g.absentNeedsUnsettleable = true)
    (cg : Claim.Guards) (p : Restore.Params) (s : State) (hunpaid : s.paidExpiry = none)
    (hres : s.resolution = none) (listed : List Listed) (readAt : Nat) (payerOpen : List Nat)
    (resourceAbsence : Option ResourceAbsence) (node : Option NodeEvidence)
    (h : (step g cg p s (.resolve .absent listed readAt payerOpen resourceAbsence node)).resolution = some .absent) :
    ∀ i ∈ listed, i.expiry < readAt ∧ i.paid = false ∧ i.hash ∉ payerOpen := by
  simp only [step] at h
  split at h
  · simp only [absenceAllowed, hunpaid, hg, Option.isSome_none, Bool.false_eq_true, if_false,
      Bool.not_true, Bool.false_or] at h
    split at h
    · rename_i hu
      intro i hi
      have hu' : unsettleable listed readAt payerOpen = true := by
        cases listed with
        | nil => rfl
        | cons _ _ => simpa [unpaidAbsence] using hu
      have hi' := List.all_eq_true.mp hu' i hi
      simp only [Bool.and_eq_true, decide_eq_true_eq, Bool.not_eq_true', List.contains_eq_mem,
        decide_eq_false_iff_not] at hi'
      exact ⟨hi'.1.1, hi'.1.2, hi'.2⟩
    · simp [hres] at h
  · simp [hres] at h

/-- `PRV-51`'s rule for an unpaid order the provider removed: with an invoice recorded and none
listed, a recorded `absent` rests on the paying node's evidence. It names the recorded hash, was
read after the invoice's expiry by more than the clock margin and no earlier than the end of the
last authorization, shows no payment or only a failed one, and the provider's reads show no
machine. -/
@[req "PRV-51"]
theorem removed_order_absent_requires_node_evidence (g : Guards)
    (hg : g.absentNeedsUnsettleable = true) (cg : Claim.Guards) (p : Restore.Params) (s : State)
    (hunpaid : s.paidExpiry = none) (hres : s.resolution = none) (invoice : Invoice)
    (hinvoice : s.invoice = some invoice) (readAt : Nat) (payerOpen : List Nat)
    (resourceAbsence : Option ResourceAbsence) (node : Option NodeEvidence)
    (h : (step g cg p s (.resolve .absent [] readAt payerOpen resourceAbsence node)).resolution =
      some .absent) :
    ∃ n, node = some n ∧ n.hash = invoice.hash ∧ invoice.expiry + n.margin < n.readAt ∧
      n.noAuthorizationSince ≤ n.readAt ∧ (n.payment = .none ∨ n.payment = .failed) ∧
      n.machineAbsent = true := by
  simp only [step] at h
  split at h
  · simp only [absenceAllowed, hunpaid, hg, hinvoice, unpaidAbsence, Option.isSome_none,
      Bool.false_eq_true, if_false, Bool.not_true, Bool.false_or] at h
    split at h
    · rename_i hu
      cases node with
      | none => simp at hu
      | some n =>
        simp only [Option.any_some, removedOrderUnsettleable, Bool.and_eq_true, Bool.or_eq_true,
          beq_iff_eq, decide_eq_true_eq] at hu
        exact ⟨n, rfl, hu.1.1.1.1, hu.1.1.1.2, hu.1.1.2, hu.1.2, hu.2⟩
    · simp [hres] at h
  · simp [hres] at h

/-- `PRV-51`: "Unused paid time a provider returns as account credit is not a refund. It MUST NOT
reduce a recorded provider cost, credit a tenant, or be spent by the deployment." Credit returned
on delete changes nothing the deployment holds: not the tenant's ledger, not the recorded cost,
not the deficiency, and not what the deployment counts as its own to spend. -/
@[req "PRV-51"]
theorem delete_credit_is_not_a_refund (g : Guards) (hc : g.creditIsNotRefund = true)
    (cg : Claim.Guards) (p : Restore.Params) (s : State) (msat : Nat) :
    step g cg p s (.deleteCredit msat) = s := by
  simp [step, hc]

end Provisiond.PayFirst
