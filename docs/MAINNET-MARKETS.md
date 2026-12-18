# Mainnet relayer deployment state

Checked on gnoland-1 on December 18, 2026. This records what is on chain. The
process for settlement is in [MAINNET-RELAYER.md](MAINNET-RELAYER.md).

## Oracle policy

`v3/stateoracle` requires signatures and a threshold of 2 out of 3 registered
relayers. It had no headers or verified slots when the markets were created.

| Relayer | Gno address | Ed25519 public key | Registration |
| --- | --- | --- | ---: |
| 1 | `g1d7asjrkp3ylqt89wljycnssy82el9c789ztcjg` | `9da42687eab2c4a052e30129e4787d5b9be30f64eec6deed20efea39fd89c1ad` | [2,371,552](https://rpc.gno.land/tx?hash=0x17757ab2f60a0ef979df5f100bf6a8aa474dcb9e4e80342df16331978e507759&prove=false) |
| 2 | `g1uc45qrwazdwp0q4jet9pgqm732d5gz7deyfsd0` | `77bc21d443cc499637b0aab3d8b7e50eb2aef17a4d43b038440751dd1aa55b1c` | [2,371,553](https://rpc.gno.land/tx?hash=0xbd8ae51182cb3f422205fa685f6c2e2258d0e04cba9be25ec7f10a6396eec732&prove=false) |
| 3 | `g1tctgg0t8gludd88n5md65z6vtzw7cqjja07t2n` | `869da1ad76e30853d7d74a1e72fd2230fe2fa5b4ba94082a4440b9fb045bd3eb` | [2,371,555](https://rpc.gno.land/tx?hash=0x14a486977dd08f504d06dd4d7236785262d7d9a03ed09db92f2b9ece473bd78b&prove=false) |

The threshold was set at block [2,371,557](https://rpc.gno.land/tx?hash=0x919863b6ab1cd80f90204195f2a9baaf0068db4a09d0e7f06cb4126f88342bac&prove=false).
**The Gaze team holds all three signing keys**, each stored separately. Two
signatures still must cover the exact Polygon header, but the keys are not
operated by independent parties. A dedicated fee payer,
`g1jm6lkufkce5e8rzyhy8mz98v3t5e5zqfesh88u`, submits headers and proofs. It is not a
relayer and holds no signing key.

## Markets

| Question | Market ID | Settlement | Created |
| --- | --- | --- | ---: |
| [Will Gaze win first place at the Gnome Tavern Hackathon?](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/markets:853e0e0bd28f556d6eb627e4b10aad465c83ad76407ecf12932aa6f2c36d5c35) | `853e0e0bd28f556d6eb627e4b10aad465c83ad76407ecf12932aa6f2c36d5c35` | Gaze team, manual | [2,371,569](https://rpc.gno.land/tx?hash=0xf828212e4208267c8236fd6fe2bc23d8a6e600c646c80fd0f65cae954be67582&prove=false) |
| [Sam Altman out as OpenAI CEO before 2027?](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/payoutresolver:537995409ac0cff756bc6bfaa0376472717b53590e08434c1661478e9c1ea525) | `537995409ac0cff756bc6bfaa0376472717b53590e08434c1661478e9c1ea525` | Polygon proof, early close enabled | [2,371,574](https://rpc.gno.land/tx?hash=0x89b1a6c177ee5a5d9177dd7d050aed973f398ab2609809aed0a9611dfb795099&prove=false) |
| [Will "Dune: Part Three" be nominated for Best Picture at the 99th Academy Awards?](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/payoutresolver:7f76591856de6e7390ccb6faf5723f732e982e308082dbe4b5e57ad4ff5c0686) | `7f76591856de6e7390ccb6faf5723f732e982e308082dbe4b5e57ad4ff5c0686` | Polygon proof, early close enabled | [2,371,577](https://rpc.gno.land/tx?hash=0xd608d04ce8e35613c55769ddd599a0bb273c4a849339df6169f2416c9e523294&prove=false) |
| [Will Manchester United be relegated from the 2026-27 Premier League?](https://gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/v3/payoutresolver:9d379e7e456a20708633a84ce0955c47276d3dfaf34d9a658f3722c5e265f6d7) | `9d379e7e456a20708633a84ce0955c47276d3dfaf34d9a658f3722c5e265f6d7` | Polygon proof, early close enabled | [2,371,581](https://rpc.gno.land/tx?hash=0xdaafe4e714ae1507d10823990713ae346f0ef600278bcd5176e1887846812098&prove=false) |

Each market started with 20 GNOT of AMM liquidity at 50%. The three Polygon
markets settle as soon as a reported payout is proven, even before the trading
cutoff. A split payout settles NO and an unreported condition stays open.
