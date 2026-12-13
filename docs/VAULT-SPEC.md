# Gaze vault accounting: clean-room specification

Status: specification for the clean-room implementation, written 2026-12-12 by the orchestrating agent.
This document describes required behavior in our own words. It contains no code, identifiers or
line references from Liquity v2. The method comes from the paper "Scalable Reward Distribution with
Compounding Stakes" (Liquity, 2020, in this folder) and is also used by Liquity v1, whose contract
file in this folder carries an MIT license header.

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
- A gain-only event: E collateral arrives with no shares leaving (budget distribution).
- F = 10^36. A deposit's d is recorded in fine units, 1/F of a share, so settling a deposit never cuts it
  to whole shares. Shares move only in whole units.
- U: the ownerless inventory of the side, in fine units. It counts shares in D that no deposit owns: the
  fraction of a share that a removed deposit leaves behind, and every share left when the side resets.
  The side keeps U as a lower bound of the true ownerless inventory (3.8).
- owned = D * F - U, the inventory that deposits own, in fine units.

## 2. The method (from the paper)

A sale takes the same fraction Q/D from every deposit, so each deposit is multiplied by (D - Q)/D
and earns E * d/D. Instead of updating every depositor, keep one running product P of the factors
(D - Q)/D and one running sum S of P * E / D. A depositor stores d, the value of P when d was set
(P_t), and the value of S at that time (S_t). Then, with exact arithmetic:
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

3.3 Gain-only event (E). S[scale] += floor(P * E * F / owned). P, the scale, D and U do not change. Requires at
least one deposit on the side and owned >= 10^18 fine units (10^-18 share): a side that owns less takes no
part. Ownerless inventory takes no part: the whole E goes to the
deposits in proportion to their compounded values, up to rounding. A side that holds only unowned dust
takes no gains.

3.4 Reading a deposit (d in fine units, P_t, S_t, scale_t), with k = scale - scale_t:
- compounded = 0 if k > 8, else floor(floor(d * P / P_t) / 10^(9k)), in fine units. The deposit's whole
  shares are floor(compounded / F).
- gain = floor(d * G / (P_t * F)) where G = (S[scale_t] - S_t) plus, for j = 1 to 8, floor(S[scale_t + j] / 10^(9j)).
  A scale that does not exist yet reads 0. This covers every scale in which the deposit can still hold
  shares (the same 8-scale limit as the compounded value), so a deposit that still holds shares always
  earns its part of later sales and gain-only events. Each floor loses less than one unit of S, which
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
A deposit whose d is 0 after settling is removed.
A claim does not settle. It pays pending + (gain - claimed), sets pending to 0 and claimed to gain, and
leaves d, the snapshots and the side's state (D, P, the scale, S and U) unchanged. A claim never removes a
deposit.
Claim timing: because a claim changes nothing but the collateral already earned, claiming at any moment
leaves every later payout of every depositor, and of the treasury, exactly as it would have been. The sum of
a depositor's claims equals the gain it would have claimed once at the end.
3.7 Empty side. When the last deposit of a side is removed, reset P to 10^36, the scale to 0 and the S
values, and set U to D * F: every share left is rounding dust that nobody owns. These shares stay in D and
are swept by the treasury at finalization (6.4). Rounding dust is never given to the last depositor.
When FinalizeMarket or RedeemVaultWinningShares clears a side's D, U is set to 0 as well, so U never
exceeds D * F.

3.8 Rounding direction. Every division floors, so the sum of compounded deposits never exceeds D and
the sum of gains never exceeds the collateral received. Remainders stay in the side, owned by nobody.
A sale also sets U = floor(U * (D - Q) / D) with the D before the sale. U is rounded down at every sale and
grows only by the exact fractions that removed deposits leave behind, while settling rounds deposits
down. So U never exceeds the inventory that truly has no owner, and owned is at least the sum of the
deposits' compounded values. A gain-only event therefore never pays out more than E.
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
  owned - V < n + n_old + s * 10^-27 * D_max * F fine units.
Shares are minted one to one against ugnot, so D_max is at most the ugnot supply, about 10^15, and each sale
adds less than 10^-12 share to the difference.
A gain-only event of E pays the deposits less than E, by three separate amounts. The rest stays in the side
for the treasury at finalization:
1. dilution: E * (owned - V) / owned. For a side whose deposits own at least one share, this is at most
   (n + n_old) * 10^-36 + s * 10^-27 * D_max of E, so at most (n + n_old) * 10^-36 + s * 10^-12 of E when
   D_max <= 10^15;
2. the floor of the S increment: less than V / (P * F) <= D / P < 10^-8 collateral units in total;
3. whole-unit payouts: a deposit's gain is rounded down to whole collateral units when it is read, and the
   floor applies to the gain accumulated since the deposit's snapshot (3.4, 3.6). So a deposit loses less than
   one collateral unit per snapshot over its whole life, not per event and not per claim. The floors of S on
   later scales in 3.4 add less than 10^-7 collateral units per deposit and snapshot.

## 4. Bounds (why these numbers are safe here)

Shares are minted one to one against int64 coin amounts, so D < 2^63 and every Q and E < 2^63.
P <= 10^36 < 2^120. P * (D - Q) < 2^183, and the rescaling loop keeps num / D < 10^27 before each
multiplication, so num stays below 2^183 as well. d * P / P_t and d * G / P_t go through MulDiv.
S per scale grows by at most P * E / D per sale; with E < 2^63 that is below 2^183 per sale.
Deposits in fine units stay below 2^63 * 10^36 < 2^183, and so does U. d * P / P_t, d * G / (P_t * F) (with
P_t * F <= 10^72 < 2^240), U * (D - Q) / D, P * E * F / owned and the D6 split go through MulDiv. A sale adds at
most P * E / D <= P < 2^120 to S, because E <= Q < D (no share sells for more than one unit of collateral). A
gain-only event adds at most P * E * F / 10^18 < 2^243, because owned >= 10^18 (3.3). FundBudget is allowed only
while the market trades (6.3), and settlement distributes the whole budget at once, so each side has at most
one gain-only event with E > 0. S therefore stays below 2^243 + (number of sales) * 2^120, far below 2^256.

## 5. Decisions D1 to D6 (owner-approved)

D1. Each side uses the method above. The old pro-rata units, closed baskets, sold-out detection and the
2^128 index are removed. A user's "units" on a side are now their compounded deposit, in shares.

D2. Rebalancing merges pairs. RebalanceBootstrapVault no longer swaps through the AMM. It takes
merged = min(YES for sale, NO for sale) (respecting the floor in 3.5), burns the pairs through
pamm.Merge for `merged` collateral, and records a sale on both sides: Q = merged on each side,
E_yes = floor(merged * p / 10000) with p the YES price of D7 in basis points, and
E_no = merged - E_yes. Keep the function signature; document what the two return values now mean.

D3. Floor: as in 3.5, one share per side with deposits.

D4. Dust: no new path. FinalizeMarket and RedeemVaultWinningShares run only when neither side has a
deposit, and then sweep what the router still holds for the market (winning shares and budget) to the
treasury, as today. FinalizeMarket also sends each side's collateral remainder to the treasury: the
collateral the side received and never moved to a depositor's pending collateral. With no deposits left,
that remainder is rounding dust that nobody owns. Pending collateral is never swept; its owners can still
claim it after finalization.

D5. Deposits for someone else. A deposit credited to a receiver other than the paying caller (DepositToVault
with a receiver, MintAndVault, ProvideLiquidity, the mint fallback of Buy, Multicall) is allowed only if the
receiver has no position in the market's vault: no deposit on either side and no pending collateral on
either side. It then starts the receiver's withdrawal cooldown (LastDeposit) as a first deposit does. If the
receiver has a position, the call aborts with a clear error. Pending collateral counts because ClaimProceeds
waits for the same cooldown: otherwise a third party could delay a claim by depositing for its owner. A
deposit by the receiver itself keeps today's cooldown behavior.

D6. Budget distribution at settlement is a gain-only event (3.3). A side takes part if it has at least one
deposit and owned >= 10^18 fine units after the settlement merge of 6.3, because the gain-only event runs on
those values. When both sides take part, the budget is split by the value of each side's owned
inventory, as the source router splits by inventory value: with p the YES price of D7 in basis
points and owned_yes, owned_no measured before the settlement merge of 6.3 (the current values when no
merge happens), the YES side gets floor(amount * owned_yes * p / (owned_yes * p + owned_no * (10000 - p)))
and the NO side the rest. When one side takes part, it gets all. When neither does, the budget stays for
the treasury. Ownerless inventory counts neither in the split nor within a side. The earlier port split by p
alone, which gave a side holding almost no shares a full price-weighted part of the budget.

D7. The price p. Every use of p reads it from the AMM pool's price accumulator over a time window, never from the
pool's reserves at the moment of the call. That covers the vault fill price of 6.1, mergeByMint in 6.2, the D2
rebalance, the pre-resolution settlement merge of 6.3 and the D6 budget split. A caller can move the reserves inside
one transaction and restore them afterwards, so any price read from the reserves at call time is a price the caller
chose. A window of at least W seconds forces a distortion to last that long against arbitrage and pool fees.
- W = 1,800 seconds (MinTwapInterval). A window [t_a, t_b] qualifies when W <= t_b - t_a <= 2W and t_a is a recorded
  checkpoint. Then p = (C(t_b) - C(t_a)) / (t_b - t_a), converted to basis points and clamped to [1, 9999]. C is the
  pool's accumulator of the YES probability. Each pool update adds the YES probability in effect since the previous
  update, a value in [0, 1] recorded with 10^18 precision, times the elapsed seconds. The pool's accumulator advances
  only with chain time. Because the probability is bounded, a distortion that lasts d seconds moves p by at most
  d / (t_b - t_a). An accumulator of the reserve ratio is not bounded, so one large swap held for a single block
  could dominate its average.
- Vault fills sell a side at the higher of that side's p and that side's block-open probability, plus the spread. The
  block-open probability is the pool's probability before the first update of the current block, so it is the
  price at the end of the previous block. A caller cannot change it within its own transaction: moving it means
  holding a distortion across a block boundary. A floor at the spot of the moment would let a
  caller push the spot back to p before buying, and would let a depositor raise the price for the buyers who follow
  it. mergeByMint, which buys from the vault's providers with budget collateral, uses the same higher price.
- Before the close, RebalanceBootstrapVault aborts unless p and the block-open YES probability differ by at most
  200 basis points. After a real move, p lags for up to 2W, and a rebalance at the lagging p would move collateral
  between the two sides for free, so the rebalance waits until p catches up. The settlement merge and the D6 split use
  p alone, from the window that ends at the close.
- The pool keeps its times as full 64-bit seconds, so the accumulator and its value at the close stay correct
  without a 32-bit wrap.
- Limits of D7, measured by the independent review in a 1M pool with 300k in the vault; docs/DESIGN.md lists them
  under "Known limits":
  - in the block of a real move, the block-open price and p are both still the old price, so a fill or a rebalance
    right after the move can use them at no cost;
  - a distortion held across one block costs little in a quiet market, but much more against an active arbitrageur;
  - the settlement merge uses the window price, which lags a move just before the close;
  - the 200 basis point tolerance lets a rebalance move up to 2% of value;
  - a thin pool can be held at a distorted price for a whole window if nobody arbitrages it.
  A trailing high and low over the window would narrow the first three, at the cost of fewer and dearer vault sales.
  That choice is left to the owner.
- Checkpoints. The router records (time, accumulator) for a market at bootstrap and on later router calls that touch
  the market, at most once per block. It keeps enough recent checkpoints that a qualifying window exists whenever the
  market had a checkpoint at least every W seconds. UpdateTwap is permissionless and adds a checkpoint. A checkpoint
  never stores or caches a price.
- Before the close, t_b is the current time. If no window qualifies, which is the case in the first W seconds after
  bootstrap and after a gap longer than W without a checkpoint, then:
  - vault fills are refused, and the buy falls through to the AMM and the mint path;
  - mergeByMint is refused;
  - RebalanceBootstrapVault aborts.
- At settlement (the pre-resolution merge of 6.3 and the D6 split), t_b is the market's close time. The pool records
  no trades after the close, so C(close) extends the pool's last accumulator at its last price. If no checkpoint
  lies in [close - 2W, close - W], the settlement merge is skipped and the D6 split uses p = 5000. That fallback
  involves no price, so nobody can steer it.

## 6. Call sites in r/gauge/router (current names)

6.1 Vault fills (sellToVault / quoteVaultBuy): the quantity available is D - 1 per 3.5; a fill is a sale (Q =
shares sold, E = collateral paid for them).
6.2 mergeByMint takes shares from the opposite side of the vault: that is a sale on that side with the
collateral it is paid as E.
6.3 SettleRebalanceBudget: before resolution, merge pairs as in D2 (a sale on both sides), then distribute the
budget as in D6. FundBudget is allowed only while the market trades, so the budget cannot grow after trading
stops, and settlement distributes it once.
6.4 FinalizeMarket / RedeemVaultWinningShares: as in D4.
6.5 Views (VaultState, PositionOf, GetUserFullPosition, PreviewVaultWithdrawal, quotes): keep the names and
signatures; report whole-share compounded deposits and per-side D. PreviewVaultWithdrawal returns the side's
own token amount and 0 for the other token. HasYesDeposit(marketId, user) and HasNoDeposit(marketId, user)
report whether a deposit is recorded on that side, including one whose whole shares read 0. Such a deposit
keeps FinalizeMarket waiting until its owner withdraws it.
6.6 Withdraw (WithdrawFromVault and the Multicall withdraw op): unchanged checks (deadline, cooldown, zero
amount), settle per 3.6, pay at most the deposit's whole shares in the side's token, update D. A withdrawal
that pays every whole share removes the deposit (3.6).
6.7 ClaimProceeds: claim on both sides per 3.6. It does not settle, and the deposits stay as they are. Views
report a depositor's unclaimed collateral as pending + (gain - claimed).

## 7. Tests the implementation must add (r/gauge/router)

1. Property checks after every operation in a randomized sequence of deposits, withdrawals, fills, merges,
   rebalances and budget settlements on both sides: sum of compounded deposits <= owned <= D * F per side; sum of
   gains plus pending <= collateral received minus collateral paid out; P in [10^27, 10^36] after every sale; the
   gain cap never binds.
2. Exit order: two equal depositors through a sequence with several sales, exiting in both orders, get payouts
   (shares and collateral) within one base unit per sale of each other.
3. Dust refills: 30 rounds of "sell all but one share, refill 1,000,000": no overflow, no revert, deposits keep
   working, P > 0.
4. Turnover: 40 rounds of "sell half, refill half": the full D - 1 stays for sale every round.
5. Large pool: D close to 2^62, a sale of D - 1 shares does not revert, and the remaining depositor can withdraw.
6. D5: a third party cannot deposit for a receiver that holds a deposit or pending collateral on either side; a
   deposit for a fresh receiver starts its cooldown; a receiver's own deposit behaves as before.
7. Resolution, both outcomes: every depositor can exit after resolution; FinalizeMarket waits while deposits exist
   and sweeps only after the last exit; the router ends with no shares owed to depositors.
8. Rebalance: a merge-only rebalance splits collateral by the TWAP price and conserves shares and collateral.
9. D4: after the last exit, FinalizeMarket sends the collateral remainder of both sides to the treasury, and a
   depositor who exited without claiming can still claim the full pending collateral after finalization.
10. Scale range (core unit test): a deposit three scales old that still holds shares (reachable with D near 2^62)
    receives its part of a later gain-only event, within one base unit of the exact value.
11. Budget split (D6): with deposits on both sides, each side's part follows D * price, measured before the
    settlement merge; a side with a small inventory gets a correspondingly small part.
12. A gain-only event on a side with no deposits aborts in the core, and settlement never sends budget to such a side.
13. Claim timing: run the same deposits, fills, merges and budget settlements twice, once with extra ClaimProceeds
    calls at several points before and after settlement and once without. Each provider's lifetime payout (shares
    and collateral) and the treasury's sweep are exactly equal in both runs. Include a case where the settlement
    merge leaves a side at its one-share floor before the budget arrives, with deposits that hold fractions of that
    share, and a case with little owned inventory and a large budget.
14. Ownerless inventory: after a full withdrawal leaves a fraction of a share behind, a later gain-only event pays the
    remaining deposits all of E, up to rounding. After a reset, U equals D * F.
15. HasYesDeposit and HasNoDeposit report a deposit whose whole shares read 0, and FinalizeMarket waits for it.
16. The randomized sequence of item 1 also inserts claims at random points in a copy of the sequence. Every operation
    of the original stays executable in the copy, and every provider's lifetime payout and the treasury's sweep are
    exactly equal.
17. After FinalizeMarket or RedeemVaultWinningShares clears a side, U is 0, and a later budget settlement on that
    market does not abort.
18. Little owned inventory: with ownerless inventory outweighing the deposits by about 10^9 to 1, and thousands of
    sales and settles since the reset, a gain-only event pays the deposits all of E except the three 3.8 amounts,
    each within its bound.
    A side that owns less than 10^-18 share takes no part, and its part of the budget goes to the other side, or
    stays for the treasury.
19. FundBudget after trading stops aborts, and a second SettleRebalanceBudget distributes nothing.
20. Price (D7): a caller who swaps the pool far from its price, then calls a vault fill, RebalanceBootstrapVault or a
    settlement that needs p in the same transaction, then swaps back, moves p by at most the window average of that
    swap's duration (zero when it lasts no time). The fill price, the rebalance split and the budget split equal those
    of the same sequence without the swaps.
21. In the first W seconds after bootstrap, vault fills are refused (buys still succeed through the AMM and the mint
    path), mergeByMint is refused, and RebalanceBootstrapVault aborts. After a checkpoint and W seconds they work.
22. At settlement the window ends at the close: trades and checkpoints after the close do not change p. With no
    checkpoint in [close - 2W, close - W], the settlement merge is skipped and the budget splits at p = 5000.
23. A checkpoint stores no price: calling UpdateTwap right after a swap that moves the pool changes no later p
    beyond what the accumulator itself recorded for the swap's duration.
24. Bounded accumulator (D7): a swap that moves the pool to an extreme ratio and is held for one block moves p by at most
    one block's share of the window, whatever the swap's size.
25. Fill price (D7): after a real price move, a vault fill sells at the spot probability, not at the lagging window
    price. A caller who lowers the spot just before a fill pays at least p. mergeByMint pays the providers the same
    higher price.
26. Block-open floor (D7): after a real move in an earlier block, a caller who pushes the spot back to p within its
    transaction still buys at the block-open price. A depositor who raises the spot within a block does not raise the
    fill price for the buyers after it in that block.
27. Rebalance guard (D7): after a real move, RebalanceBootstrapVault aborts until p is within 200 basis points of the
    block-open probability, for a move of either side. It succeeds once the window catches up.
28. Wide times (D7): the accumulator and the close value stay correct for times beyond 2^32 seconds.
Keep or adapt all existing tests. Delete only tests whose premise no longer exists (closed baskets, units minted at
a price), and list them in the commit message.

## 8. Credit and process

The file header of the new vault code says: the product-sum method follows "Scalable Reward Distribution with
Compounding Stakes" (Liquity, 2020) and Liquity v1 (MIT); the parameters 10^36, 10^9 rescaling and the one-share
floor are our design choices, also used by Liquity v2; this code was written from this specification without
reference to the Liquity v2 source. The process is recorded in docs/CLEAN-ROOM.md.
