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
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
	"gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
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
		testing.IssueCoins(chain.PackageAddress("gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"), coins)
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
// market: 3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a true true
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
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
//       },
//       {
//         "key": "noId",
//         "value": "687e30d705111d8ff47cd743b410a00761752fdf5b279a8fec1033b828fba50e"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
//   },
//   {
//     "type": "Split",
//     "attrs": [
//       {
//         "key": "to",
//         "value": "g1vhe26dp7ad8eu6gx9dwk7gdmaawkj3ell8tx5h"
//       },
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
//   },
//   {
//     "type": "VaultDeposit",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
//   },
//   {
//     "type": "MintAndVault",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
//   },
//   {
//     "type": "Split",
//     "attrs": [
//       {
//         "key": "to",
//         "value": "g1vhe26dp7ad8eu6gx9dwk7gdmaawkj3ell8tx5h"
//       },
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
//   },
//   {
//     "type": "VaultDeposit",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
//   },
//   {
//     "type": "MintAndVault",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
//   },
//   {
//     "type": "Closed",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/pamm"
//   },
//   {
//     "type": "BudgetFrozen",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
//   },
//   {
//     "type": "VaultWithdraw",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
//   },
//   {
//     "type": "VaultWithdraw",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
//   },
//   {
//     "type": "VaultPositionClosed",
//     "attrs": [
//       {
//         "key": "marketId",
//         "value": "3e7f85bc2b0352c7d53398fee702590295589f25851e4a9c1c69b6a9c70a943a"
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
//     "pkg_path": "gno.land/r/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/router"
//   }
// ]
