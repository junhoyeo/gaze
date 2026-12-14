# Market identity

This note states who creates a market, how the market ids follow from the
creator, and what the creator may do. It covers the collateralized markets of
`r/gauge/pamm` and the parimutuel markets of `r/gauge/pm`.

## The creator

The creator of a market is the immediate caller of the entry point that opened
it. The realm reads it from `cur.Previous()`, the caller that its own realm
value names.

- In a MsgCall, the creator is the signer.
- In a MsgRun script (`gnokey maketx run`), the creator is the script's address,
  which is the signer's address.
- When a realm calls the entry point, the creator is that realm, even when a
  user signed the transaction.

The creator is never an argument that a user passes, and never the origin of
the transaction (`OriginCaller`).

An entry point that opens a market through another entry point of the same
realm, in the same frame, keeps its own caller as the creator:

- `pamm.CreateMarketAndSeed` calls `pamm.CreateMarket`.
- Each resolver constructor, including a seeded or proof-based constructor,
  calls the private `createMarket` in its own frame.
- Every constructor of gaspm, including the create-and-buy constructors and
  `BatchCreate`, calls the shared `createMetric`.

## Factories

Three realms open pamm markets for their own callers: the router, gaspm and the
resolver. Each passes its immediate caller to `pamm.CreateMarketFor`:

```
CreateMarketFor(cur realm, creator address, description string, resolver address,
    collateral string, close int64, canClose bool) (string, string)
```

`pamm.CreateMarketFor` takes the same arguments as `pamm.CreateMarket` plus the
creator. It accepts a creator only from these three package paths. Every other
caller aborts with `UNAUTHORIZED caller is not a market factory`, including a
user, a script, and the other deployment realms (the orderbook, pmrouter and
pamm). The creator must be a canonical address (`errors.RequireAddress`, which
aborts with `VALIDATION invalid creator address`), so one account has one
spelling and one set of ids.

| Entry point | Creator |
| --- | --- |
| `pamm.CreateMarket`, `pamm.CreateMarketAndSeed` | the caller |
| `pamm.CreateMarketFor` | the creator argument, from the router, gaspm or the resolver only |
| `pm.CreateMarket` | the caller |
| `router.BootstrapMarket` | the caller of the router |
| every market constructor of `r/gauge/gaspm` | the caller of gaspm |
| every market constructor of `r/gauge/resolver` | the caller of the resolver |

A market that a factory opens for a creator is the market that the creator
would open directly with the same fields. The factory appears in the id only
when it is the resolver of the market: gaspm and the resolver name themselves
as the resolver, and the router passes the resolver its caller chose.

## Ids

Each realm derives its ids with `ledger.DeriveId`: the keccak256 hash of its
package path, a tag, and the fields, each written as its length in bytes in
decimal, a colon, and its bytes. The creator is the address string, as the
chain writes it.

| Id | Hashed after the package path |
| --- | --- |
| pamm YES (`pamm.GetMarketId(creator, description, resolver, collateral)`) | `YES`, creator, description, resolver, collateral |
| pamm NO (`pamm.GetNoId(yesId)`) | `NO`, YES id |
| pm YES (`pm.GetMarketId(creator, description, resolver)`) | `YES`, creator, description, resolver |
| pm NO (`pm.GetNoId(yesId)`) | `NO`, YES id |

This gives the following rules.

- Two creators that open markets with the same fields get two markets with
  different ids. Neither can open, or block, the market of the other.
- One creator derives one id from the same fields, through any entry point.
  Opening the same market again aborts with `STATE market exists`. The close
  time and the early close flag are not part of the id, so a second market
  that differs only in them aborts as well.
- A client can compute the id before it opens a market: it passes the account
  it will call from as the creator. The resolver of a gaspm or resolver market
  is that realm's address, and the collateral of a router, gaspm or resolver
  market is `ugnot`.
- Pool ids derive from the share ids, and the router, gaspm and the resolver
  key their records by the market id, so two equivalent markets have separate
  pools, vaults and oracle records.

## What the creator may do

The creator has no right that another account lacks.

- Only the resolver closes and resolves a market, in pamm and in pm.
- The fee administrator of pamm, the admin of pmrouter and the owner of gaspm
  keep their roles. A resolver condition is bound when the market opens.
  It cannot be attached to an existing market.
- The creator is information. `pamm.CreatorOf`, `pamm.GetMarket`,
  `pamm.MarketInfo`, `pm.GetMarket`, `pm.Info`, `pm.GetMarkets`,
  `pm.GetUserMarkets` and the market page of each realm's `Render` report it,
  and the `Created` event of each realm carries a `creator` attribute. The
  market lists of `Render` keep their layout.

## Deployment

This scheme needs a fresh deployment. Markets of an earlier deployment are not
migrated, and an id derived without a creator names no market here.
`pamm.GetMarketId` and `pm.GetMarketId` take the creator as a new first
argument. No existing market-creation call gains a caller-supplied creator.
See [wallet messages](WALLET-MESSAGES.md) for changes to amounts and proofs.

## Tests

- `r/gauge/pamm/creator_test.gno`: the direct and seeded constructors, the
  factory entry and its refusals, equivalent markets of three creators, repeated
  creation, the creator field boundary, and a creator that cannot close or
  resolve.
- `r/gauge/pm/creator_test.gno`: equivalent markets, repeated creation, the
  views, the creator field boundary, and a creator that cannot close or resolve.
- `r/gauge/router/creator_test.gno`, `r/gauge/gaspm/creator_test.gno` and
  `r/gauge/resolver/creator_test.gno`: each factory names its caller as the
  creator, with a paid constructor in all three, a script in gaspm and a
  calling realm in the router, and two creators open equivalent markets
  through each factory.
