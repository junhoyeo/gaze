# Clean-room record: vault accounting

This file records how the product-sum vault accounting in `r/gauge/router` was written, and who saw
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
  `docs/VAULT-SPEC.md` in its own words (d406c5f). It amended the spec twice:
  - 113b516: the step 2 implementer reported that `ClaimProceeds` shares the withdrawal cooldown,
    and the author found that `FinalizeMarket` left collateral dust without an owner.
  - 77ca6a2: after the independent review of the core, and after comparing the budget split
    with the source router, z-fi/pm `PMHookRouter.sol` (MIT).

  The spec has no Liquity v2 code, identifiers or line references. The author wrote no vault code
  and resolved no conflicts inside vault code. It ran the gates and checked every commit.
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
  blog posts about Liquity. Each confirmed in its report that it used only the permitted inputs.
  - Two sessions stopped before writing any code, one on a provider error and one on a lost
    worker. Nothing from them was committed.
  - Step 1, the accounting core: c8b67ec, 7de8df9.
  - Step 2, the router wiring and the deposit rule for another receiver: d1fe48a, 7da77a9.
  - Step 3, the spec amendments, the integration tests and the docs: 854958b to 9d9bebe.
  - A follow-up session fixed payment checks that the review found in the router, the order
    book and pmrouter, and closed the review's smaller items: 3ca5ad8 to 322d2a9.
- **Reviewer.** A new agent session with the same inputs and restrictions. It wrote two models from
  the spec alone, an integer model and an exact-fraction model (`tools/vault_side_model.py`). It
  compared the core with the integer model after every operation, reviewed the router changes,
  and checked that the tests catch deliberate faults. The comparison test is
  `r/gauge/router/vaultside_model_test.gno` (54e1c2a).

The orchestrator later reworded commit subjects to the repository's style. Contents are unchanged,
and the hashes above are the reworded ones.

## Credit

The vault code credits the paper and Liquity v1 (MIT). The parameters (10^36 precision for P,
rescaling by 10^9, and a one-share floor per side) are our design choices. Liquity v2 uses the same
values.
