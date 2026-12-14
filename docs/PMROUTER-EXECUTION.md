# Bounded order execution in `r/gauge/pmrouter`

This note describes how the escrowed order layer finds, fills and lists resting
orders without reading the order history. It covers the live order index, the
limits of `FillOrdersThenSwap`, expiry, and the views. The [payment rules](PORTING.md#the-escrowed-order-layer)
apply to both direct and routed fills. Both directions now carry fractional
prices from one fill to the next.

## Compatibility

Use a fresh deployment. A populated realm needs an explicit migration for
its order index and history keys. Replaying the index alone would not update
old partial orders to the new cumulative bid rule. This repository does not
perform that migration. Clients must supply the new `limitPriceBps` argument
between `limit` and `minOut`. Pass zero to omit the resting-order constraint.

## The live index

The realm keeps one index for each market, side (YES or NO) and direction (buy
orders or sell orders). An index lists the orders that are neither filled nor
cancelled. Its key has two parts.

1. The price part is `floor(collateral * 2^128 / shares)`, written as 48 hex
   digits. Order amounts enter as int64, so both amounts are below 2^63. Two
   different prices then differ by more than 2^-126, and their scaled values
   differ by more than four, so equal price parts mean equal prices. A buy order
   inverts the bits of the price part, so the highest bid sorts first.
2. The placement part is the order's `Index`, its position among the orders of
   its market, written as 16 hex digits. Orders at the same price therefore
   sort in the order they were placed.

A walk from the start of an index meets the orders in the order a taker fills
them: sell orders from the lowest price, buy orders from the highest price, and
equal prices first come, first served.

| Event | Index change |
| --- | --- |
| `MakeOrder` | lists the order |
| A partial fill | none; the order keeps its place |
| The fill that completes an order | removes it |
| `CancelOrder` | removes it; a second cancel changes nothing |
| A route reads an expired order | removes it |
| `PruneExpiredOrders` reads an expired order | removes it |

Removing an order from the index does not change the order. Its maker still
cancels it to take back the escrow and claims its proceeds as before. Every
operation on an index costs `O(log n)` in the number of orders that the index
lists. Filled and cancelled orders are not listed, so the cost does not depend
on the history of the market.

The history views `GetMarketOrderHashes` and `GetUserOrderHashes` keep every
order. Their keys now carry a 19-digit position, so a page starts at the key of
its offset instead of counting the earlier keys.

## Routes

`FillOrdersThenSwap(marketId, isYes, isBuy, amount, limit, limitPriceBps,
minOut, to, deadline)` fills resting orders first and sends the rest to the
AMM. A buy fills sell orders with the collateral `amount`. A sale fills buy
orders with the share `amount`. `limitPriceBps` is new; every argument is a
string, a boolean, an int64 or an address, so a `MsgCall` can pass them, and
`PruneExpiredOrders` follows the same rule.

The route first plans the book part without changing anything, then fills the
planned orders. The plan and `FillOrder` share one function for the amounts of
a fill, so a fill moves exactly what the plan counted. The walk handles each
index entry in this way:

1. An expired order is removed from the index.
2. The first order beyond the price limit ends the walk. Every later order has
   a worse price.
3. An all-or-nothing ask is skipped if it costs more than the remaining
   budget. An all-or-nothing bid is skipped if it needs more shares than
   the seller has left. A partial fill that would move nothing is also
   skipped. All these orders stay listed.
4. Otherwise the order is filled, in full when the rest of the amount covers it.
   A buy that cannot cover a sell order inverts its cumulative price to find the
   most shares the rest of the budget pays for. A sale that cannot cover a buy
   order sells the rest of its shares.

### Limits

| Argument or constant | Value | Rule |
| --- | --- | --- |
| `limit` | 0 to 50 | The number of orders filled at most. Zero means `DefaultRouteFills`, 50. A negative limit, or one above `MaxRouteFills`, 50, aborts the call instead of filling fewer orders than requested. |
| `limitPriceBps` | 0 or more | The worst price at which a resting order may fill, in basis points of collateral per share: a ceiling for a buy and a floor for a sale. Zero sets no limit, and a negative value aborts. |
| `MaxRouteScan` | 100 | The number of index entries one route reads: filled, skipped and expired orders, and the first order beyond the price limit. |
| `minOut` | 0 or more | The minimum output of the book and the AMM together, as before. |

The price limit compares the exact price of each order, `collateral / shares`,
with `limitPriceBps / 10,000`, so an order between two basis points is admitted
or refused exactly. It applies only to resting orders; the AMM part is bounded
by `minOut`. For a total quantity `q` of shares filled so far, multiply `q` by
the exact price, round up for a sell order and down for a buy order, then
subtract the previous total. A fill changes hands only if its payment is
positive. A partial sell order fill must also leave a positive amount to pay
for the remaining shares. Each payment differs from the exact price of that
fill by less than one collateral unit. All fills together exhaust the order's
escrow exactly when the last share moves.

For example, consider a bid of 12 coins for 20 shares. The first three shares
pay `floor(3 * 12 / 20) = 1`. One more share pays `floor(4 * 12 / 20) - 1 = 1`,
even though a single share would not pay a coin on a fresh bid. The quote and
route count this share. Rounding each sale down separately would leave the
first sellers short and pay the accumulated difference to the last seller.

### Where the walk stops

The walk stops for one of five reasons. `QuoteOrderFills` returns the reason,
and the route reports it in the `OrdersRouted` event.

| Reason | Meaning |
| --- | --- |
| `amount` | The amount is used up. |
| `limit` | The fill limit is reached and more orders are listed. |
| `scan` | `MaxRouteScan` entries were read and more orders are listed. |
| `price` | The next order is beyond the price limit. |
| `end` | No listed order is left, which includes an empty book. |

Whatever the book part leaves goes to the AMM: a buy splits the rest of the
budget and swaps the opposite side, as before, and a sale swaps part of the rest
of its shares and merges the pairs, as
[The AMM part of a sale](#the-amm-part-of-a-sale) describes. Buy dust that the
AMM cannot use after a book fill goes back to the payer, and shares that the AMM
part of a sale does not use stay with the seller. When the walk stops at `scan`
or `limit`, orders that the walk did not read can have better prices than the
AMM. The route does not hide this: the event and the quote report the reason,
and `minOut` bounds the total. A caller that needs those orders can read them
with `GetActiveOrdersPage` and fill them with `FillOrder`, or call the route
again after expired orders are removed.

On a buy, a refused AMM swap (for example because it exceeds the pool's
impact ceiling) still reverts the whole transaction, including earlier book
fills. This venue has no mint fallback. It differs from the market maker's
buy route and from the limited sale described below.

`QuoteOrderFills(marketId, isYes, isBuy, amount, limit, limitPriceBps)` runs
the same plan as a view. It returns the shares and the collateral that the
resting orders would trade, the part of the amount left for the AMM, the number
of fills, the expired orders the route would remove, the entries it would read,
and the stop reason. It does not check that the market is trading.

### The AMM part of a sale

The rest of a sale is planned by `MergeSwap` of `p/gauge/router`, which plans
the sales of `r/gauge/router` as well. The route reads the pool's reserves, its
current fee and `amm.PriceImpactCeilingBps` once, and the plan is the swap that
merges the most pairs with the shares it leaves unswapped.

- The plan prices each swap with the pool's own quote, so the swap returns
  exactly the planned output, rounded as the pool rounds it.
- A swap counts only if its price impact, by the pool's rule, is within the
  ceiling that the pool enforces. A policy whose price impact flag is off, or
  whose limit is zero, sets no ceiling. A sale whose best swap would breach the
  ceiling takes the most output the ceiling allows. It used to abort the whole
  route, book fills included.
- Of the swaps that merge the most pairs, the plan takes the smallest, which
  leaves the seller the most shares.
- The plan runs at most three binary searches, each of at most 63 steps,
  because the amount enters as an int64.

The route swaps the planned shares, takes from the seller only as many more
shares as merge, merges the pairs into collateral for the recipient, and returns
the output above the pairs to the seller. The seller keeps the shares the plan
does not use, and a rest that merges no pair sells nothing. `minOut` bounds the
book and the AMM together, and a sale that receives nothing from either aborts.
`r/gauge/router` uses the same plan with its own rule for that case: its `Sell`
aborts a sale that merges no pair before it takes a share.

## Expiry

An order expires after its deadline, which `MakeOrder` caps at the close of the
market. An expired order cannot be filled. It stays listed until one of these
removes it:

- a route that reads it, which counts it toward `MaxRouteScan`;
- its maker's `CancelOrder`;
- `PruneExpiredOrders(marketId, isYes, isBuy, cursor, limit)`, which anyone may
  call. It reads up to `limit` entries after `cursor`, `MaxPruneScan`, 100, for
  a limit of zero, removes the expired orders among them, and returns how many
  it removed with the cursor of the next call. An empty cursor starts at the
  best price, and an empty next cursor means the walk reached the end of the
  index. A limit above `MaxPruneScan` aborts.

The views skip expired orders that are still listed. Removing expired orders
takes nothing from their makers.

## Views

| View | Behavior |
| --- | --- |
| `GetActiveOrders(marketId, isYes, isBuy, limit)` | The first page of `GetActiveOrdersPage`. It used to list orders in placement order by reading the whole market history. |
| `GetActiveOrdersPage(marketId, isYes, isBuy, cursor, limit)` | Unexpired orders after `cursor`, best price first and in placement order at equal prices, and the cursor of the next page. |
| `GetListedOrderCount(marketId, isYes, isBuy)` | Orders in the index, including expired orders not yet removed. |
| `GetOrderbook(marketId, isYes, depth)` | Bid and ask levels in basis points for up to `depth` unexpired orders among the first 400 listed per direction. It used to aggregate the latest `depth` orders of the market, so a better older order could be missing. |
| `GetMarketOrderHashes`, `GetUserOrderHashes` | History pages in placement order, as before. |
| `QuoteOrderFills` | The plan of a route, described above. |

The page size of every view is `DefaultViewOrders`, 50, for a limit or depth of
zero or less, and at most `MaxViewOrders`, 100. One page of
`GetActiveOrdersPage` reads at most `MaxViewScan`, 400, index entries. A page
can therefore be short, or empty, while its next cursor is not empty; only an
empty next cursor means that no listed order follows. A page continues after
the key of its cursor, so it never repeats an order of the previous page, even
when the book changes between calls.

The same 400-entry scan bound applies to `GetOrderbook` on each side. The
result has no cursor and can be empty even if a live order follows 400 expired
listings. For a complete walk start with `GetActiveOrdersPage` and an empty
cursor. Repeating the same route on unchanged state also starts at the same
price, so a prefix of orders that the taker cannot fill can stop it again.

`GetOrderbook` groups orders by their price rounded down to a basis point.
Several exact prices can share one level, and the last level can hold only part
of the orders at its price. A price above the int64 range of basis points shows
as the largest int64 instead of aborting the view.

## Events

| Event | Fields |
| --- | --- |
| `OrdersRouted` | `marketId`, `isYes`, `isBuy` (the taker's direction), `fills`, `scanned`, `stop` |
| `OrdersPruned` | `marketId`, `isYes`, `isBuy` (the direction of the removed orders), `count` |

`OrderPlaced`, `OrderFilled`, `OrderCancelled` and `ProceedsClaimed` are
unchanged.

## Gas

Measured with `gno test` on books of up to 100 orders and no other history.
The numbers are the gas of that test environment, not a fee estimate on a
network. The measurements compare the previous order scanner with the live
index prototype at `6519628`, before the shared AMM solver and cumulative
bid accounting were integrated.

| Operation | Previous scanner | Index prototype |
| --- | ---: | ---: |
| `MakeOrder` of a sell order, per order | 3.4 million | 4.2 million |
| Route fill, per order | 2.4 million | 2.8 million |
| Route that fills 40 orders | 99.5 million | 116 million |
| Route that fills 50 orders | | 142 million |
| Route that removes 50 expired orders and fills 50 | | 170 million |
| Route, skipped order, per entry | | about 0.16 million |
| Route, expired order removed, per entry | | about 0.5 million |
| `PruneExpiredOrders` that removes 100 orders | | 48 million |
| `GetActiveOrdersPage` of 100 orders | | 13 million |
| `GetOrderbook` over 100 orders | | 13 million |
| `QuoteOrderFills` that plans 50 fills | | 47 million |

The block gas limit that `gnoland start` sets is 3 billion. Before this change
a route read every order the market had ever received and sorted the live
ones. The index avoids this scan. The largest measurement above, 170 million,
is an example, not a gas bound. It excludes any AMM fallback. Larger trees
increase lookup costs even when the same number of orders is visited.

## Not covered

- The price-level orderbook in `r/gauge/orderbook` keeps its own level index.
- The index has no cap on the number of listed orders. Placement costs grow with
  the logarithm of the number of orders an index lists.
- `SwapShares` is a direct AMM operation, not an order route. It accepts
  checked `int64` inputs and does not visit the live index.
