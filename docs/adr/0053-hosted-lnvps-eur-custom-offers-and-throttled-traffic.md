# Hosted LNVPS EUR custom offers and throttled traffic

**Status:** accepted specification amendment (2026-12-17). The owner chose “Follow rec” at
15:13 UTC for M7, the offline specification amendment after the live rehearsal.

## Context

The [hosted observations](../../08-provider-notes.md#hosted-observations-2026-12-17) cover the
monthly `custom:7` quote, the throttle terms observed in the dated source review, and the
live unpaid order, guarded Lightning payment, delivery and direct-client cleanup. The same
record lists the assumptions that require account evidence.

## Decision

- **Invoice and cost.** See `PRV-51` step 3 for invoice validation and `STO-61` for the
  retained basis. The invoice amount measures the payment, while the offer's minor units
  identify the native cost. Both are needed to reconcile a payment after the create's
  commitment or operation has retired. See `LDG-39` for cost accounting.
- **Traffic.** The traffic terms describe a bandwidth change with zero overage exposure.
  The priced-allowance path needs headroom for traffic incurred between the last counter
  read and deletion. See `PRV-44` for the bound, `PRV-13b` for its evidence and sale
  gate, and `WIR-30` for disclosure.
- **Rate scope.** See `OVR-20` for the dedicated wallet pilot and `LDG-58` for customer
  pricing. Fixed wallet funding, the invoice cap, separate payer approval and disposable
  test data bound what the pilot can lose.

## Considered options

- **Require identical offer and invoice currencies for every channel.** This excludes the
  observed hosted monthly offer even with an approved conversion and a bounded payment.
- **Treat the hosted rate itself as sufficient on a customer account.** The provider would
  control both the price and the rate used to value it. The rate window protects customer
  balances from dependence on a single venue or upstream feed.
- **Treat throttling as unlimited or as priced overage.** Unlimited would conceal a service
  limit. Applying overage headroom and cancellation would address a liability the evidenced
  throttle term does not create.

## Consequences

See `OVR-20` for admission and the separate approval of real orders and payments. The
rehearsal supplies evidence for the tested offer and provider account. Further hosted claims
need their own evidence as described in the provider notes. Conformance is exercised by the
[appended checklist cases](../../10-conformance-checklist.md#hosted-lnvps-invoice-and-traffic-terms).
