# Gaze vault accounting: clean-room specification

Status: proposed successor to the PR #13 rules. This branch is a proof of concept, not a deployment.
Original specification 2026-12-12; amended 2026-12-13. The product choices and constants
below are for evaluation. They have not been approved for production.
This document describes required behavior in our own words. It contains no code, identifiers or
line references from Liquity v2. The method comes from the paper "Scalable Reward Distribution with
Compounding Stakes" (Liquity, 2020) and is also used by Liquity v1, whose contract file carries an MIT license header.

## 1. What the vault is

Each bootstrapped market has a vault with two independent sides, YES and NO. A side is a pool of
one token: the YES side holds only YES shares, the NO side only NO shares. Liquidity providers
deposit shares of one side. The vault sells a side's shares to buyers (vault fills) and receives
collateral (ugnot) for them. Every depositor of that side then holds proportionally fewer shares
and has earned a proportional part of the collateral.

Notation for one side:
- D: the exact number of shares the side holds (an integer, always equal to what the router holds
  for that side's book).
- A deposit: an amount d recorded for a depositor together with snapshots taken when d was last set.
- A sale: Q shares leave the side and E units of collateral arrive for it, 0 < Q < D.
- Incentives: a separate, fully funded collateral budget. It never buys or merges depositor shares.
- F = 10^36. A deposit's d is recorded in fine units, 1/F of a share, so settling a deposit never cuts it
  to whole shares. Shares move only in whole units.
- U: the ownerless inventory of the side, in fine units. It counts shares in D that no deposit owns: the
  fraction of a share that a removed deposit leaves behind, and every share left when the side resets.
  The side keeps U as a lower bound of the true ownerless inventory (3.8).
- owned = D * F - U, the inventory that deposits own, in fine units.

## 2. The method (from the paper)

A sale takes the same fraction Q/D from every deposit, so each deposit is multiplied by (D - Q)/D
and earns E times its fraction of the pool. Instead of updating every depositor, keep one running product P of the factors
(D - Q)/D and one running sum S of P * E / D. A depositor stores d, the value of P when d was set
(P_t), and the value of S at that time (S_t). Then, with exact arithmetic and d expressed in whole-share equivalents here:
- current deposit = d * P / P_t
- collateral earned since the snapshot = d * (S - S_t) / P_t
A deposit change or a withdrawal first settles both values, then stores the new d with new snapshots.

## 3. Integer rules (our choices)

All values are uint256 (gno.land/p/onbloc/uint256/v0). Use math.MulDiv (512-bit intermediate,
floor) wherever a product can exceed 256 bits.

3.1 Precision and scales. P starts at 10^36. A side also has a scale counter (starts at 0) and keeps
S per scale (S[scale], starting at 0 for a new scale). Whenever a sale would make P smaller than
10^27, the vault multiplies P by 10^9 and increments the scale, repeating until P >= 10^27. The
multiplication must be applied to the untruncated product before the division (compute
num = P * (D - Q); while num / D < 10^27: num = num * 10^9, scale++; then P = num / D). Only
after this loop check that P > 0 (abort otherwise; with the floor in 3.5 and D < 2^63 it cannot fail:
num / D >= 10^27 * 1 / 2^63 > 0 before rescaling, and rescaling only raises it).

3.2 Sale (Q, E). In this order: S[scale] += floor(P * E / D) with the P and D before the sale; then
update P and the scale as in 3.1; then D -= Q. All divisions floor. Nothing is carried to the next sale
(no error-correction terms).

3.3 Before the side inventory or its ownership changes, account for elapsed share-time as specified
in D6. A sale updates U using the old total as in 3.8. Claims do not reset stake or time snapshots.

3.4 Reading a deposit (d in fine units, P_t, S_t, scale_t), with k = scale - scale_t:
- compounded = 0 if k > 8, else floor(floor(d * P / P_t) / 10^(9k)), in fine units. The deposit's whole
  shares are floor(compounded / F).
- gain = floor(d * G / (P_t * F)) where G = (S[scale_t] - S_t) plus, for j = 1 to 8, floor(S[scale_t + j] / 10^(9j)).
  A scale that does not exist yet reads 0. This covers every scale in which the deposit can still hold
  shares (the same 8-scale limit as the compounded value), so a deposit that still holds shares always
  earns its part of later sales. Each floor loses less than one unit of S, which
  costs the depositor less than d / (P_t * F) < 2^63 / 10^27 < 10^-8 collateral units.
- Cap the gain at the collateral the side still holds for depositors (a backstop that tests must show
  never binds).

3.5 Floor. While a side has at least one deposit, sales never take its last share: at most D - 1
shares are for sale. A side with no deposits offers nothing for sale. Withdrawals are never limited by
the floor (a withdrawal takes at most the depositor's own whole shares).

3.6 Settling and claiming. A deposit also records claimed: the collateral already paid out of the gain of
its current snapshot (0 when the snapshot is taken).
Deposits and withdrawals change d, so they first settle the depositor: add gain - claimed to the
depositor's pending collateral, set d to the compounded value in fine units, take fresh snapshots (P,
S[scale], scale) and set claimed to 0. Settling loses less than one fine unit, so it never cuts a deposit to
whole shares. Then:
- a deposit of q shares adds q * F to d;
- a withdrawal of w shares pays paid = min(w, floor(d / F)) shares and subtracts paid * F from d. A
  withdrawal that pays every whole share of the deposit (paid = floor(d / F)) removes the deposit, and
  the remaining fraction of a share is added to U.
Remove a deposit only if its final d after the requested change is zero. Preserve any score and pending
collateral even if the account no longer has principal on that side. The record may be retired only
under D8, after neither side has any remaining right.
For sale proceeds, a claim does not settle. It pays pending + (gain - claimed), sets pending to 0 and claimed to gain, and
leaves d, the snapshots and the side's state (D, P, the scale, S and U) unchanged. A claim never removes a
deposit. Processing a closed budget is independent of whether sale proceeds were claimed earlier.
Claim timing: because a claim changes nothing but the collateral already earned, claiming at any moment
leaves every later payout of every depositor, and of the treasury, unchanged in total. The sum of
a depositor's claims equals the gain it would have claimed once at the end.

3.7 Empty side. When the last deposit of a side is removed, reset P to 10^36, the scale to 0 and the S and T
indices to zero. Keep lifetime exposure, the scores earned by previous holders and all unpaid collateral.
Set U to D * F: the shares remaining in D have no owner. Only the D4 dust rule can redeem such shares
for the treasury after resolution, and only on the winning side. They do not become a new deposit.

3.8 Rounding direction. The P, S and stake divisions floor, so the sum of compounded deposits never exceeds D and
the sum of gains never exceeds the collateral received. Remainders stay in the side, owned by nobody.
A sale also sets U = floor(U * (D - Q) / D) with the D before the sale. U is rounded down at every sale and
grows only by the exact fractions that removed deposits leave behind, while settling rounds deposits
down. So U never exceeds the inventory that truly has no owner, and owned is at least the sum of the
deposits' compounded values. Budget rewards do not enter S.
Let V be the deposits' total value: the sum of their compounded values in fine units, computed exactly from
d, P and P_t before the floor of 3.4. owned >= V always, and owned - V has these sources:
- each settle (deposits and withdrawals only, never claims) rounds the deposit down by less than one fine
  unit, and that loss is not added to U, because U must stay a lower bound;
- each sale rounds U down by less than one fine unit;
- each sale rounds P down by less than one unit, which lowers the value of the deposits present at that sale
  by less than 10^-27 of it (P >= 10^27). That loss stays in owned after those deposits leave;
- a deposit more than 8 scales old reads 0 while it still holds less than one fine unit.
Later sales scale every earlier difference by (D - Q) / D; deposits and withdrawals leave it unchanged. With n
settles and sales and s sales since the side last reset, n_old deposits more than 8 scales old, and D_max the
most shares the side has held since the reset:
  owned - V <= n + n_old + s * 10^-27 * D_max * F fine units.

Whole collateral paid from sales is rounded down from the cumulative earnings per snapshot, not per claim.
Each of the at most eight floors in G costs less than 2^63 / 10^27 collateral units per stake per snapshot.
They add less than 10^-7 to the less-than-one-unit final floor. Do not infer that all price or reward
rounding has a one-unit bound. In particular O = D * F - U conservatively includes the gap above.

## 4. Arithmetic and resource bounds

Assume nonnegative chain times, each market's collateral, duration, supply and transfers below 2^63,
and normalized bps in [0,10000]. D * F, d and U fit in 183 bits, and P_t * F fits in 240. Use full-width
MulDiv where multiplication can exceed 256 bits. A vault sale pays at most Q <= D so S increases by at
most P. The bound for S is the actual sale count times 10^36; additions are checked, not wrapping.
No budget increases S. With non-overlapping elapsed intervals ending at close, the time index at a
scale is below 2^183 and the total owned share-time below 2^246. Compute the average fine-unit
inventory before multiplying by the closing weights; never form a uint256 product of the full time integral
and a bps weight. At the stated limits the largest average times a bps weight fits in 196 bits.
The numerator of a single score conversion can require 366 bits; for a reward it can require 309.
Use MulDiv for both. No state transition scans LP accounts,
replays blocks, or loops over a time gap. The price history has a fixed size. The original product-sum
history still has one entry per scale until reset.

## 5. Decisions for this proof branch

D1. Keep product-sum for sales and withdrawals. Quotes and transfers are in whole shares. The two
sides stay separate through resolution. No user can convert another user's shares into collateral by
calling maintenance or settlement.

D2. Remove RebalanceBootstrapVault and its pair-merge helper. Do not merge vault pairs at close,
even when a price is available. Remove the budget-funded mergeByMint sell path. An ordinary user's
sale can still use the book, the AMM and the user's own matching pairs. When there is no executable
route, do not consume a share or budget to manufacture a payout. Refuse before committing the sale.

D3. Sales continue to leave one share in the side as in 3.5. This is separate from the depth rule of D7.

D4. Finalization is an idempotent state transition, not an all-LPs-exited condition. Once the market
is resolved, first freeze the budget under D6, even if no one called settlement. Mark finalization
and expose it through a view. No active, fractional, abandoned or zero-whole-share position can block
this step. Claims and withdrawals still work after it, with no reduction of an owner's remaining rights.

- Both FinalizeMarket and RedeemVaultWinningShares may redeem at most floor(U/F) winning shares,
  never the entire router balance. Decrease D by the number actually burned and U by exactly that many
  times F, leaving O unchanged. A losing token cannot be redeemed. Do not discard its active claims or
  pretend it was burned. Never include other markets or unsolicited transfers in treasury amounts.
- Only FinalizeMarket settles unallocatable collateral to the treasury: any budget with no qualifying
  supply, demonstrable budget remainder after all rewards are accounted for, and sale collateral on
  sides whose deposit count has reached zero. Per-user pending and all unprocessed earned amounts
  stay reserved. Keep rewards separate from sale dust. Repeat calls can collect only newly available
  dust, for example after the final withdrawal. Emit the terminal transition once; payouts report actual
  amounts. Never iterate users, confiscate unclaimed value, or require a deadline for late claimants.

D5. Retain canonical receivers and the third-party position guard, including outstanding rewards.
Store the cooldown determined at deposit by the close then scheduled (six hours normally, 24 hours
inside the final 12 hours). Early close must not change it. A later deposit cannot shorten an existing
cooldown. One shared rule must govern the view, withdrawals and claims.

D6. Allocate the budget once, based on supplied inventory over the market's life rather than inventory
in the last block. This changes eligibility: providers retain historical earned time even after exit.
There is no optional caller-selected observation and no user-selected distribution time.

1. FundBudget accepts exact payment only during trading. Before any side changes, advance to
   min(chain time, actual close). Over duration dt, add O * dt to that side's lifetime total L and
   P * dt to T[current scale] using **pre-change** inventory and product. Empty time adds no L.
   Initialize the clock at bootstrap. Account for old intervals once, including a resolver's early close.
2. For an unchanged stake the additional score in fine-share-seconds is the floor of d times the
   time-index growth divided by P_t. Normalize T exactly as G in 3.4 (including the old snapshot
   scale and up to eight later ones). Save this score and refresh the time snapshot on deposit and
   withdrawal, never on a pre-close claim. Original scores and L survive a side reset, even when the
   product and time indices restart. A zero-duration addition earns zero. The sum of individual
   scores is at most L: before each change the current deposits sum to at most O, all intervals are
   nonnegative, and individual calculations round down. A later deposit cannot earn a past interval.
3. Freeze L on the first post-close settlement, withdrawal, claim, redemption or finalization, before
   changing a position. Read-only previews must not advance time or finalize. The lifetime YES
   probability p is the time average of the bounded pool accumulator from bootstrap to the **actual**
   close, clamped to [1,9999]. Use the bootstrap baseline, never the most recent window. If no continuous
   price series from bootstrap exists (including no seed at bootstrap), use a neutral 5000 bps explicitly.
   Do not extrapolate the last price beyond the close or allow an update after close to change p.
4. Let H be actual seconds since bootstrap to close. If H=0 no side qualifies. A side's average owned
   inventory A = floor(L/H) qualifies at >=10^18 fine units. When both qualify, the YES pot is
   floor(B * (A_yes * p) / (A_yes * p + A_no * (10000-p))); NO receives the remainder. A sole
   qualifying side gets B. If neither qualifies, B is unallocated and can go to the treasury at finalization.
5. Each owner may collect floor(pot * ownerScore / L) once per side through ClaimProceeds, including
   after full withdrawal. Crystallizing a reward into pending and paying it are distinct; neither permits
   double credit. A side may keep the undistributed remainder reserved until all its participants have
   accounted for their score, including zero payouts. Anyone still inactive has a protected claim, never
   a veto on finalization. The funding balance, earned incentives and sale collateral must reconcile
   separately. Repeat settlement distributes zero. Keep the legacy two-value result (allocated, zero
   pairs). Do not change past awards when users claim in a different order.

D7. The AMM remains a local price source, not an independent fair-price oracle. Keep the bounded
probability TWAP view for information. Vault execution must also respect all of these constraints:

- Record YES high, YES low and minimum two-sided reserve depth over the full preceding W=1,800
  chain seconds **including the current state**. Use 12 equal 150-second intervals plus the current
  partial interval in a ring of 13. A conservative interval can include less than 150 extra seconds.
  O(1) writes per update, O(13) reads at most. Never rotate in a loop over idle time. Track every
  AMM transition (including additions and removals); in its bucket include both before and after
  states. This covers transitions within one block or second, intervals straddling a boundary,
  and an idle price that spans a long gap. Include current reserves on read; exclude genuinely stale
  buckets. If a pool starts, restarts or changes its price orientation, require a fresh W of positive
  two-sided liquidity. An empty pool or incomplete history is not a price.
- Use upper-rounded YES bps high, and lower-rounded YES bps low so 10000-low bounds NO from above.
  The minimum depth is the least of either reserve throughout the covered period. A side is quoted
  or sold only when this depth covers its entire sellable inventory D-1 (1:1). Do not freeze user LP
  tokens: removing liquidity immediately reduces eligibility and adding it back cannot erase a low
  depth observation. No price or insufficient depth means zero vault depth and the normal AMM/mint
  routing remains available. It is not a reason to prevent a provider from withdrawing.
- A qualifying sale starts at the side's trailing high, plus its existing half spread, capped at par
  (10,000 bps). Round a whole-share invoice **up**, never below the stated rate; cap quantity by whole
  shares affordable and the side's available amount. Quote and execution use the same rule. Never
  borrow from another side or the budget. Use buyer min-output/slippage checks. A high print can make
  the vault less attractive for one window. No promise about a price outside this pool or future moves.
- No sale ever uses only spot, only the block open, or a sampled endpoint high. An LP's seed is not
  permanently locked. The rolling depth rule replaces a one-block depth check and a forced seed lock.
  Observe that the rule limits an individual inventory offering, not cumulative turnover after refills.

D8. Collecting a completed account. A position record is not the same thing as a deposit.
Only the owner's successful withdrawal or claim may remove the record, and only at the end of that
operation. Both sides must have no deposit, no pending collateral and no participation left to settle.
A whole-share balance of zero does not suffice: sub-share deposits and unrealized scores still have
rights. A position that can still benefit from a later budget payment must stay, even when the current
budget is zero. No age limit, market finalization or other user's operation permits deletion.

On removal, emit `VaultPositionClosed` with `marketId`, `user`, `yesScore` and `noScore`. These are the
final scores, not a new payout. Preserve all lifetime side totals, payment counters and reserved funds.
After removal, read and treat the account as absent, including zero from `ScoreOf`. Preserve the last
scores in the event rather than a second map. A view of an uncollected position must not change. A
transaction must neither scan providers nor load older markets to perform this cleanup. No retroactive
sweep of already deployed data is required.

For a single market and owner, expose a read-only `HasUnrealizedReward(marketId, user)` boolean.
It is true after trading ends if either side still has participation that has not been realized, even
when its share of the award is zero. Before close and for an absent or fully realized record it is
false. This flag identifies an accounting step, not a positive payment or an expired cooldown. It must
work before the first transaction freezes the budget. It does not change the meanings of active
positions or claimable amounts. Do not scan markets or accounts or write state to return it.

## 6. Public behavior and compatibility

- Preserve the meaning of BootstrapMarket, Buy, BuyWithSweep, Sell, quotes and positions. The wallet
  boundary accepts checked int64 amounts for sales, deposits and withdrawals. Quote and execution
  must agree on unchanged inputs. Market summary TWAP is informational. Depth must reflect whether the
  vault can serve the order. Preserve HasYesDeposit/HasNoDeposit for fractional positions.
- During trading, no funded incentive is earned as a payable amount yet. At and after the actual close,
  RewardOf, PositionOf and GetUserFullPosition preview a provider's reward even if the first transaction
  freezing the budget has not run. Use the same D6 split, denominator and stake score that a freeze at
  that instant would use. Do not advance clocks, write an award, change a position, emit an event or
  consume any entitlement on a read. IncentiveState and BudgetOf still show actual stored allocation,
  not a preview. A cooldown can postpone payment, not change the amount. After realization, never add
  a reward that is already included in pending. While no one else changes the position, the preview at
  close must equal the total collected later with or without an explicit settlement first.
- RebalanceBootstrapVault is deliberately removed. SettleRebalanceBudget remains available after close,
  never changes token inventory and always reports zero pairs. No budget-backed sale fallback remains.
- Use normal timing, deadline, exact payment and canonical-address rules. Pending rewards of an exited
  provider must be discoverable. Expose whether the market is finalized. Do not reuse initializers on
  existing state; these storage changes are for fresh deployments only.

## 7. Acceptance tests and proofs

- Keep the original product-sum checks for scale boundaries, floor, turnover, dust refills, near-2^62
  inventory, claim and exit order, budget exclusion of ownerless inventory and cross-market conservation.
  Update scenario expectations when the old transition no longer exists. Keep the independent integer
  model and compare lifetime entitlements with and without extra claims, including the treasury.
- Compare the fixed window implementation with a slower exact history over distinct and identical
  timestamps, long gaps, boundaries, outlier expiry, withdrawals, both sides, and after 2^32 seconds.
  A high must not be understated, a low overstated or minimum depth overstated for any covered state.
  Check the 1:1 boundary, rejection of thin inventory, upward costs and quote/execute agreement.
- The budget must cover early close, empty time, top-ups, partial and full exits, a last-instant deposit,
  scale crossings and resets, one and two participating sides, before/after claim and withdrawal order,
  and repeated settlement. Verify historical scores, owned-time totals, and conservation independently.
- With both outcomes, prove finalization completes with another owner inactive. Compare remaining
  withdrawals and collateral with an otherwise identical run that finalizes last. Repeated sweeps cannot
  change rights or send a second copy. Keep pending sale earnings separate from incentives and from dust.
- Measure position and price-history record counts at increasing market and activity counts. Compare
  fully collected accounts with dormant owners and providers who leave before the budget freezes. Prove
  that finalization, repeated calls, two simultaneous sides and fractional claims do not change payouts.
  Report retained records separately from reclaimed records, never infer a byte count from an entry count.
- Run the repository suite and the real local node check. Distinguish computed examples, model runs,
  Gno realm tests and actual node transactions in the report. Passing the tests is not a general guarantee
  about market behavior or a proof of every implementation state.

## 8. Credit and process

The file header of the new vault code says: the product-sum method follows "Scalable Reward Distribution with
Compounding Stakes" (Liquity, 2020) and Liquity v1 (MIT); the parameters 10^36, 10^9 rescaling and the one-share
floor are our design choices, also used by Liquity v2; this code was written from this specification without
reference to the Liquity v2 source. The process is recorded in docs/CLEAN-ROOM.md.
