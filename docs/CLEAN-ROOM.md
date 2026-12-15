# Clean-room record: vault accounting

This file records how the product-sum vault accounting in `r/gaze/router` was written, and who saw
which sources. It is a process record, not a legal opinion. Get a legal review before any production
deployment.

## Why

The vault adopts the product-sum method for depositors whose stake is consumed by sales. Liquity uses
the same method in its Stability Pool, so there were three sources to consider:

| Source | License | Use here |
| --- | --- | --- |
| "Scalable Reward Distribution with Compounding Stakes" (Liquity, 2020) | paper | the method |
| Liquity v1 `StabilityPool.sol` at bf638ec | MIT header in the file | reference |
| Liquity v2 `StabilityPool.sol` | Business Source License 1.1 (Liquity AG; changes to GPL-2.0-or-later on 2027-09-01) | not used |

This repository is AGPL-3.0-or-later. A port or translation of Liquity v2 code would be a derivative
work under BUSL-1.1, so it cannot enter this repository, and the code here is written without it.

## Who saw what

- **Specification author** (the orchestrating agent). It read Liquity v2's `StabilityPool.sol` at
  d262669 on 2026-12-11 to study and test the design. On 2026-12-12 it wrote
  `docs/VAULT-SPEC.md` in its own words (d406c5f). The changes through PR #13 were:
  - 113b516: the step 2 implementer reported that `ClaimProceeds` shares the withdrawal cooldown,
    and the author found that `FinalizeMarket` left collateral dust without an owner.
  - 77ca6a2: after the independent review of the core, and after comparing the budget split
    with the source router, z-fi/pm `PMHookRouter.sol` (MIT).
  - 171d7eb: the owner's review showed that claim timing changed payouts. Deposits are kept in
    fine units, the ownerless inventory U is tracked, and budgets are divided by owned inventory.
  - 4553d2a: the reviewer's model showed that claims still changed payouts, so claims no longer
    settle deposits, and U is cleared with D.
  - 2563cab: the reviewer found gaps in the stated bounds. Fine units became 10^-36 share, a side
    needs 10^-18 owned share to take part in a budget, and `FundBudget` works only while trading.
  - a143df8: the reviewer's measurements corrected the budget shortfall bound in 3.8.
  - f2083c9: a wording fix to that bound that the third reviewer asked for.
  - fc8a336: a later review showed that the router priced the vault from the pool's spot price. D7 now
    defines the price as an accumulator window that starts at a recorded checkpoint.
  - b194f0e: the review of that change showed that an accumulator of the reserve ratio lets one block dominate the
    average and that the window lags real moves. The accumulator now adds the bounded YES probability, and vault fills
    sell at the higher of the window price and the spot.
  - 9032b2e: the next review showed that a caller could push the spot back to the window price before buying, and
    that the rebalance ran at a lagging price after a real move. Fills now floor at the block-open price, and the
    rebalance waits until the window price is near it.
  - 021bc7d: document the measured limits of the block-open price.

  The spec has no Liquity v2 code, identifiers or line references. The author wrote no vault code
  and resolved no conflicts inside vault code. It ran the gates and checked every commit.
- **Owner review** (2026-12-12). The owner reviewed PR #1 and reproduced the claim timing issue.
  The owner wrote no code; the spec author amended the spec in response.
- **Research agents** (2026-12-11). They read Liquity v2 code and history to check the design.
  - One built a line-by-line Python port of v2 for fuzz testing. That port was a test oracle only and
    is kept outside every repository.
  - None of them wrote vault code.
- **Discarded attempt** (2026-12-11 to 12). An earlier implementation agent was given the v2 source
  and the Python port. Its work was never committed. It was deleted unused when this process
  started.
- **Implementers.** Each was a new agent session with no earlier context. Its only inputs were:
  - `docs/VAULT-SPEC.md`
  - the 2020 paper (PDF and TeX)
  - Liquity v1 `StabilityPool.sol` at bf638ec, which carries an MIT header
  - this repository and the Gno toolchain

  Each was told not to read Liquity v2 sources, the Python port, the research notes, or the Gaze
  blog posts about Liquity. Each that finished confirmed in its report that it used only the
  permitted inputs. Four sessions stopped without a report. On 2026-12-13 the transcripts of every
  implementer, reviewer and helper session listed here were checked: no tool call opened a
  forbidden source.
  - Two sessions stopped before writing any code, one on a provider error and one on a lost
    worker. Nothing from them was committed.
  - Step 1, the accounting core: c8b67ec, 7de8df9.
  - Step 2, the router wiring and the deposit rule for another receiver: d1fe48a, 7da77a9.
  - Step 3, the spec amendments, the integration tests and the docs: 854958b to 9d9bebe.
  - Payment checks that the review found, in two sessions: the router, the order book and
    pmrouter with the review's smaller items (3ca5ad8 to 322d2a9), then pamm, pm, the resolver
    and gaspm (21c204d to 555c53b).
  - Fine units, ownerless inventory and owned-based budgets: 3f38784 to 1e46922.
  - Claims that do not settle, and U cleared with D: 3c70b50, ddee582, d3f999d.
  - 10^-36 fine units, the participation floor and the `FundBudget` rule: ce1c97a to ade40fa. Two
    earlier sessions on this step stopped before committing; the session that finished reviewed
    their uncommitted edits and kept them.
  - The price source of D7, in a later PR: f476f0f to 6380853.
  - The bounded probability accumulator and the fill price: 0a666be to 82f86b2.
  - The block-open floor, the rebalance guard and 64-bit pool times: 28b0553 to 17de1d7, then the
    review's quote, test and documentation fixes: 032ad02 to 78f9493.
- **Reviewers.** Each was a new agent session with the same inputs and restrictions. Helper
  sessions they started had the same restrictions.
  - The first wrote two models from the spec alone, an integer model and an exact-fraction model
    (`tools/vault_side_model.py`). It compared the core with the integer model after every
    operation, reviewed the router changes, and checked that the tests catch deliberate faults.
    The comparison test is `r/gaze/router/vaultside_model_test.gno` (54e1c2a).
  - The second updated both models for fine units and claims, added a claim timing replay that
    requires exactly equal payouts, and added tests for faults the suite had missed: 27a0b92,
    d6e392f, 586147a, c79cb3c, b00b814.
  - The third updated the bound checks to the corrected 3.8: 3fbce4f.
- **Other changes in the same and later PRs** were made by sessions that were told not to read Liquity v2
  sources and that did not change the vault accounting: exact payments in the order book and
  pmrouter (0772666 to 47003d8), the node rollback check (6c7a30d, 3f510f4), and the int64
  payment API for MsgCall (04bc7b2 to cac259d).

The orchestrator later reworded commit subjects to the repository's style. Contents are unchanged,
and the hashes above are the reworded ones.

A machine restart on 2026-12-13 deleted the reviewers' report files, which were kept outside the
repository. Their findings are recorded in the spec amendments and in the commit messages above.

## Vault proof branch, 2026-12-13

After PR #13 the specification author defined a new set of rules in `efdb119`
before implementation, then clarified time and rounding terminology in `01f5792`.
A separate functional review found that the first post-close payment could
exceed what the position showed before the budget froze. `82a2fdf` specifies
read-only previews of these rewards at the actual close.
The new branch is a proposal rather than a deployment. Its implementation did
not use an earlier review's scratch files. The following sessions shared this
branch, with separate ownership of the files:

| Work | Commits |
| --- | --- |
| AMM price and depth history, compared with a slow history scan | `c4ddb25`, `9d085d6` |
| Deposit share-time, incentive accounting and finalization | `43ac555`, `552239f` |
| Buy and sell routing, cooldown and integration tests | `520b911`, `ddfcbab`, `f23e555` |
| Independent arithmetic model and generated comparison | `5d02807` |
| Local-node transactions and explicit check count | `d143066`, `48a416f` |
| Review follow-up: node previews and quote agreement | `c21e743`, `b93c70d`, `c3fcda2` |
| Review follow-up: read-only close previews, participation and test notes | `d6dba56`, `6b6d58e`, `37ebcd0` |

The permitted inputs for these sessions were the repository and specification,
the Gno toolchain for language and test questions, and the same paper and v1
reference as above. The arithmetic session used the repository's previous
model and checked the integer implementation against a per-owner rational
reference. The node session reported an inconsistent score preview for a
nonzero time snapshot; the accounting session corrected it and added a
regression test. The specification author maintained the written rules and
ran the checks, without writing vault implementation code. Two additional
read-only arithmetic review attempts produced no report, code or commits;
they are not counted as verification.

## Order execution and the vault boundary

The pooled book in `r/gaze/orderbook` accounts for providers at a price.
Its balances, cycles, invoices and price index are separate from the vault.
No vault deposit, award, settlement or product-sum implementation was
changed by the order work. The following sessions worked in separate copies
of this repository, using their own checkout and the Gno toolchain. They
were not given Liquity v2 material, earlier agent transcripts or outside
implementations.

| Work | Changes |
| --- | --- |
| Pooled positions and cycles | `3f1d696` through `6c40847`, with the preview, scale and arithmetic follow-ups through `1c6fe19` |
| Provider scenarios and book-only router quotes | `a35cf7c`, `d03c4db` |
| Individual order index and bounded routes | `038e01d` through `6519628` |
| Pooled traversal and sale planner | `3a63059` through `302b332`, followed by the shared solver and active impact ceiling in `1abaca9` through `fb66702` |
| Integration of the bounded quote walk and the pooled invoices | `0b141c5` |
| Transactions on both books on an isolated node | `daf21a2` |

The pooled accounting review compared positions with a separate model of
proportional ownership. Its findings led to new examples for fractional
amounts, claim timing and rescaling. The specification author wrote the
level invoice helpers, the bid price carry in the individual order book,
related tests and documentation, and integrated the changes. None of this
work used the author to implement or resolve a conflict in vault code.

## Price replay and wall-clock checks

Two separate verification efforts exercised the rules without changing the
vault. The replay session used the repository, the Gno toolchain and public
market data. `VAULT-ECONOMICS.md` now documents a separate replay on Polygon
trade data, not the original study. Its
pool and buyers are modeled. The wall-clock session used the repository and
Gno tooling to implement the local transactions (`c68d0c9` through `62bc53c`).
Another session added offline tests for the runner and tightened phase and
receipt handling (`42825da` through `1f8a0b3`). A separate test-tool session
set the gas request from the observed withdrawal and distinguished
unverified submissions from receipts (`adb5192` and `4ce7533`). The
specification author operated the run, completed collection on the same
node, and compared its receipts with the blocks and source revisions. The
reviewers of the replay and runner did not implement vault code.

## Wallet interfaces and calls into the router

The following sessions used separate checkouts of the repository, their own
history and the Gno toolchain. They did not receive Liquity v2 source or the
earlier translation. Changes touching the router concerned argument types,
caller identity, destinations and tests, not the vault arithmetic.

| Session | Scope and commits |
| --- | --- |
| Router wallet entries | Checked amounts and individual operations in place of the batch, `132e772`, `28998cb`, `8c885de`; test clarifications `ea05199`, `f22ddfd` |
| Creator identity | Creator forwarding and market id call sites, including `7b56a0e` and `f33909e` |
| Venue and book entries | Checked AMM and redemption calls (`215e9f9` through `14d894b`), and book calls (`c933576` through `d294dfa`) |
| Integration tests | Updated the route and pool tests to the wallet signatures in `fb1f95f` |
| Router recipients | Destination selection and tests, `7f8629b`, `2de8893` |

Separate sessions worked on proof arguments, order and venue recipients,
and two-message transaction checks. The specification author integrated
the work, changed non-vault entry points and documentation, and adapted the
node checks. Wallet interface reviews were independent of implementation.

A separate session ran direct proof submissions against the recorded public
fixtures on `79af81d`. To recover the assignment it read the task description
and nearby status text in the coordinator's transcript. That session did not
write repository code. Its node receipts support `PROOF-MESSAGES.md` only;
they are not inputs to the vault design, implementation or arithmetic checks.

## Removing collected vault positions

The specification author added D8 in `0ca25d3` and specified the distinction
between unrealized participation and a positive reward in `e6eb4f3`.
The storage session used this repository, the specification, its own record
lifetime analysis and the Gno checkout for language and storage behavior.
It did not use Liquity source or a prior implementation outside the repository.

That session implemented owner-only removal and its event (`ee8a650`),
the tests (`1c104bc`, `f0e37b1`), storage measurements (`1df5b9c`) and the
read-only participation view (`59e9bfe`) with its tests (`eb3616d`). The
same session checked both scores and the creator in the event test
(`6089066`, `70ba106`) and added the two-revision balance comparison
(`c6a9fb0`). A separate session reviewed the behavior and the measurements,
including payouts on identical histories. The specification author updated
the measurement script, checked its results and integrated the reviewed
code without writing vault logic.

A separate test session added `cd3b54b` using only the repository, its
history, the specification and Gno. With the Gno test clock it followed
six distinct roles through a vault fill, early close, withdrawal and claim.
This complements the single-signer node exercise and is not a second live run.

The specification author updated the wall-clock runner for the closure
checks (`8fde78d`). A test-only session added offline collection
regressions through `5a9f3b0`. Neither changed the vault implementation.

A separate test session used the repository at `93eb425`, its history, the
specification and the Gno checkout to check the claim-path event in a
scratch Gno filetest. The specification author repeated the check against
the same realm sources. Neither changed the vault implementation. The
scratch case is not part of the committed suite.

## Credit

The vault code credits the paper and Liquity v1 (MIT). The parameters (10^36 precision for P,
rescaling by 10^9, and a one-share floor per side) are our design choices. Liquity v2 uses the same
values.
