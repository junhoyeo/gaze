package errors

import (
	"crypto/bech32"
	"strings"
	"testing"

	"gno.land/p/nt/testutils/v0"
)

func TestFailAndCodeOf(cur realm, t *testing.T) {
	msg := ""
	func() {
		defer func() {
			if r := recover(); r != nil {
				msg = panicMessage(r)
			}
		}()
		Fail(Validation, "amount is zero")
	}()
	if msg != "gauge: VALIDATION amount is zero" {
		t.Fatalf("message: %s", msg)
	}
	if CodeOf(msg) != Validation {
		t.Fatalf("code: %s", CodeOf(msg))
	}
	if CodeOf("gauge: the market is closed") != "" {
		t.Fatalf("uncoded message: %s", CodeOf("gauge: the market is closed"))
	}
	if CodeOf("plain panic") != "" {
		t.Fatal("a message without the prefix carries a code")
	}
	if CodeOf("gauge: ") != "" {
		t.Fatal("an empty code was accepted")
	}
}

// panicMessage renders a recovered panic value as a string.
func panicMessage(r any) string {
	if err, ok := r.(error); ok {
		return err.Error()
	}
	if s, ok := r.(string); ok {
		return s
	}
	return "unknown panic"
}

func TestCodesAreDistinct(cur realm, t *testing.T) {
	codes := []string{Validation, State, Timing, Transfer, Liquidity, Slippage,
		Unauthorized, NotFound, Overflow, PriceImpact, WithdrawalTooSoon, Halted}
	seen := map[string]bool{}
	for _, code := range codes {
		if seen[code] {
			t.Fatalf("duplicate code: %s", code)
		}
		seen[code] = true
		if CodeOf("gauge: "+code+" detail") != code {
			t.Fatalf("round trip failed for %s", code)
		}
	}
}

func TestReceiverOrCaller(cur realm, t *testing.T) {
	alice, bob := testutils.TestAddress("alice"), testutils.TestAddress("bob")
	if ReceiverOrCaller("", alice) != alice || ReceiverOrCaller(alice, alice) != alice ||
		ReceiverOrCaller(bob, alice) != bob {
		t.Fatal("receiver selection changed the destination")
	}
	defer func() {
		if msg := panicMessage(recover()); msg != "gauge: VALIDATION invalid receiver address" {
			t.Fatalf("noncanonical receiver: %s", msg)
		}
	}()
	ReceiverOrCaller(address(strings.ToUpper(bob.String())), alice)
}

// RequireAddress accepts an address only in the form the chain writes it.
// address.IsValid also accepts the upper case spelling and the bech32m checksum
// of an account, and no address of a call ever equals either.
func TestRequireAddress(cur realm, t *testing.T) {
	alice := testutils.TestAddress("alice")
	RequireAddress("owner", alice)
	hrp, data, err := bech32.Decode(alice.String())
	if err != nil {
		t.Fatal(err)
	}
	bech32m, err := bech32.EncodeM(hrp, data)
	if err != nil {
		t.Fatal(err)
	}
	spellings := []address{address(strings.ToUpper(alice.String())), address(bech32m)}
	for _, spelling := range spellings {
		if !spelling.IsValid() {
			t.Fatalf("%s is not valid bech32, so it shows nothing", spelling.String())
		}
	}
	for _, addr := range append(spellings, "", "ugnot", "g1alice0000000000000000000000000000000000") {
		msg := ""
		func() {
			defer func() {
				if r := recover(); r != nil {
					msg = panicMessage(r)
				}
			}()
			RequireAddress("owner", addr)
		}()
		if msg != "gauge: VALIDATION invalid owner address" {
			t.Fatalf("%q: %q", addr.String(), msg)
		}
	}
}
