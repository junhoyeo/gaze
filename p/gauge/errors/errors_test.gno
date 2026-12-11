package errors

import "testing"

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
