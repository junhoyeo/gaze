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
//     "type": "Split",
//     "attrs": [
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
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   },
//   {
//     "type": "Split",
//     "attrs": [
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
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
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
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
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
//   }
// ]
