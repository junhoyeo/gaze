# Vault pricing on two Polymarket trade paths

The [D7 sale rule](VAULT-SPEC.md) protects the vault with a trailing high price
and a depth requirement. We tested how much business a vault could do at that
price and what happens if its pool is slow to reflect a move. This is a replay,
not a change to the Gno contracts. All market observations came from Polygon
transactions. None of the orders submitted to the modeled Gaze pool are real.

With a thin modeled pool and buyers comparing routes, the D7 vault filled
**26.0%** of requested collateral in the quieter hour and **3.7%** in the more
volatile hour. A liquid pool won every comparison against the same vault rule.
The difference matters: sending orders to the vault first would have made its
fill rate look like 100% in both pools and both hours.

## What was measured

We selected the YES outcome of the Polymarket market "Will Donald Trump win the 2024 US Presidential Election?" on Polygon PoS (chain 137). Its
[question-preparation transaction](https://polygonscan.com/tx/0xb31a383e6205b0e1a3cb7a009fdf4e0cc657b5ef82514b98556fa883ed925606)
identifies the question. The negative-risk adapter's YES position and the
Conditional Tokens index set 1 produced the same token ID. The recorded
collateral and shares have six decimals. The study did not use a Polymarket
website, API, order book, forecast or quote feed. Gaze is independent of
Polymarket and is not endorsed by it.

[Source metadata](../tools/vault_economics/polygon-source.json) gives the
contracts, RPCs, event topic, token and condition IDs, block ranges, samples
and aggregation procedure. [The input](../tools/vault_economics/polymarket.json)
contains only the YES token ID and 254 minute rows. Gaze stores no individual
trader addresses in this input. The sample covers **17,167** `OrdersMatched`
events on the [exchange](https://polygonscan.com/address/0xc5d563a36ae78145c45a50134d48a1215220f80a).
A taker match can represent multiple maker fills. Counting its `OrderFilled`
events or transfers again would overstate volume.

| Period | Polygon blocks, inclusive | Complete minute ends, UTC | Taker matches | Modeled hour, UTC | YES at start and end | Variation, bps |
| --- | --- | --- | ---: | --- | --- | ---: |
| Quieter | 63,904,850 to 63,908,449 | Nov 5, 2024 07:04 to 09:10 | 12,377 | Nov 5 07:40 to 08:40 | 61.11% to 60.44% | 95.0 |
| More volatile | 63,932,900 to 63,936,499 | Nov 5 23:43 to Nov 6 01:49 | 4,790 | Nov 6 00:19 to 01:19 | 61.26% to 69.51% | 499.4 |

The periods were chosen after a preliminary scan for contrasting activity.
These are two separate samples, not a whole election day or a random sample of
markets. The labels compare the square root of the sum of squared one-minute
price changes over the two replay hours, in basis points, without annualizing.
Each period contains 127 consecutive completed minutes. The first price anchors
a 36-minute warm-up; the next hour supplies the simulated orders, followed by
30 minutes for measuring later prices. No minute or trade was interpolated.

### Reconstruct a minute

1. Query `eth_getLogs` for `OrdersMatched` on the exchange over each range,
   in batches of 100 blocks. Exclude removed logs. Deduplicate by transaction
   hash and log index. Keep only trades of token 0 (collateral) against the
   selected YES token, in either direction.
2. Assign the amount for token 0 to collateral and the amount for YES to
   shares. Sum the integer amounts over the UTC minute `[end - 60, end)` using
   block timestamps. Drop partial minutes at each edge of the range.
3. For collateral `C` and shares `S`, the volume-weighted average execution
   price (VWAP) in basis points is `(20000 * C + S) // (2 * S)`, rounded half
   up. Each row is `[end, vwapBps, sharesRaw, collateralRaw]`.

For example, 13,288,728,905 raw collateral divided by 21,715,535,014 raw shares
quotes the first minute at 6,119 bps after rounding. This is a past trade price,
not a bid, offer, midpoint or available execution price. The model observes it
only at minute end. It models NO at `10000 - vwapBps` and never reads future
prices when choosing a route. The two periods start independently.

All aggregates were checked against the retained logs. The first, middle and
last match in each period were cross-checked against independent block headers,
transaction lists and the corresponding receipts. Those six samples do not
prove inclusion of every log. The offline tests bind the committed minute file
to its SHA-256 digest and token ID, check each price against the two raw sums,
and validate the time windows. They do not contact an RPC.

## What was modeled

The [configuration](../tools/vault_economics/baseline.json) fixes all inputs.
`python3 tools/vault_economics.py run` replays 214 scenarios with 20 deterministic
order-flow seeds each. Each scenario starts afresh. Orders buy one side with a
50% YES probability and log-uniform sizes from 10 to 200 collateral tokens.
Mean arrival intervals are 600 seconds for the baseline and 30 seconds for the
stress flow. Across 20 seeds, each baseline comparison sees the same 109 orders;
each stress comparison sees 2,423. These are simulated orders, not the 17,167
observations that set prices.

- Liquid pool: liquidity parameter 20,000 and 4,000 shares in each vault side.
  Thin pool: 2,500 and 1,500. The large-inventory variant increases the thin
  vault to 2,500 per side. Each token or share represents one million raw units.
- The modeled pool moves to each completed price immediately, or after a delay
  of one or five minutes. Within a timestamp it moves first, then providers
  refill, then orders arrive. Refill scenarios restore inventory at the current
  mark. Other scenarios have no refills.
- D7 prices a side at its highest observed probability over 1,800 seconds, plus
  half the spread, capped at par. The spread widens from 100 bps at even odds to
  500 bps at the extremes. The vault makes no offer before the depth history is
  ready, or if its offer exceeds the minimum two-sided reserve in the window.
- A router-first buyer takes any available vault fill before the AMM. A
  comparing buyer uses the vault route only when it delivers at least as many
  shares as the AMM alone. The model rounds shares down and invoices up. It
  does not model competing order books, network fees, or observed Gaze demand.

## Results

The table uses comparing buyers, thin liquidity, immediate repricing, baseline
flow and no refills. **Fill** is the percentage of requested collateral paid to
the vault across seeds, not the percentage of orders. **Premium** is gross
receipts per share less the modeled mark at the sale. **Markout** uses the mark
30 minutes later. Both are share-weighted, in basis points of par. A blank
premium in the full results means no sale, not a zero return.

| Rule | Quieter fill % | Premium | Markout | Volatile fill % | Premium | Markout |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| D7, 30-minute high | 26.0 | 113.6 | 84.1 | 3.7 | 97.2 | -499.0 |
| 15-minute high | 38.6 | 113.7 | 88.6 | 3.7 | 97.2 | -499.0 |
| 5-minute high | 54.4 | 103.8 | 86.0 | 10.3 | 124.1 | 145.5 |
| 30-minute average | 62.9 | 86.1 | 66.1 | 43.8 | -144.9 | -414.2 |
| Spot | 67.1 | 93.0 | 75.0 | 38.8 | 113.3 | 283.2 |

The 30-minute high made fewer sales than the other price rules in the quieter
hour. In the volatile hour it earned 97.2 bps above the sale-time mark, but
499.0 bps less than the marks 30 minutes later. A positive sale premium does
not establish that selling beat holding. In the thin router-first volatile
case, the YES side lost 2.8 collateral tokens per run relative to holding,
while NO gained 47.3. The [full results](../tools/vault_economics/baseline_results.json)
report sales, starting inventory, refill costs and the hold comparison by side.

### Pool lag and turnover

With immediate repricing, no baseline D7 router-first sale in the liquid or
thin pool was below its current mark. With five minutes of lag in the volatile
hour, 10.1% of those vault fills were below it. A trailing high cannot protect
against a price the pool has not seen.

Depth limits each offer, not total sales across refills. With thin liquidity,
stress arrivals and five-minute refills, peak 30-minute sales on one side were
3.75 times the depth in the quieter period and 4.73 times in the volatile one.
An experimental rolling allowance kept that ratio at or below 1, but reduced
vault fill from 98.7% to 52.7% and from 98.5% to 49.4%, respectively. Allowing
partial depth did not change those four rates. Neither experiment changes D7.

## Run offline

Use Python 3 from the repository root, with no extra dependencies:

```sh
python3 tools/vault_economics_test.py
python3 tools/vault_economics.py run --check
python3 tools/vault_economics.py run --json
```

`--check` compares the full deterministic output against the committed JSON.
To change assumptions, copy the configuration and use `run --config PATH`.
Changing a window, delay or markout requires enough measured time on both sides.
A gap within a required window is an error. The results describe two examples,
not expected returns, price discovery or the behavior of future users.
