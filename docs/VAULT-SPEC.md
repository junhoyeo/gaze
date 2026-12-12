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

3.3 Gain-only event (E). S[scale] += floor(P * E / D). P, the scale and D do not change. Requires at least
one deposit on the side and D > 0: a side that holds only unowned dust takes no gains.

3.4 Reading a deposit (d, P_t, S_t, scale_t), with k = scale - scale_t:
- compounded = 0 if k > 8, else floor(floor(d * P / P_t) / 10^(9k)).
- gain = floor(d * G / P_t) where G = (S[scale_t] - S_t) plus, for j = 1 to 8, floor(S[scale_t + j] / 10^(9j)).
  A scale that does not exist yet reads 0. This covers every scale in which the deposit can still hold
  shares (the same 8-scale limit as the compounded value), so a deposit that still holds shares always
  earns its part of later sales and gain-only events. Each floor loses less than one unit of S, which
  costs the depositor less than d / P_t < 2^63 / 10^27 < 10^-8 collateral units.
- Cap the gain at the collateral the side still holds for depositors (a backstop that tests must show
  never binds).

3.5 Floor. While a side has at least one deposit, sales never take its last share: at most D - 1
shares are for sale. A side with no deposits offers nothing for sale. Withdrawals are never limited by
the floor (a withdrawal takes at most the depositor's own compounded deposit).

3.6 Touching a deposit. Deposit, withdrawal and claim all first settle the depositor: add the gain to the
depositor's pending collateral, set d to the compounded value, and take fresh snapshots (P, S[scale],
scale). Then apply the deposit or withdrawal to d. A deposit of zero d after this is removed.

3.7 Empty side. When the last deposit of a side is removed, reset P to 10^36, the scale to 0 and the S
values. D may still hold a few shares of rounding dust that nobody owns; they stay in D and are swept by
the treasury at finalization (6.4). Rounding dust is never given to the last depositor.

3.8 Rounding direction. Every division floors, so the sum of compounded deposits never exceeds D and
the sum of gains never exceeds the collateral received. Remainders stay in the side, owned by nobody.

## 4. Bounds (why these numbers are safe here)

Shares are minted one to one against int64 coin amounts, so D < 2^63 and every Q and E < 2^63.
P <= 10^36 < 2^120. P * (D - Q) < 2^183, and the rescaling loop keeps num / D < 10^27 before each
multiplication, so num stays below 2^183 as well. d * P / P_t and d * G / P_t go through MulDiv.
S per scale grows by at most P * E / D per event; with E < 2^63 that is below 2^183 per event.

## 5. Decisions D1 to D6 (owner-approved)

D1. Each side uses the method above. The old pro-rata units, closed baskets, sold-out detection and the
2^128 index are removed. A user's "units" on a side are now their compounded deposit, in shares.

D2. Rebalancing merges pairs. RebalanceBootstrapVault no longer swaps through the AMM. It takes
merged = min(YES for sale, NO for sale) (respecting the floor in 3.5), burns the pairs through
pamm.Merge for `merged` collateral, and records a sale on both sides: Q = merged on each side,
E_yes = floor(merged * p / 10000) with p the clamped TWAP YES price in basis points, and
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
deposit and D > 0. When both sides take part, the budget is split by the value of each side's inventory, as
the source router does: with p the clamped TWAP YES price in basis points and D_yes, D_no the side totals
before the settlement merge of 6.3 (the current totals when no merge happens), the YES side gets
floor(amount * D_yes * p / (D_yes * p + D_no * (10000 - p))) and the NO side the rest. When one side takes
part, it gets all. When neither does, the budget stays for the treasury. The earlier port split by p alone,
which gave a side holding almost no shares a full price-weighted part of the budget.

## 6. Call sites in r/gauge/router (current names)

6.1 Vault fills (sellToVault / quoteVaultBuy): the quantity available is D - 1 per 3.5; a fill is a sale (Q =
shares sold, E = collateral paid for them).
6.2 mergeByMint takes shares from the opposite side of the vault: that is a sale on that side with the
collateral it is paid as E.
6.3 SettleRebalanceBudget: before resolution, merge pairs as in D2 (a sale on both sides), then distribute the
budget as in D6.
6.4 FinalizeMarket / RedeemVaultWinningShares: as in D4.
6.5 Views (VaultState, PositionOf, GetUserFullPosition, PreviewVaultWithdrawal, quotes): keep the names and
signatures; report compounded deposits and per-side D. PreviewVaultWithdrawal returns the side's own token
amount and 0 for the other token.
6.6 Withdraw (WithdrawFromVault and the Multicall withdraw op): unchanged checks (deadline, cooldown, zero
amount), settle per 3.6, pay at most the compounded deposit in the side's token, update D.
6.7 ClaimProceeds: settle both sides per 3.6 and pay pending collateral, as today.

## 7. Tests the implementation must add (r/gauge/router)

1. Property checks after every operation in a randomized sequence of deposits, withdrawals, fills, merges,
   rebalances and budget settlements on both sides: sum of compounded deposits <= D per side; sum of gains plus
   pending <= collateral received minus collateral paid out; P in [10^27, 10^36] after every sale; the gain cap
   never binds.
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
Keep or adapt all existing tests. Delete only tests whose premise no longer exists (closed baskets, units minted at
a price), and list them in the commit message.

## 8. Credit and process

The file header of the new vault code says: the product-sum method follows "Scalable Reward Distribution with
Compounding Stakes" (Liquity, 2020) and Liquity v1 (MIT); the parameters 10^36, 10^9 rescaling and the one-share
floor are our design choices, also used by Liquity v2; this code was written from this specification without
reference to the Liquity v2 source. The process is recorded in docs/CLEAN-ROOM.md.
