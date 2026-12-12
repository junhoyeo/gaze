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
  `docs/VAULT-SPEC.md` in its own words. The spec has no Liquity v2 code, identifiers or line
  references. The author writes no vault code.
- **Research agents** (2026-12-11). They read Liquity v2 code and history to check the design.
  - One built a line-by-line Python port of v2 for fuzz testing. That port was a test oracle only and
    is kept outside every repository.
  - None of them writes vault code.
- **Discarded attempt** (2026-12-11 to 12). An earlier implementation agent was given the v2 source
  and the Python port. Its work was never committed. It was deleted unused when this process
  started.
- **Implementer.** A new agent with no earlier context, started 2026-12-12. Its only inputs are:
  - `docs/VAULT-SPEC.md`
  - the 2020 paper (PDF and TeX)
  - Liquity v1 `StabilityPool.sol` at bf638ec, which carries an MIT header
  - this repository

  It is told not to read Liquity v2 sources, the Python port, the research notes, or the Gaze blog
  posts about Liquity.
- **Reviewer.** Checks behavior against the spec, with an exact-arithmetic model written from the
  spec.

## Credit

The vault code credits the paper and Liquity v1 (MIT). The parameters (10^36 precision for P,
rescaling by 10^9, and a one-share floor per side) are our design choices. Liquity v2 uses the same
values.
