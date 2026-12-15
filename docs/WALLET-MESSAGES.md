# Messages a wallet can send

A trading wallet calls the realm that owns the operation. A `MsgCall` supplies
its arguments in order as strings. The VM supplies the leading `cur realm`;
do not send it as an argument. The package path is `gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/` plus
the realm name below. Use a local development node for these examples.

## Which numbers to send

- Coin and share amounts in individual operations, slippage bounds and spending
  ceilings are signed `int64` values, from 0 through 9,223,372,036,854,775,807.
  Send integers in base units without commas, fractions or a denomination in
  the argument. Integer arguments use no leading zeroes or plus sign.
  A negative amount is rejected, not converted into an unsigned
  value. A value outside the range does not fit a message argument.
- A paid call has a separate coin send. For example, a `250000` buy budget
  requires `-send 250000ugnot`, even when part of that budget may be refunded.
  See the [payment table](../README.md#25-trust-boundaries). Omit `-send`
  entirely for an unpaid operation. The VM rejects a `MsgCall` whose coin
  send is never read. In the node check, sending 1 ugnot with `shares.Approve`
  rolls back both the allowance change and the credit. The signer still pays
  the transaction fee.
- Market thresholds, bounds, metric observations, report values and the
  allowance in `shares.Approve` are decimal strings for unsigned 256-bit
  integers. Use the digit sequence itself, without a type suffix or quotes
  inside the value. Keep it as a string rather than passing through a
  floating-point number. For instance, `123456789012345678901234567890`
  is a valid metric, `0` revokes an allowance, and `2^256 - 1` written out
  in decimal selects the ledger's unlimited allowance.
- The Gno types `address`, `Kind` and `Op` have string or integer base types.
  Use the canonical lower-case address, the numeric enum value and `true` or
  `false` for booleans. Pass [one comma-separated string per proof](PROOF-MESSAGES.md).
  Typed quote functions and return values are not transaction arguments.

Use `gaspm` metric kinds 0 through 4 or 10 through 16. A range includes both
endpoints and requires its lower bound to be at most its upper bound. An
unknown kind or a reversed interval fails before the market opens.

## Who gets the position or payment

A wallet must use the exact lower-case bech32 spelling of a recipient.
Orderbook, pmrouter and router entries that default to the caller keep that
default. Set both `to` and `refundTo` deliberately on `SweepAsks`; one
receives shares, the other any refund. A seeded bootstrap requires an LP
recipient. When a direct `amm`, `pamm` or `pm` call takes a receiver, pass
it explicitly. There is no default to the caller on those paths.

For `pmrouter.MakeOrder`, `to` owns the order. That account, not necessarily
the payer, can cancel or collect. A pooled deposit or migration likewise
records the position for its recipient. An address check cannot tell whether
a recipient still controls the account.

## Replacing `router.Multicall`

The router no longer accepts a list of operations. Build one message per
operation and, when they must all succeed together, include them in **one
signed transaction**. Broadcasting them one at a time is not atomic. A later
failure in a transaction rolls back the earlier operations, not its fee.
The [transaction example](../README.md#paying-by-msgcall) shows the format.

| Former operation | Call instead | Important difference or limit |
| --- | --- | --- |
| `sell` | `router.Sell` | Set `minOut` on the sale. |
| `deposit` | `router.DepositToVault` | Use shares the caller holds. A further deposit can extend the cooldown. |
| `withdraw` | `router.WithdrawFromVault` | Request a positive upper bound. The receiver gets up to that many of the caller's shares. An empty receiver means the caller. Collect settled collateral via `router.ClaimProceeds`. |
| `merge` | `pamm.Merge` | Merges up to the requested amount and the available YES and NO balances. The old batch required enough of each for the full amount. Pass an explicit receiver. |
| `claim` | `pamm.Claim` or `pamm.ClaimAmount` | Redeem the whole winning balance or a specific positive amount, respectively. Pass an explicit receiver. This is distinct from claiming vault proceeds. |
| `ask` | `orderbook.DepositShares` | List shares the caller already owns. |
| `sellBid` | `orderbook.SellToBid` | The sale must fit the level and reach the specified minimum. |

For example, the argument order for an unpaid vault deposit is market id,
YES or NO, amount, receiver. The example deposits 100 YES for the signer.
Replace the bracketed fields with actual values.

```sh
gnokey maketx call -pkgpath gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -func DepositToVault \
  -args '<marketId>' -args true -args 100 -args '<signerAddress>' \
  -gas-fee 1000000ugnot -gas-wanted 100000000 -chainid dev \
  -remote 127.0.0.1:26657 -broadcast=false '<key>'
```

Zero does not have a universal meaning. A pooled withdrawal or migration of
zero selects every whole unit; a zero vault withdrawal is invalid. A zero
price limit skips the pooled book but imposes no price constraint on an
individual order route. A zero minimum output sets no minimum. A caller that
needs a deadline must use an entry point that takes one.

For `pamm.SellYes` and `SellNo`, a zero `swapAmount` requests a half split.
For `pamm.SellYesForExactCollateral` and `SellNoForExactCollateral`, a zero
input maximum means no maximum. In contrast, `amm.SwapExactOut` requires a
positive `amountInMax`. Do not reuse a zero sentinel across venues.

Derive a market id with the **creator** as the first argument to `GetMarketId`.
The creator is the immediate caller, including the caller of a supported
factory. It does not get control of fees, closing or resolution. See
[market identity](MARKET-IDENTITY.md) before updating a client or indexer.

## What remains typed

The Gno VM at `a9d308e` reports base argument types with `vm/qfuncs` and
converts arguments in `gno.land/pkg/sdk/vm/convert.go`. On a local node we
read the ten realms, selected exported functions whose first parameter is the
realm, and excluded this implicit argument. Of 154 crossing functions, 144
used only `string`, `bool`, `int`, `int64` and `uint64` as base types. That
is a type count, **not** a count of functions any user may call or proof that
every input succeeds. In particular, `pamm.CreateMarketFor` has encodable
arguments but accepts only the three designated factory realms.

The other ten have structured arguments:

| Purpose | Functions | Wallet path |
| --- | --- | --- |
| Fee configuration | `amm.OpenMarket`, `amm.SetPolicy`, `pamm.SetDefaultFeeConfig`, `pamm.SetMarketFeeConfig` | Realm or administrator operations with a typed policy, not trader messages. |
| Internal custody | `pamm.Credit`, `shares.Mint`, `shares.Burn`, `shares.Move` | Restricted to authorized realms. Use the market, liquidity or transfer entry points. |
| Batch helpers | `gaspm.BatchCreate`, `pamm.ClaimMany` | Use individual creation or claim messages. `ClaimMany` skips markets without winnings; `Claim` does not. Select eligible markets first. |

To inspect a deployed realm's arguments, for example:

```sh
gnokey query vm/qfuncs -data gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router -remote 127.0.0.1:26657
```

The [node check](DEMO.md#node-rollback-check) goes beyond the signature count.
It sends actual payments, deposits and approvals, checks a large metric and
creator forwarding, and confirms that a premature vault withdrawal fails.
