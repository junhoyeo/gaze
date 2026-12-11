package math

import (
	"testing"

	"gno.land/p/onbloc/uint256/v0"
)

func TestMulDiv(t *testing.T) {
	if got := MulDiv(I64(10), I64(3), I64(4)).String(); got != "7" {
		t.Fatalf("muldiv: %s", got)
	}
	if got := MulDiv(I64(0), I64(3), I64(4)).String(); got != "0" {
		t.Fatalf("zero numerator: %s", got)
	}
	if got := MulDiv(I64(10), I64(3), I64(0)).String(); got != "0" {
		t.Fatalf("zero denominator: %s", got)
	}
	// A product that overflows 256 bits must still divide exactly when the
	// quotient fits.
	max := new(uint256.Uint).SetAllOne()
	// The product overflows 256 bits while the quotient fits.
	want := new(uint256.Uint).Rsh(max, 1)
	if got := MulDiv(max, I64(4), I64(8)); !got.Eq(want) {
		t.Fatalf("wide muldiv: %s, want %s", got.String(), want.String())
	}
}

func TestMulDivUp(t *testing.T) {
	expectPanic(t, "zero divisor", func() { MulDivUp(I64(1), I64(1), I64(0)) })
	if got := MulDivUp(I64(10), I64(3), I64(4)).String(); got != "8" {
		t.Fatalf("muldivup rounding: %s", got)
	}
	if got := MulDivUp(I64(8), I64(3), I64(4)).String(); got != "6" {
		t.Fatalf("muldivup exact: %s", got)
	}
	if got := MulDivUp(I64(0), I64(3), I64(4)).String(); got != "0" {
		t.Fatalf("muldivup zero numerator: %s", got)
	}
	if got := MulDivUp(I64(1), I64(1), I64(4)).String(); got != "1" {
		t.Fatalf("muldivup smallest unit: %s", got)
	}
}

func TestMulDivOrZero(t *testing.T) {
	max := new(uint256.Uint).SetAllOne()
	if !MulDivOrZero(max, max, I64(1)).IsZero() {
		t.Fatal("overflowing product should degrade to zero")
	}
	if MulDivOrZero(I64(100), I64(2), I64(4)).String() != "50" {
		t.Fatal("ordinary product failed")
	}
}

func TestSqrtExactSquares(t *testing.T) {
	for _, n := range []int64{1, 4, 9, 100, 10_000, 1_000_000} {
		got := Sqrt(I64(n * n))
		if got.String() != I64(n).String() {
			t.Fatalf("sqrt(%d^2) = %s", n, got.String())
		}
	}
	if got := Sqrt(uint256.Zero()).String(); got != "0" {
		t.Fatalf("sqrt(0): %s", got)
	}
}

func TestSqrtFloor(t *testing.T) {
	cases := map[int64]int64{2: 1, 3: 1, 8: 2, 15: 3, 24: 4, 99: 9}
	for input, want := range cases {
		if got := Sqrt(I64(input)).String(); got != I64(want).String() {
			t.Fatalf("sqrt(%d) = %s, want %d", input, got, want)
		}
	}
}

func TestSqrtLarge(t *testing.T) {
	hundred := ParseDecimal("1" + "00000000000000000000000000000000000000000000000")
	root := Sqrt(hundred)
	// sqrt(1e50) is irrational, so the result is its floor.
	if root.String() != "316227766016837933199889" {
		t.Fatalf("sqrt(1e50): %s", root.String())
	}
	if new(uint256.Uint).Mul(root, root).Gt(hundred) {
		t.Fatal("root squared exceeds the input")
	}
}

func TestCheckedArithmeticPanics(t *testing.T) {
	max := new(uint256.Uint).SetAllOne()
	expectPanic(t, "add overflow", func() { Add(max, uint256.One()) })
	expectPanic(t, "sub underflow", func() { Sub(uint256.Zero(), uint256.One()) })
	expectPanic(t, "mul overflow", func() { Mul(max, I64(2)) })
	expectPanic(t, "div by zero", func() { Div(uint256.One(), uint256.Zero()) })
}

func expectPanic(t *testing.T, label string, fn func()) {
	t.Helper()
	defer func() {
		if r := recover(); r == nil {
			t.Fatalf("%s: expected panic", label)
		}
	}()
	fn()
}

func TestSubOrZero(t *testing.T) {
	if got := SubOrZero(I64(5), I64(9)).String(); got != "0" {
		t.Fatalf("clamped subtraction: %s", got)
	}
	if got := SubOrZero(I64(9), I64(5)).String(); got != "4" {
		t.Fatalf("ordinary subtraction: %s", got)
	}
}

func TestMulBps(t *testing.T) {
	if got := MulBps(I64(1_000_000), I64(30)).String(); got != "3000" {
		t.Fatalf("mul bps: %s", got)
	}
	if got := MulBps(I64(1_000_000), I64(10_000)).String(); got != "1000000" {
		t.Fatalf("full bps: %s", got)
	}
}

func TestMinMaxHelpers(t *testing.T) {
	if MinInt64(3, 5) != 3 || MaxInt64(3, 5) != 5 {
		t.Fatal("int64 helpers")
	}
	if ClampInt64(120, 1, 100) != 100 || ClampInt64(-5, 0, 10) != 0 {
		t.Fatal("clamp")
	}
	if Min(I64(4), I64(7)).String() != "4" || Max(I64(4), I64(7)).String() != "7" {
		t.Fatal("uint helpers")
	}
	if AbsDiff(I64(9), I64(4)).String() != "5" || AbsDiff(I64(4), I64(9)).String() != "5" {
		t.Fatal("absolute difference")
	}
}

func TestToInt64Guard(t *testing.T) {
	if ToInt64(I64(42)) != 42 {
		t.Fatal("ordinary conversion")
	}
	expectPanic(t, "range guard", func() {
		ToInt64(ParseDecimal("9223372036854775808"))
	})
}

// The expected values were calculated independently with arbitrary-precision
// integer arithmetic. Both odd and even divisors require a full-width product.
func TestMulDivWideReferenceValues(t *testing.T) {
	const two200 = "1606938044258990275541962092341162602522202993782792835301376"
	const max = "115792089237316195423570985008687907853269984665640564039457584007913129639935"
	cases := []struct {
		a, b, divisor, floor, ceiling string
	}{
		// n² / (n + 1) = n - 1, remainder 1. Subtracting the remainder
		// borrows from the high product limb when n is 2^200.
		{
			two200, two200,
			"1606938044258990275541962092341162602522202993782792835301377",
			"1606938044258990275541962092341162602522202993782792835301375",
			two200,
		},
		{max, max, max, max, max},
		{
			"57896044618658097711785492504343953926634992332820282019728792003956564820091",
			"1000000000000000000000000000000",
			"10000000000000000000000000000000",
			"5789604461865809771178549250434395392663499233282028201972879200395656482009",
			"5789604461865809771178549250434395392663499233282028201972879200395656482010",
		},
		{
			"26959946667150639794667015087019630673637144422540572481103610249233",
			"340282366920938463463374607431768211487",
			"1461501637330902918203684832716283019655932542978",
			"6277101735386680763835789423207666416674204510740440678400",
			"6277101735386680763835789423207666416674204510740440678401",
		},
		{
			"16315010321254829812765524125660886129324758132193751550297898968999365807526",
			"38071700212132928984617471697139010434031761762040461697011854247010448816942",
			"38071700212132928984617471697139010434031761762040461697011854247010448816943",
			"16315010321254829812765524125660886129324758132193751550297898968999365807525",
			"16315010321254829812765524125660886129324758132193751550297898968999365807526",
		},
	}
	for i, tc := range cases {
		a, b, divisor := ParseDecimal(tc.a), ParseDecimal(tc.b), ParseDecimal(tc.divisor)
		if got := MulDiv(a, b, divisor).String(); got != tc.floor {
			t.Fatalf("case %d floor %s, want %s", i, got, tc.floor)
		}
		if got := MulDiv(b, a, divisor).String(); got != tc.floor {
			t.Fatalf("case %d reversed operands %s, want %s", i, got, tc.floor)
		}
		if got := MulDivUp(a, b, divisor).String(); got != tc.ceiling {
			t.Fatalf("case %d ceiling %s, want %s", i, got, tc.ceiling)
		}
		if a.String() != tc.a || b.String() != tc.b || divisor.String() != tc.divisor {
			t.Fatalf("case %d mutated an input", i)
		}
	}
}

func TestMulDivRejectsAnUnrepresentableQuotient(t *testing.T) {
	max := new(uint256.Uint).SetAllOne()
	expectPanic(t, "wide quotient overflow", func() {
		MulDiv(max, max, uint256.One())
	})
	// The floor fits while rounding upward exceeds the type's maximum.
	a := Sub(max, uint256.One())
	expectPanic(t, "rounded quotient overflow", func() {
		MulDivUp(a, a, Sub(a, uint256.One()))
	})
}
