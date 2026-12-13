# Pooled execution: bounded book reads and sweeps

This note describes how the price level orderbook in `r/gauge/orderbook` walks its
levels, and how the router's book quotes follow the same walk. It covers the ask
and bid pools of the orderbook realm. The escrowed peer to peer orders of
`r/gauge/pmrouter` are a separate venue and are not described here.

## The level index

Each side of a market keeps an ordered index of its active price levels, keyed
by the price padded to four digits. A level leaves when it runs out of depth.
An ask also leaves when the previous payment covers its entire remaining lot:
no positive price can be charged for it. Its providers may still withdraw or
add inventory. A deposit that makes a trade payable puts it back in the index.
Every read below takes the index in book order:

- asks from the cheapest price up, because a buyer wants the lowest price;
- bids from the highest price down, because a seller wants the highest price.

The bounds apply inside the iteration of the tree. The walk stops after a fixed
number of entries. This bounds the number of levels visited, not the cost of
finding a key in a growing tree. A page can read one extra entry to set `More`.

## Bounds

| Constant | Value | Applies to |
| --- | --- | --- |
| `orderbook.MaxSweepLevels` | 16 | `SweepAsks` and `SweepBids`, and through them `router.BuyWithSweep`, `router.SellWithSweep` and `router.MintAndSellOther` |
| `orderbook.MaxQueryLevels` | 32 | each page of `AskPage` and `BidPage`, and each side of `GetOrderbook` and `Render` |

`BestAsk`, `BestBid` and `GetSpread` read one level of each side they report.

## Sweeps

A sweep fills an order from a prefix of one side: the active levels in book order
from the best price, up to the caller's price limit, at most `MaxSweepLevels` of
them. `SweepAskLevels(marketId, isYes, maxPriceBps)` and
`SweepBidLevels(marketId, isYes, minPriceBps)` return exactly that prefix for the
current state, and the sweeps iterate over it.

1. The price limit is inclusive. A buy fills a level priced at `maxPriceBps`, and
   a sell fills a level priced at `minPriceBps`.
2. A limit outside 1 to 9999 basis points skips the book: 0, a negative value,
   and 10000 or more. The sweep then fills nothing. `BuyWithSweep`,
   `SellWithSweep` and `MintAndSellOther` apply the same rule and do not call the
   book at all.
3. The part of an order that the prefix cannot fill stays with the caller.
   `SweepAsks` refunds the unspent collateral to `refundTo`, and `SweepBids`
   takes only the shares it sells. In the router, the rest of a buy goes to the
   vault, the AMM and the mint path, and the rest of a sale goes to the AMM and
   the merge solver.
4. A level that a sweep empties leaves the index. A later sweep therefore starts
   at the levels that are then the best. An order that should reach deeper than
   one sweep is sent as a further sweep, in another message or in the same
   transaction.
5. The level count that a sweep returns is the number of levels it filled, at
   most `MaxSweepLevels`.

The [running invoice](ORDERBOOK-INVOICES.md) determines how much a sweep can
fill. For price `p` in basis points and remaining level depth `D`:

- With budget `b` and ask credit `c`, buy up to
  `min(D, floor((10000*b + c)/p))` shares. The payment for `q` shares is
  `ceil((q*p - c)/10000)`.
- With `s` shares and unpaid bid remainder `u`, sell up to
  `min(s, ceil((10000*D - u)/p))` shares. The payment is
  `floor((q*p + u)/10000)`. The upper bound ends the fill at the first
  share that exhausts the collateral.
- Both remainders are in ten-thousandths of a coin. A lot with zero payment
  does not execute. It still counts toward the traversal limit if the level
  was in the prefix, so the sweep can fill fewer than 16 levels even when it
  leaves shares or collateral unspent. A later price may have a different
  remainder. The walk continues within the prefix.

## Reads

`AskPage(marketId, isYes, afterBps, limit)` returns the active ask levels priced
above `afterBps`, cheapest first. `BidPage(marketId, isYes, beforeBps, limit)`
returns the active bid levels priced below `beforeBps`, highest first. A cursor of
0 starts at the best price. A `limit` outside 1 to `MaxQueryLevels` reads
`MaxQueryLevels` levels.

Both return a `LevelPage`:

| Field | Meaning |
| --- | --- |
| `Levels` | at most `limit` levels in book order, each with its depth when the page was read |
| `More` | true when the side has active levels beyond the last one in `Levels` |
| `Next` | the price of that last level when `More` is true, which is the cursor of the next page, and 0 otherwise |

A client reads a side by passing `Next` back until `More` is false. Each page is
read in its own call, so the pages together are not one snapshot. A level that
changes between two calls appears as it was when its page was read. A level
that appears behind the cursor is not returned by later pages, and a level that
appears ahead of it is.

`GetOrderbook(marketId, isYes)` returns the first page of both sides, the best
price and depth of both sides, and the flags `MoreAsks` and `MoreBids`. When a
flag is true, `AskPage` or `BidPage` with the price of the last level shown as the
cursor continues that side. `Render` shows the same leading levels. Its summary of
all markets writes the level count of a cut side as "more than 32" rather than
32. The page of one market lists the leading levels of each side and names the
cursor that continues a cut side.

`AskDepths`, `BidDepths` and `DepthsAt` read the price levels that the caller
lists, as before.

## Quotes

`router.QuoteBuyWithSweep` and `router.QuoteSellWithSweep` quote the book part of
`BuyWithSweep` and `SellWithSweep`. The book runs before any other venue, so this
is the first part of the route. The quotes read `SweepAskLevels` and
`SweepBidLevels` and use `QuoteAskLevel` and `QuoteBidLevel` for each invoice. On the same state, a quote
therefore matches the fill:

- `QuoteBuyWithSweep` returns the shares the book delivers and the collateral it
  leaves for the router venues;
- `QuoteSellWithSweep` returns the collateral the bids pay and the shares they
  leave for the AMM.

A limit outside 1 to 9999 basis points quotes nothing from the book and leaves the
whole amount, as the execution does. These two quotes do not price the rest of
the order. `QuoteBootstrapBuy` and `QuoteSellWithBootstrap` quote the router
venues. A transaction that changes the book between a quote and a fill changes
the fill; `minSharesOut` and `minOut` protect the order.

## Choice of the bounds

Sixteen levels cover a wide range of a book: with levels 100 basis points apart,
the first and sixteenth levels are 15 percentage points apart. A query returns twice as many
levels, so a client can show the levels a sweep would take and the next ones in
one read.

The cost grows with each level read. `gno test -v` reported the following VM
gas on the traversal prototype (`301c83b`), before cumulative invoices were
integrated, on books with 100 shares per level. Each figure is the difference from a
test that only built the same book, and each test ran in its own `gno test`
call. These are test VM measurements, not on-chain fees, and differences below
about one million gas are within the noise of the method.

| Operation | Additional gas |
| --- | --- |
| `SweepAsks` that fills 1 of 16 levels | about 12 million |
| `SweepAsks` that fills all 16 levels | about 38 million |
| `BestAsk` on 64 levels | below the noise |
| `AskPage` of 32 levels on 64 levels | about 9.5 million |
| `GetOrderbook` on 64 ask levels | about 9 million |
| both pages of 64 levels | about 22 million |

These measurements informed the limits. They do not estimate gas for the
integrated accounting code or establish a worst-case fee.

## Tests

- `r/gauge/orderbook/traversal_test.gno` covers sweeps on sides deeper than
  `MaxSweepLevels` and the next sweep, inclusive limits, limits outside the range,
  the cursor walk of both sides, live depths after fills and withdrawals, the
  truncation flags of `GetOrderbook` at exactly `MaxQueryLevels` levels and one
  more, and `Render` on a cut side.
- `r/gauge/router/bookquote_test.gno` compares both quotes with `BuyWithSweep`
  and `SellWithSweep` on a book deeper than one sweep, on odd prices and depths
  where rounding matters, at the price limit and one basis point past it, and on
  limits that skip the book.
