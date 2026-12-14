// PKGPATH: gno.land/r/test/vaultclose

// An owner's withdrawal after the close that leaves nothing on either side
// removes the position and emits VaultPositionClosed with the final scores of
// both sides, which pay nothing (VAULT-SPEC D8). Until then HasUnrealizedReward
// reports the zero parts of the pot that are not realized yet. Afterwards the
// views read the account as one that never deposited.
package vaultclose

import (
	"chain"
	"strconv"
	"testing"
	"time"

	"gno.land/p/nt/testutils/v0"
	"gno.land/r/gauge/pamm"
	"gno.land/r/gauge/router"
)

func main(cur realm) {
	resolver := testutils.TestAddress("resolver")
	bob := testutils.TestAddress("bob")
	testing.SetRealm(testing.NewUserRealm(resolver))
	market, noId := router.BootstrapMarket(cross(cur), "Position closed event", resolver, time.Now().Unix()+86400,
		true, "30", 0, resolver)
	// The router's caller is the creator, and the ids follow from it.
	println("market:", market, strconv.FormatBool(market == pamm.GetMarketId(resolver, "Position closed event",
		resolver, "ugnot")), strconv.FormatBool(noId == pamm.GetNoId(market)))
	println("creator:", pamm.CreatorOf(market).String(), strconv.FormatBool(pamm.CreatorOf(market) == resolver))

	// Bob deposits 1,000 YES and 2,000 NO shares.
	for _, deposit := range []struct {
		amount  int64
		keepYes bool
	}{{1_000, false}, {2_000, true}} {
		testing.SetRealm(testing.NewUserRealm(bob))
		coins := chain.NewCoins(chain.NewCoin("ugnot", deposit.amount))
		testing.IssueCoins(chain.PackageAddress("gno.land/r/gauge/router"), coins)
		testing.SetOriginSend(coins)
		router.MintAndVault(cross(cur), market, deposit.amount, deposit.keepYes, bob)
		testing.SetOriginSend(chain.NewCoins())
	}

	// Both deposits count for 50 seconds before the resolver closes the
	// market, and Bob's cooldown ends six hours after them.
	testing.SkipHeights(10)
	testing.SetRealm(testing.NewUserRealm(resolver))
	pamm.CloseMarket(cross(cur), market)
	testing.SkipHeights(router.WithdrawCooldown / 5)

	yes, no := router.ScoreOf(market, bob)
	println("scores at the close:", yes.String(), no.String())
	println("unrealized at the close:", strconv.FormatBool(router.HasUnrealizedReward(market, bob)))
	testing.SetRealm(testing.NewUserRealm(bob))
	out, earned := router.WithdrawFromVault(cross(cur), market, true, 1_000, bob)
	println("YES withdrawn:", out.String(), "earned:", earned.String(), "unrealized:",
		strconv.FormatBool(router.HasUnrealizedReward(market, bob)))
	out, earned = router.WithdrawFromVault(cross(cur), market, false, 2_000, bob)
	println("NO withdrawn:", out.String(), "earned:", earned.String(), "unrealized:",
		strconv.FormatBool(router.HasUnrealizedReward(market, bob)))
	yes, no = router.ScoreOf(market, bob)
	_, _, claimable := router.PositionOf(market, bob)
	println("after the removal:", yes.String(), no.String(), claimable.String(),
		strconv.FormatBool(router.HasYesDeposit(market, bob)), strconv.FormatBool(router.HasNoDeposit(market, bob)))
}

// Output:
// market: b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3 true true
// creator: g1wfjhxmmvwejhyh6lta047h6lta047h6ly7qcew true
// scores at the close: 50000000000000000000000000000000000000000 100000000000000000000000000000000000000000
// unrealized at the close: true
// YES withdrawn: 1000 earned: 0 unrealized: true
// NO withdrawn: 2000 earned: 0 unrealized: false
// after the removal: 0 0 0 false false

// Events:
// [
//   {
//     "type": "Created",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "noId",
//         "value": "c6a3274173ddbd18c5e69cbd0fe82b5e165244b4d1a2cbd532086dadba8c893a"
//       },
//       {
//         "key": "creator",
//         "value": "g1wfjhxmmvwejhyh6lta047h6lta047h6ly7qcew"
//       },
//       {
//         "key": "resolver",
//         "value": "g1wfjhxmmvwejhyh6lta047h6lta047h6ly7qcew"
//       },
//       {
//         "key": "collateral",
//         "value": "ugnot"
//       },
//       {
//         "key": "close",
//         "value": "1234654290"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/pamm"
//   },
//   {
//     "type": "PoolSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "id0",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "id1",
//         "value": "c6a3274173ddbd18c5e69cbd0fe82b5e165244b4d1a2cbd532086dadba8c893a"
//       },
//       {
//         "key": "yesIsToken0",
//         "value": "true"
//       },
//       {
//         "key": "active",
//         "value": "true"
//       },
//       {
//         "key": "liquid",
//         "value": "false"
//       },
//       {
//         "key": "reserve0",
//         "value": "0"
//       },
//       {
//         "key": "reserve1",
//         "value": "0"
//       },
//       {
//         "key": "supply",
//         "value": "0"
//       },
//       {
//         "key": "spotYesBps",
//         "value": "0"
//       },
//       {
//         "key": "yesProbability",
//         "value": "0"
//       },
//       {
//         "key": "probabilityScale",
//         "value": "1000000000000000000"
//       },
//       {
//         "key": "yesCumulative",
//         "value": "0"
//       },
//       {
//         "key": "lastTime",
//         "value": "0"
//       },
//       {
//         "key": "cumulativeAtClose",
//         "value": "0"
//       },
//       {
//         "key": "close",
//         "value": "1234654290"
//       },
//       {
//         "key": "resolved",
//         "value": "false"
//       },
//       {
//         "key": "observedAt",
//         "value": "1234567890"
//       },
//       {
//         "key": "observedHeight",
//         "value": "123"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/amm"
//   },
//   {
//     "type": "VaultAccountingSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "budget",
//         "value": "{\"amount\":\"0\",\"start\":\"1234567890\",\"last\":\"1234567890\",\"priced\":false,\"baseline\":\"0\",\"frozen\":false,\"priceBps\":\"0\",\"allocated\":\"0\"}"
//       },
//       {
//         "key": "yes",
//         "value": "{\"total\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"0\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"0\",\"resetIndices\":true,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "no",
//         "value": "{\"total\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"0\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"0\",\"resetIndices\":true,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "ShareMint",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "tokenId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "amount",
//         "value": "1000"
//       },
//       {
//         "key": "operator",
//         "value": "g1wrsqjkhd58clcrsva8ef7j7xjz4x72n0chcdlr"
//       },
//       {
//         "key": "operatorPath",
//         "value": "gno.land/r/gauge/pamm"
//       },
//       {
//         "key": "to",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/shares"
//   },
//   {
//     "type": "ShareMint",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "tokenId",
//         "value": "c6a3274173ddbd18c5e69cbd0fe82b5e165244b4d1a2cbd532086dadba8c893a"
//       },
//       {
//         "key": "amount",
//         "value": "1000"
//       },
//       {
//         "key": "operator",
//         "value": "g1wrsqjkhd58clcrsva8ef7j7xjz4x72n0chcdlr"
//       },
//       {
//         "key": "operatorPath",
//         "value": "gno.land/r/gauge/pamm"
//       },
//       {
//         "key": "to",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/shares"
//   },
//   {
//     "type": "Split",
//     "attrs": [
//       {
//         "key": "schemaVersion",
//         "value": "1"
//       },
//       {
//         "key": "caller",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "recipient",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "to",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "shares",
//         "value": "1000"
//       },
//       {
//         "key": "used",
//         "value": "1000"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/pamm"
//   },
//   {
//     "type": "ShareTransfer",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "tokenId",
//         "value": "c6a3274173ddbd18c5e69cbd0fe82b5e165244b4d1a2cbd532086dadba8c893a"
//       },
//       {
//         "key": "amount",
//         "value": "1000"
//       },
//       {
//         "key": "operator",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "operatorPath",
//         "value": "gno.land/r/gauge/router"
//       },
//       {
//         "key": "from",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "to",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/shares"
//   },
//   {
//     "type": "VaultAccountingSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "budget",
//         "value": "{\"amount\":\"0\",\"start\":\"1234567890\",\"last\":\"1234567890\",\"priced\":false,\"baseline\":\"0\",\"frozen\":false,\"priceBps\":\"0\",\"allocated\":\"0\"}"
//       },
//       {
//         "key": "yes",
//         "value": "{\"total\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"0\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"0\",\"resetIndices\":true,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "no",
//         "value": "{\"total\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"0\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"0\",\"resetIndices\":true,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultDeposit",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "user",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "isYes",
//         "value": "true"
//       },
//       {
//         "key": "shares",
//         "value": "1000"
//       },
//       {
//         "key": "schemaVersion",
//         "value": "1"
//       },
//       {
//         "key": "caller",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "recipient",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "source",
//         "value": "mint"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultAccountingSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "budget",
//         "value": "{\"amount\":\"0\",\"start\":\"1234567890\",\"last\":\"1234567890\",\"priced\":false,\"baseline\":\"0\",\"frozen\":false,\"priceBps\":\"0\",\"allocated\":\"0\"}"
//       },
//       {
//         "key": "yes",
//         "value": "{\"total\":\"1000\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"1\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"1\",\"resetIndices\":false,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "no",
//         "value": "{\"total\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"0\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"0\",\"resetIndices\":true,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultPositionSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "owner",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "exists",
//         "value": "true"
//       },
//       {
//         "key": "lastDeposit",
//         "value": "1234567890"
//       },
//       {
//         "key": "cooldown",
//         "value": "21600"
//       },
//       {
//         "key": "yes",
//         "value": "{\"amount\":\"1000000000000000000000000000000000000000\",\"product\":\"1000000000000000000000000000000000000\",\"sum\":\"0\",\"time\":\"0\",\"scale\":\"0\",\"pending\":\"0\",\"pendingRewards\":\"0\",\"claimed\":\"0\",\"score\":\"0\",\"realized\":false}"
//       },
//       {
//         "key": "no",
//         "value": "{\"amount\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"sum\":\"0\",\"time\":\"0\",\"scale\":\"0\",\"pending\":\"0\",\"pendingRewards\":\"0\",\"claimed\":\"0\",\"score\":\"0\",\"realized\":false}"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "MintAndVault",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "user",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "keepYes",
//         "value": "false"
//       },
//       {
//         "key": "shares",
//         "value": "1000"
//       },
//       {
//         "key": "vaultShares",
//         "value": "1000"
//       },
//       {
//         "key": "schemaVersion",
//         "value": "1"
//       },
//       {
//         "key": "caller",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "recipient",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "ShareMint",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "tokenId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "amount",
//         "value": "2000"
//       },
//       {
//         "key": "operator",
//         "value": "g1wrsqjkhd58clcrsva8ef7j7xjz4x72n0chcdlr"
//       },
//       {
//         "key": "operatorPath",
//         "value": "gno.land/r/gauge/pamm"
//       },
//       {
//         "key": "to",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/shares"
//   },
//   {
//     "type": "ShareMint",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "tokenId",
//         "value": "c6a3274173ddbd18c5e69cbd0fe82b5e165244b4d1a2cbd532086dadba8c893a"
//       },
//       {
//         "key": "amount",
//         "value": "2000"
//       },
//       {
//         "key": "operator",
//         "value": "g1wrsqjkhd58clcrsva8ef7j7xjz4x72n0chcdlr"
//       },
//       {
//         "key": "operatorPath",
//         "value": "gno.land/r/gauge/pamm"
//       },
//       {
//         "key": "to",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/shares"
//   },
//   {
//     "type": "Split",
//     "attrs": [
//       {
//         "key": "schemaVersion",
//         "value": "1"
//       },
//       {
//         "key": "caller",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "recipient",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "to",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "shares",
//         "value": "2000"
//       },
//       {
//         "key": "used",
//         "value": "2000"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/pamm"
//   },
//   {
//     "type": "ShareTransfer",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "tokenId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "amount",
//         "value": "2000"
//       },
//       {
//         "key": "operator",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "operatorPath",
//         "value": "gno.land/r/gauge/router"
//       },
//       {
//         "key": "from",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "to",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/shares"
//   },
//   {
//     "type": "VaultAccountingSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "budget",
//         "value": "{\"amount\":\"0\",\"start\":\"1234567890\",\"last\":\"1234567890\",\"priced\":false,\"baseline\":\"0\",\"frozen\":false,\"priceBps\":\"0\",\"allocated\":\"0\"}"
//       },
//       {
//         "key": "yes",
//         "value": "{\"total\":\"1000\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"1\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"1\",\"resetIndices\":false,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "no",
//         "value": "{\"total\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"0\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"0\",\"resetIndices\":true,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultDeposit",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "user",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "isYes",
//         "value": "false"
//       },
//       {
//         "key": "shares",
//         "value": "2000"
//       },
//       {
//         "key": "schemaVersion",
//         "value": "1"
//       },
//       {
//         "key": "caller",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "recipient",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "source",
//         "value": "mint"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultAccountingSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "budget",
//         "value": "{\"amount\":\"0\",\"start\":\"1234567890\",\"last\":\"1234567890\",\"priced\":false,\"baseline\":\"0\",\"frozen\":false,\"priceBps\":\"0\",\"allocated\":\"0\"}"
//       },
//       {
//         "key": "yes",
//         "value": "{\"total\":\"1000\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"1\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"1\",\"resetIndices\":false,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "no",
//         "value": "{\"total\":\"2000\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"1\",\"unowned\":\"0\",\"ownedTime\":\"0\",\"awarded\":false,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"1\",\"resetIndices\":false,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"0\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultPositionSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "owner",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "exists",
//         "value": "true"
//       },
//       {
//         "key": "lastDeposit",
//         "value": "1234567890"
//       },
//       {
//         "key": "cooldown",
//         "value": "21600"
//       },
//       {
//         "key": "yes",
//         "value": "{\"amount\":\"1000000000000000000000000000000000000000\",\"product\":\"1000000000000000000000000000000000000\",\"sum\":\"0\",\"time\":\"0\",\"scale\":\"0\",\"pending\":\"0\",\"pendingRewards\":\"0\",\"claimed\":\"0\",\"score\":\"0\",\"realized\":false}"
//       },
//       {
//         "key": "no",
//         "value": "{\"amount\":\"2000000000000000000000000000000000000000\",\"product\":\"1000000000000000000000000000000000000\",\"sum\":\"0\",\"time\":\"0\",\"scale\":\"0\",\"pending\":\"0\",\"pendingRewards\":\"0\",\"claimed\":\"0\",\"score\":\"0\",\"realized\":false}"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "MintAndVault",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "user",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "keepYes",
//         "value": "true"
//       },
//       {
//         "key": "shares",
//         "value": "2000"
//       },
//       {
//         "key": "vaultShares",
//         "value": "2000"
//       },
//       {
//         "key": "schemaVersion",
//         "value": "1"
//       },
//       {
//         "key": "caller",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "recipient",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "PoolSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "id0",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "id1",
//         "value": "c6a3274173ddbd18c5e69cbd0fe82b5e165244b4d1a2cbd532086dadba8c893a"
//       },
//       {
//         "key": "yesIsToken0",
//         "value": "true"
//       },
//       {
//         "key": "active",
//         "value": "true"
//       },
//       {
//         "key": "liquid",
//         "value": "false"
//       },
//       {
//         "key": "reserve0",
//         "value": "0"
//       },
//       {
//         "key": "reserve1",
//         "value": "0"
//       },
//       {
//         "key": "supply",
//         "value": "0"
//       },
//       {
//         "key": "spotYesBps",
//         "value": "0"
//       },
//       {
//         "key": "yesProbability",
//         "value": "0"
//       },
//       {
//         "key": "probabilityScale",
//         "value": "1000000000000000000"
//       },
//       {
//         "key": "yesCumulative",
//         "value": "0"
//       },
//       {
//         "key": "lastTime",
//         "value": "0"
//       },
//       {
//         "key": "cumulativeAtClose",
//         "value": "0"
//       },
//       {
//         "key": "close",
//         "value": "1234567940"
//       },
//       {
//         "key": "resolved",
//         "value": "false"
//       },
//       {
//         "key": "observedAt",
//         "value": "1234567940"
//       },
//       {
//         "key": "observedHeight",
//         "value": "133"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/amm"
//   },
//   {
//     "type": "Closed",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "closedAt",
//         "value": "1234567940"
//       },
//       {
//         "key": "by",
//         "value": "g1wfjhxmmvwejhyh6lta047h6lta047h6ly7qcew"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/pamm"
//   },
//   {
//     "type": "BudgetFrozen",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "priceBps",
//         "value": "5000"
//       },
//       {
//         "key": "yesPot",
//         "value": "0"
//       },
//       {
//         "key": "noPot",
//         "value": "0"
//       },
//       {
//         "key": "unallocated",
//         "value": "0"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultAccountingSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "budget",
//         "value": "{\"amount\":\"0\",\"start\":\"1234567890\",\"last\":\"1234567940\",\"priced\":false,\"baseline\":\"0\",\"frozen\":true,\"priceBps\":\"5000\",\"allocated\":\"0\"}"
//       },
//       {
//         "key": "yes",
//         "value": "{\"total\":\"1000\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"1\",\"unowned\":\"0\",\"ownedTime\":\"50000000000000000000000000000000000000000\",\"awarded\":true,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"1\",\"resetIndices\":false,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"50000000000000000000000000000000000000\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"50000000000000000000000000000000000000000\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "no",
//         "value": "{\"total\":\"2000\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"1\",\"unowned\":\"0\",\"ownedTime\":\"100000000000000000000000000000000000000000\",\"awarded\":true,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"1\",\"resetIndices\":false,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"50000000000000000000000000000000000000\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"100000000000000000000000000000000000000000\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "ShareTransfer",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "tokenId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "amount",
//         "value": "1000"
//       },
//       {
//         "key": "operator",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "operatorPath",
//         "value": "gno.land/r/gauge/router"
//       },
//       {
//         "key": "from",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "to",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/shares"
//   },
//   {
//     "type": "VaultWithdraw",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "user",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "isYes",
//         "value": "true"
//       },
//       {
//         "key": "vaultShares",
//         "value": "1000"
//       },
//       {
//         "key": "shares",
//         "value": "1000"
//       },
//       {
//         "key": "schemaVersion",
//         "value": "1"
//       },
//       {
//         "key": "caller",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "recipient",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultAccountingSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "budget",
//         "value": "{\"amount\":\"0\",\"start\":\"1234567890\",\"last\":\"1234567940\",\"priced\":false,\"baseline\":\"0\",\"frozen\":true,\"priceBps\":\"5000\",\"allocated\":\"0\"}"
//       },
//       {
//         "key": "yes",
//         "value": "{\"total\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"0\",\"unowned\":\"0\",\"ownedTime\":\"50000000000000000000000000000000000000000\",\"awarded\":true,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"0\",\"resetIndices\":true,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"50000000000000000000000000000000000000000\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "no",
//         "value": "{\"total\":\"2000\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"1\",\"unowned\":\"0\",\"ownedTime\":\"100000000000000000000000000000000000000000\",\"awarded\":true,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"1\",\"resetIndices\":false,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"50000000000000000000000000000000000000\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"100000000000000000000000000000000000000000\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultPositionSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "owner",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "exists",
//         "value": "true"
//       },
//       {
//         "key": "lastDeposit",
//         "value": "1234567890"
//       },
//       {
//         "key": "cooldown",
//         "value": "21600"
//       },
//       {
//         "key": "yes",
//         "value": "{\"amount\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"sum\":\"0\",\"time\":\"50000000000000000000000000000000000000\",\"scale\":\"0\",\"pending\":\"0\",\"pendingRewards\":\"0\",\"claimed\":\"0\",\"score\":\"50000000000000000000000000000000000000000\",\"realized\":true}"
//       },
//       {
//         "key": "no",
//         "value": "{\"amount\":\"2000000000000000000000000000000000000000\",\"product\":\"1000000000000000000000000000000000000\",\"sum\":\"0\",\"time\":\"0\",\"scale\":\"0\",\"pending\":\"0\",\"pendingRewards\":\"0\",\"claimed\":\"0\",\"score\":\"0\",\"realized\":false}"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "ShareTransfer",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "tokenId",
//         "value": "c6a3274173ddbd18c5e69cbd0fe82b5e165244b4d1a2cbd532086dadba8c893a"
//       },
//       {
//         "key": "amount",
//         "value": "2000"
//       },
//       {
//         "key": "operator",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "operatorPath",
//         "value": "gno.land/r/gauge/router"
//       },
//       {
//         "key": "from",
//         "value": "g1eyg6g7ktakvdhenxc9lgv2aec4g46tnj7xlw53"
//       },
//       {
//         "key": "to",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/shares"
//   },
//   {
//     "type": "VaultWithdraw",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "user",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "isYes",
//         "value": "false"
//       },
//       {
//         "key": "vaultShares",
//         "value": "2000"
//       },
//       {
//         "key": "shares",
//         "value": "2000"
//       },
//       {
//         "key": "schemaVersion",
//         "value": "1"
//       },
//       {
//         "key": "caller",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "recipient",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultPositionClosed",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "user",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "yesScore",
//         "value": "50000000000000000000000000000000000000000"
//       },
//       {
//         "key": "noScore",
//         "value": "100000000000000000000000000000000000000000"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultAccountingSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "poolId",
//         "value": "9e36db32831c1c15a13729f70241a7d0d5918e29bc36b3a8773173918bf8b0d9"
//       },
//       {
//         "key": "budget",
//         "value": "{\"amount\":\"0\",\"start\":\"1234567890\",\"last\":\"1234567940\",\"priced\":false,\"baseline\":\"0\",\"frozen\":true,\"priceBps\":\"5000\",\"allocated\":\"0\"}"
//       },
//       {
//         "key": "yes",
//         "value": "{\"total\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"0\",\"unowned\":\"0\",\"ownedTime\":\"50000000000000000000000000000000000000000\",\"awarded\":true,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"0\",\"resetIndices\":true,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"50000000000000000000000000000000000000000\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "no",
//         "value": "{\"total\":\"0\",\"product\":\"1000000000000000000000000000000000000\",\"scale\":\"0\",\"collateral\":\"0\",\"deposits\":\"0\",\"unowned\":\"0\",\"ownedTime\":\"100000000000000000000000000000000000000000\",\"awarded\":true,\"pot\":\"0\",\"credited\":\"0\",\"released\":\"0\",\"participants\":\"0\",\"resetIndices\":true,\"indices\":[{\"scale\":\"0\",\"sum\":\"0\",\"time\":\"0\"}],\"award\":{\"pot\":\"0\",\"exposure\":\"100000000000000000000000000000000000000000\",\"dt\":\"0\"}}"
//       },
//       {
//         "key": "feeId",
//         "value": "30"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "VaultPositionSnapshot",
//     "attrs": [
//       {
//         "key": "version",
//         "value": "1"
//       },
//       {
//         "key": "marketId",
//         "value": "b78ce696d0cf4d7a12564a4c25d90f40160efd1b955176eb9420ead67bf746b3"
//       },
//       {
//         "key": "owner",
//         "value": "g1vfhkyh6lta047h6lta047h6lta047h6l03vdhu"
//       },
//       {
//         "key": "exists",
//         "value": "false"
//       },
//       {
//         "key": "lastDeposit",
//         "value": "0"
//       },
//       {
//         "key": "cooldown",
//         "value": "0"
//       },
//       {
//         "key": "yes",
//         "value": "null"
//       },
//       {
//         "key": "no",
//         "value": "null"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   }
// ]
