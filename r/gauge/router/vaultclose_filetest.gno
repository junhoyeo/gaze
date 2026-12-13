// PKGPATH: gno.land/r/test/vaultclose

// An owner's withdrawal after the close that leaves nothing on either side
// removes the position and emits VaultPositionClosed with the final scores,
// which pay nothing (VAULT-SPEC D8). Afterwards the views read the account as
// one that never deposited.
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
	market, _ := router.BootstrapMarket(cross(cur), "Position closed event", resolver, time.Now().Unix()+86400,
		true, "30", 0, resolver)

	testing.SetRealm(testing.NewUserRealm(bob))
	coins := chain.NewCoins(chain.NewCoin("ugnot", 1_000))
	testing.IssueCoins(chain.PackageAddress("gno.land/r/gauge/router"), coins)
	testing.SetOriginSend(coins)
	router.MintAndVault(cross(cur), market, 1_000, false, bob)
	testing.SetOriginSend(chain.NewCoins())

	// Bob's 1,000 YES shares count for 50 seconds before the resolver closes
	// the market, and his cooldown ends six hours after the deposit.
	testing.SkipHeights(10)
	testing.SetRealm(testing.NewUserRealm(resolver))
	pamm.CloseMarket(cross(cur), market)
	testing.SkipHeights(router.WithdrawCooldown / 5)

	yes, no := router.ScoreOf(market, bob)
	println("scores at the close:", yes.String(), no.String())
	testing.SetRealm(testing.NewUserRealm(bob))
	out, earned := router.WithdrawFromVault(cross(cur), market, true, 1_000, bob)
	println("withdrawn:", out.String(), "earned:", earned.String())
	yes, no = router.ScoreOf(market, bob)
	_, _, claimable := router.PositionOf(market, bob)
	println("after the removal:", yes.String(), no.String(), claimable.String(),
		strconv.FormatBool(router.HasYesDeposit(market, bob)))
}

// Output:
// scores at the close: 50000000000000000000000000000000000000000 0
// withdrawn: 1000 earned: 0
// after the removal: 0 0 0 false

// Events:
// [
//   {
//     "type": "Created",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3b10e4b3e0b1009269156c44ca1743fa8b74d9ee422d79108183f941a80c39e2"
//       },
//       {
//         "key": "noId",
//         "value": "005ea32eeed8700430d0ccb9c1859d7e22de80e5134a6f1d37a948b531971af6"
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
//         "value": "3b10e4b3e0b1009269156c44ca1743fa8b74d9ee422d79108183f941a80c39e2"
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
//         "value": "3b10e4b3e0b1009269156c44ca1743fa8b74d9ee422d79108183f941a80c39e2"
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
//         "value": "3b10e4b3e0b1009269156c44ca1743fa8b74d9ee422d79108183f941a80c39e2"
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
//     "type": "Closed",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3b10e4b3e0b1009269156c44ca1743fa8b74d9ee422d79108183f941a80c39e2"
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
//         "value": "3b10e4b3e0b1009269156c44ca1743fa8b74d9ee422d79108183f941a80c39e2"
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
//         "value": "3b10e4b3e0b1009269156c44ca1743fa8b74d9ee422d79108183f941a80c39e2"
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
//     "type": "VaultPositionClosed",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3b10e4b3e0b1009269156c44ca1743fa8b74d9ee422d79108183f941a80c39e2"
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
//         "value": "0"
//       }
//     ],
//     "pkg_path": "gno.land/r/gauge/router"
//   }
// ]
