# Vault storage lifecycle

This note lists what the router stores for a vault market, when each record
goes away, and how many records a growing history keeps. It covers the
removal of a collected position (VAULT-SPEC D8) and reports counts measured
with `tools/storage_counts.sh`. The storage tables count records or occupied
slots, not bytes. The separate balance table compares collateral and shares.

## 1. Records and their lifetime

| Record | Created | Removed | Bound |
| --- | --- | --- | --- |
| `markets`, `feeIds`, `vaults`, `checkpoints` of a market | `BootstrapMarket` in `r/gauge/router` | never; the views of a closed market read them | one each per market; at most four checkpoints (`recordCheckpoint`), none written after the close |
| position of a provider in a market | first deposit (`depositHeld` through `getPosition`) | the owner's withdrawal or claim that leaves it collected (`removeCollected`) | one per provider and market until the owner collects both sides |
| scale records `sums` and `times` of a side | each rescale in `vaultSide.sale` | all but one each in `vaultSide.reset`, when the side's last deposit leaves (`vaultSide.finish`) | one per scale since the side last emptied; at most three per sale |
| AMM pool with its vault window and volatility history | when the market opens its pool (`getOrCreatePool` in `r/gauge/amm`) | never; the locked minimum liquidity keeps it, and closed markets read its close accumulator | fixed size: `WindowSlots` (13) window slots in `p/gauge/amm` and `SnapshotCount` (10) snapshot slots in `p/gauge/feehook` |
| share balances, supplies, allowances, operators | `Ledger` writes in `p/gauge/ledger` | at zero (`setBalance`, `setSupply`, `setAllowance`, `SetOperator`) | nonzero holdings only |
| issuer record of a share id | first mint of the id (`Mint` in `r/gauge/shares`) | never; it enforces the issuer rule | YES, NO and one LP id per pool (one pool per market in this measurement) |

## 2. Removal of a collected position

A position is collected when both of its stakes have no deposit, also none
below one whole share, no pending collateral, and no share-time whose part of
a pot is not realized yet (`sideStake.collected`). The owner's
`WithdrawFromVault` and `ClaimProceeds` check this as their last step, through
`removeCollected` at the end of `withdrawFor` and `ClaimProceeds`. A collected
position is removed and `VaultPositionClosed` is emitted with `marketId`,
`user`, `yesScore` and `noScore`: the final share-time of each side in 10^-36
share-seconds. The event pays nothing. It is the only record of those scores.

Nothing else removes a position: not its age, not `FinalizeMarket`, not another
account's call. No transaction scans providers or older markets for it, and
already deployed data needs no sweep.

What keeps a position:

- A deposit, also one that reads zero whole shares. `HasYesDeposit` and
  `HasNoDeposit` still report it, and its owner can withdraw it.
- Pending collateral, for example after a withdrawal without a claim.
- Share-time that a budget can still reward. While the market trades this is
  any share-time, also while the budget is zero, because a budget funded later
  rewards it. From the close until the owner's claim realizes it, an unrealized
  part of a pot counts even when it is zero, because the side counts that
  participant until then.

`HasUnrealizedReward(marketId, user)` reports that last case for one market
and owner. From the close on it reads true while either stake still has a
part of the pot to realize, also when the part is zero and also before any
transaction has frozen the budget. It reads false while the market trades,
for an account without a position and once both parts are realized, even if
pending collateral remains. A claim realizes both parts, and a withdrawal
realizes the part of its side. The flag is not a payment and ignores the
cooldown. `GetUserActivePositions` and the claimable amounts keep their
meaning, so after the close the list leaves out a provider that left before
the close with a zero part. For that provider the flag is the only sign that
a claim is still due, and that claim removes the position. The view reads one
position and writes nothing.

After the removal the router treats the account as one that never deposited
in the market:

- `ScoreOf`, `PositionOf`, `RewardOf` and the vault fields of
  `GetUserFullPosition` read zero; `HasYesDeposit`, `HasNoDeposit` and
  `HasUnrealizedReward` read false; `WithdrawCooldownRemaining` reads zero;
  `GetUserActivePositions` does not list the market.
- `PreviewVaultWithdrawal` and `WithdrawFromVault` abort with
  `STATE no vault position`, and `ClaimProceeds` aborts with
  `STATE nothing to claim`, as for an account without a position.

No marker of a removed record stays. Nothing can be owed to it: the removal
needs every right to be settled, and no deposit can recreate the record after
the close, when the router no longer takes deposits. The event keeps the final
scores. A position that is not collected reads exactly as before.

The removal changes no side total, counter or reserved amount: the deposit
and participant counts include only stakes with a deposit or an unrealized
part, and a collected stake holds no pending collateral. On gno.land the
storage deposit for the freed bytes goes to the sender of the removing message,
or to the chain's storage fee collector while `ugnot` is a restricted denom
(gno `docs/resources/storage-deposit.md`). This is a chain rule, not a vault
payout.

## 3. What stays by design

- Positions with a right stay until their owners act, with no deadline.
- A side that still holds a deposit keeps its scale records. Each remaining
  deposit needs at most nine scales, its snapshot scale and the eight after
  it. The side also needs its current scale. The others are obsolete but stay: removing them
  would need per-scale counts in the product-sum code and, for a deposit from
  the market's start, sparse storage of the indices. The side drops all but
  one record when its last deposit leaves.
- The records of a market, its pool and the issuer records of its share ids
  stay, so that the views of a closed market and the issuer rule keep working.
  The router keeps a share balance where ownerless dust remains on a losing
  side, which cannot be redeemed.

## 4. Measured counts

`tools/storage_counts.sh` copies the router package, from the working tree or
from a given revision, adds `tools/storage_counts_test.gno` and runs it with
`gno test`. The measurement is a set of Gno realm tests, not node
transactions. It is not part of the regular suite; a run takes one to two
minutes. It prints STORAGE lines with the counts below and MONEY lines with
the collateral each account received and the YES, NO and LP shares it holds at
the end of a test. Given two revisions it runs both and fails unless their
MONEY lines are identical.

The comparison runs the same test file on two revisions:

- Inputs: the same calls in the same order, with the same accounts, amounts,
  block times and market descriptions. Market ids follow from the creator and
  the fields, so both revisions open the same markets and pools.
- Revisions: `f08a8a4` before D8 and `5cc89f9` with D8. Both include the
  same wallet receiver checks and creator-scoped identifiers. The test file
  for both runs is the same working copy of `tools/storage_counts_test.gno`.
- Outputs: the STORAGE counts, and 42 MONEY lines for 14 accounts (the nine
  providers, the buyer, the treasury, the router, pamm and the AMM) at points A
  and B of the history run and at the end of the activity run. The MONEY lines
  are identical at both revisions. Among the counts only the positions differ.

We repeated the comparison on the merged wallet revision `495915a` and
its D8 integration `93eb425`. For each revision all 24 STORAGE rows and 42
MONEY rows matched the corresponding earlier run. The integration added a
six-account collection test, but did not change the router logic or the
measurement fixture relative to `5cc89f9`.

Each market of a run is seeded with 10,000,000 collateral and has nine
providers. The dormant provider keeps a YES deposit. The pending provider
withdraws its NO deposit after the close and does not claim. The unrealized
provider withdraws its NO deposit before the close and defers its claim until point B. The early
provider leaves before the close and claims after it, and the refiller and four
other providers collect everything after the close. Before each vault sale the
refiller refills the YES side with 9,000,000 shares, the vault sells all but
one share, and the refiller sells 1,000 NO shares through the pool. The
budget is 1,000,003.

The counts are taken at two points:

- A: after the close, a finalization right after the resolution, the six
  collecting exits (the early provider's claim, then the refiller and four
  other providers) and a second finalization. The pending provider has
  withdrawn without claiming, and the dormant and unrealized providers have
  not acted.
- B: after 400 days without activity, when the three providers that kept a
  right have collected it and each market has been finalized once more. Each
  of them must receive exactly the amount the position view showed, and the
  router must then hold no collateral.

The benchmark creates each position once, with a provider's first deposit in
a market, and never creates one again, so the positions removed with D8 are
the positions created minus the positions stored. An occupied pool snapshot
slot is a used slot of each pool's fixed ring of ten volatility snapshots
(`feehook.History`); the ring never grows, and the pool records at most one
snapshot per block, after a swap.

Closed markets accumulate (16 refill rounds per market):

| Point | Markets | Positions created | Stored at f08a8a4 (collected among them) | Stored with D8 | Removed with D8 | Scale records stored / needed | Checkpoints | Occupied pool snapshot slots | Issuer records | Router share balances | Pools |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| A | 1 | 9 | 9 (6) | 3 | 6 | 28 / 22 | 3 | 10 | 3 | 1 | +1 |
| A | 2 | 18 | 18 (12) | 6 | 12 | 56 / 44 | 6 | 20 | 6 | 2 | +2 |
| A | 4 | 36 | 36 (24) | 12 | 24 | 112 / 88 | 12 | 40 | 12 | 4 | +4 |
| A | 8 | 72 | 72 (48) | 24 | 48 | 224 / 176 | 24 | 80 | 24 | 8 | +8 |
| B | 8 | 72 | 72 (72) | 0 | 72 | 32 / 32 | 24 | 80 | 24 | 4 | +8 |

Activity within one market:

| Rounds | Point | Stored at f08a8a4 (collected among them) | Stored with D8 | Removed with D8 | Scale records stored / needed / below the oldest snapshot | Checkpoints | Occupied pool snapshot slots |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0 | A | 9 (6) | 3 | 6 | 4 / 4 / 0 | 3 | 0 |
| 0 | B | 9 (9) | 0 | 9 | 4 / 4 / 0 | 3 | 0 |
| 8 | A | 9 (6) | 3 | 6 | 16 / 16 / 0 | 3 | 8 |
| 8 | B | 9 (9) | 0 | 9 | 4 / 4 / 0 | 3 | 8 |
| 16 | A | 9 (6) | 3 | 6 | 28 / 22 / 0 | 3 | 10 |
| 16 | B | 9 (9) | 0 | 9 | 4 / 4 / 0 | 3 | 10 |
| 32 | A | 9 (6) | 3 | 6 | 52 / 22 / 0 | 3 | 10 |
| 32 | B | 9 (9) | 0 | 9 | 4 / 4 / 0 | 3 | 10 |

Scale records of one bare vault side. Each round refills the side with 2^62
shares and sells all but one share, which crosses about two scales. A dormant
stake of 1,000 shares joins before the first round or halfway, and the
refiller leaves at the end:

| Rounds | Dormant stake joins after round | Its snapshot scale | Records per index | Needed | Obsolete | Below the snapshot | Between windows | After the last exit |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | 0 | 0 | 3 | 3 | 0 | 0 | 0 | 1 |
| 2 | 0 | 0 | 5 | 5 | 0 | 0 | 0 | 1 |
| 2 | 1 | 2 | 5 | 3 | 2 | 2 | 0 | 1 |
| 4 | 0 | 0 | 9 | 9 | 0 | 0 | 0 | 1 |
| 4 | 2 | 4 | 9 | 5 | 4 | 4 | 0 | 1 |
| 8 | 0 | 0 | 17 | 10 | 7 | 0 | 7 | 1 |
| 8 | 4 | 8 | 17 | 9 | 8 | 8 | 0 | 1 |
| 16 | 0 | 0 | 34 | 10 | 24 | 0 | 24 | 1 |
| 16 | 8 | 16 | 34 | 10 | 24 | 16 | 8 | 1 |
| 32 | 0 | 0 | 67 | 10 | 57 | 0 | 57 | 1 |
| 32 | 16 | 33 | 67 | 10 | 57 | 33 | 24 | 1 |

Reading the counts:

- With D8 a market keeps only the positions that still hold a right: three of
  nine at point A. At f08a8a4 every position stayed, including the six that
  were collected. At point B all 72 positions are removed with D8; at f08a8a4
  all 72 stay.
- Only the position counts differ between the two revisions. Scale records,
  checkpoints, occupied snapshot slots, issuer records, router balances and
  pools are identical.
- Scale records grow with depletion while a deposit remains: 12 scales in 16
  rounds and 24 in 32 rounds here, and about two per round for 2^62-share
  refills. Records needed by remaining deposits stay at ten or fewer per
  index. When the dormant deposit dates from the start, its obsolete records
  lie between its window and the current scale, not below its snapshot.
- Checkpoints stay at most four per market, and each pool's snapshot ring
  keeps its ten slots: eight occupied after eight rounds, all ten after more,
  whatever the activity.

Money at point B of the history run, eight markets, identical at f08a8a4 and
with D8:

| Account | Collateral received | YES shares | NO shares | LP shares |
| --- | --- | --- | --- | --- |
| dormant | 30,360 | 0 | 8,000 | 0 |
| pending | 526,280 | 16,000 | 16,000 | 0 |
| unrealized | 710,488 | 24,000 | 24,000 | 0 |
| early | 947,312 | 32,000 | 32,000 | 0 |
| refiller | 582,082,928 | 0 | 1,151,872,128 | 0 |
| late1 | 303,640 | 0 | 80,000 | 0 |
| late2 | 303,640 | 0 | 80,000 | 0 |
| late3 | 2,631,432 | 80,000 | 80,000 | 0 |
| late4 | 2,631,432 | 80,000 | 80,000 | 0 |
| buyer | 0 | 1,152,167,992 | 0 | 79,992,000 |
| treasury | 172 | 0 | 0 | 0 |
| router | 0 | 4 | 0 | 0 |
| pamm | 1,232,336,380 | 0 | 0 | 0 |
| amm | 0 | 79,936,384 | 80,064,256 | 0 |

The router keeps one YES floor share in each of the four markets where YES
lost, and the treasury received 172 in total from the finalizations.

## 5. Verification

| Property | Where |
| --- | --- |
| A claim that leaves nothing removes the position, pays what the view showed, and changes no side total, counter or budget | `r/gauge/router/vaultclose_test.gno`, `TestCollectedPositionIsRemovedAtTheLastClaim` |
| The owner can direct shares and collateral to separate recipients after finalization. The claim, not the withdrawal, removes the last record | `TestCollectedPositionFlowWithSeparateAccounts` in `r/gauge/router/vaultcollect_test.gno` |
| A withdrawal that leaves nothing to claim removes the position itself | `TestWithdrawalRemovesAPositionWithNothingToClaim`; `TestRemovalLeavesPayoutsUnchanged` after an extra claim |
| Share-time from before any budget was funded keeps the position while the budget is zero | `TestPositionsWithRightsStay` (Erin) |
| A deposit below one whole share keeps the position after its owner's claim | `TestPositionsWithRightsStay` (Carol) |
| Pending collateral, unrealized share-time and a dormant deposit keep their positions through two finalizations, other providers' removals and 400 days, then pay exactly what was shown | `TestPositionsWithRightsStay`; the return phase of the measurement |
| A provider on both sides keeps its position until both sides are collected | `TestCollectedPositionIsRemovedAtTheLastClaim`, `TestRemovalLeavesPayoutsUnchanged` |
| Finalizing before or after collection, repeated finalization and extra claims change no payout and no treasury amount | `TestRemovalLeavesPayoutsUnchanged` |
| After removal every view reads the account as absent and the entry points abort | `readsAbsent` in `vaultclose_test.gno` |
| The event carries the final scores of both sides that `ScoreOf` showed, and nothing is paid; the market id and the creator of the `Created` event follow from the router's caller | `r/gauge/router/vaultclose_filetest.gno` |
| `HasUnrealizedReward` is false while trading and for an absent account; from the close on, before and after the freeze, it is true for a zero and for a positive unrealized part; a withdrawal of the side or a claim makes it false, also with pending collateral left or after removal; no read changes the vault | `TestUnrealizedRewardView`; `vaultclose_filetest.gno` |

We also checked the event on a final claim in a separate Gno filetest at
`93eb425`. One provider deposited 1,000 YES and 2,000 NO for 50 seconds
on the test clock. After the close and cooldown, the two withdrawals left
3,333 and 6,667 ugnot pending. Neither removed the position. The claim
paid 10,000 ugnot and emitted `ProceedsClaimed` followed by exactly one
`VaultPositionClosed`. Its market and owner matched the position. The final
scores were 50,000 and 100,000 share-seconds, each scaled by `10^36`, as
shown by `ScoreOf` before the claim. Both scores read zero afterwards.
Swapping the two expected scores failed the event comparison. This was a
one-time check, not a second event fixture in the committed suite.

## 6. Reproduce

```sh
export GNOROOT=$HOME/gnolang/gno PATH=$HOME/go/bin:$PATH
tools/storage_counts.sh            # the working tree
tools/storage_counts.sh 495915a 93eb425  # repeat the integrated comparison
tools/storage_counts.sh 495915a .        # before D8 against the working tree; fails if a MONEY line differs
gno test ./r/gauge/router -run 'TestCollectedPosition|TestWithdrawalRemoves|TestPositionsWithRights|TestRemovalLeaves|TestUnrealizedRewardView'
gno test ./r/gauge/router -run '^\.$/^r$/^gauge$/^router$/^vaultclose'   # the event filetest
```
