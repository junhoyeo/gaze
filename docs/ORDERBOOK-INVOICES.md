# Invoices for pooled price levels

The price of a share is an integer `p` from 1 through 9,999 in units of
`1/10,000` ugnot. A transfer of collateral must be a whole number of ugnot.
The unit in every example below is the smallest unit the bank can transfer.
This policy is for `r/gauge/orderbook`, not the individual orders in
`r/gauge/pmrouter` or the bootstrap vault.

## One rounding per cycle

Let `B = 10,000` and let `Q` be the cumulative shares traded at the same level
in the current cycle. A level belongs to one market, outcome, price and book
side. An ask has received `ceil(Q*p/B)` ugnot. A bid has paid `floor(Q*p/B)`.
An accepted fill for `q` more shares moves **the difference** between that
invoice at `Q+q` and the invoice at `Q`. This bounds the rounding error by
less than one ugnot for the cycle, even if many transactions fill the level.

The implementation stores no growing traded-volume counter. `Remainder` is an
integer in `[0, B)`. Call it `r`. For an ask it is the fractional price already
paid, and for a bid it is the fractional price still unpaid:

| Level | Initial `r` | Invoice for `q` more shares | Next `r` |
| --- | ---: | --- | --- |
| Ask | 0 | `c = ceil((q*p - r) / B)` | `r + c*B - q*p` |
| Bid | 0 | `c = floor((q*p + r) / B)` | `r + q*p - c*B` |

Both transitions keep `r` in range by the definition of integer division.
Summing the transitions cancels all the intermediate remainders. This gives
the two cumulative formulas above. The remainder resets on depletion or when
the last provider closes a cycle. A claim, a new provider joining an active
level, or a different taker **does not** reset it. A new cycle can start even
while a provider has not collected the old cycle’s payout.

The bound is per cycle, not over all cycles or per account. Adjacent fills can
trade the same quantity for different integer amounts. A per-fill deviation in
either direction can approach one ugnot. Choose meaningful lot sizes and use
aggregate limits. The book does not keep separate fractions for takers.

## Executable sizes and views

- `QuoteFillAsk` returns the exact send for the requested shares. Zero means
  the requested size has no paid fill. For a direct `FillAsk`, send the quoted
  amount and set a collateral ceiling. A concurrent fill can change both the
  quantity available and the price of the next lot. The call rechecks both.
- `QuoteAskLevel` and `QuoteBidLevel` return a pair `(shares, collateral)` for
  the executable portion of one level. They do not change the carry. A sweep
  uses the same calculations and skips a lot with zero consideration.
- For ask budget `C`, the most shares affordable are
  `floor((C*B + r) / p)`, capped at inventory. If even the entire remainder
  would cost zero, `AskDepth` and the best-price index omit it. The shares
  still belong to the providers. They can withdraw, migrate or add inventory;
  `AskInfo` still shows the physical inventory.
- For bid collateral `D > 0`, the first quantity that exhausts it is
  `ceil((D*B - r) / p)`. Since `p < B`, its invoice is exactly `D`. A sweep
  never transfers more shares than that quantity. A direct `SellToBid` must
  fit completely and pay at least the seller’s minimum.
- The book never transfers shares for zero collateral. In particular, a
  single share at a fresh 1 bps bid no longer receives one whole ugnot. The
  seller must offer at least 10,000 shares there to receive one ugnot.

## Examples checked in the Gno suite

At a 4,000 bps ask with five shares, the first share costs 1 and carries a
credit of 6,000. Another single share would cost zero, so that order does not
execute. A sweep can buy the remaining four for 1. The five shares together
cost 2. If only one share remains and cannot execute, withdrawing it closes
the cycle. Putting the share back starts with zero credit.

At a 4,000 bps bid with three ugnot, the first four shares pay 1, leaving an
unpaid fraction of 6,000. The next share pays 1. Three more pay the last 1,
so a sweep offering ten more transfers only three. Total: eight shares for
three ugnot. The remainder of 2,000 does not enter the next cycle.

Run `gno test ./r/gauge/orderbook` from the repository root. `invoice_test.gno`
checks the cumulative identities, the inverse quantities, zero transfers,
passage between direct fills and sweeps, cancellation, visibility and refill.
The provider accounting tests separately check how those whole-unit payments
are divided among providers.
