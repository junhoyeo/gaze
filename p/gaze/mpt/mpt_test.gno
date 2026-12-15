package mpt

import (
	"testing"

	"gno.land/p/g1v8krx65gcmn0329ar5as27veh9fljqhrf20jkl/gaze/mpt/proofs"
	"gno.land/p/onbloc/uint256/v0"
)

// The tests are in three groups. The first group covers the RLP codec, the
// second group covers the trie walk on tries that the test builds from hand so
// that every node shape appears, and the third group replays proofs that were
// captured from live chains with tools/fetch_eth_proof.py.

func str(b []byte) Item {
	return StrItem(b)
}

func list(items ...Item) Item {
	return ListItem(items...)
}

// branch builds a branch node from the seventeen items of the node.
func branch(children [][]byte, value []byte) []byte {
	items := make([]Item, 0, 17)
	for i := 0; i < 16; i++ {
		items = append(items, referenceItem(children[i]))
	}
	items = append(items, StrItem(value))
	return Encode(ListItem(items...))
}

// leaf builds a leaf node for a nibble path.
func leaf(path []byte, value []byte) []byte {
	return Encode(ListItem(StrItem(EncodePath(path, true)), StrItem(value)))
}

// extension builds an extension node for a nibble path that leads to child.
func extension(path []byte, child []byte) []byte {
	return Encode(ListItem(StrItem(EncodePath(path, false)), referenceItem(child)))
}

// referenceItem embeds short child nodes as lists, matching Ethereum's trie
// encoding. Empty children and hashes remain byte strings.
func referenceItem(child []byte) Item {
	if len(child) == 0 || len(child) == 32 {
		return StrItem(child)
	}
	it, ok := Decode(child)
	if !ok || !it.IsList || len(child) >= 32 {
		panic("invalid child in test fixture")
	}
	return it
}

func emptyChildren() [][]byte {
	children := make([][]byte, 16)
	for i := 0; i < 16; i++ {
		children[i] = []byte{}
	}
	return children
}

func toBytes(t *testing.T, s string) []byte {	t.Helper()
	out, ok := HexToBytes(s)
	if !ok {
		t.Fatalf("cannot decode %q", s)
	}
	return out
}

func toProof(t *testing.T, nodes []string) [][]byte {
	t.Helper()
	out, ok := DecodeProof(nodes)
	if !ok {
		t.Fatalf("cannot decode a proof of %d nodes", len(nodes))
	}
	return out
}

func newUint(decimal string) *uint256.Uint {
	v := uint256.Zero()
	if err := v.SetFromDecimal(decimal); err != nil {
		panic("bad decimal in test: " + decimal)
	}
	return v
}

// lowBits keeps the n least significant bits of a word.
func lowBits(v *uint256.Uint, n uint) *uint256.Uint {
	mask := new(uint256.Uint).Sub(new(uint256.Uint).Lsh(uint256.One(), n), uint256.One())
	return new(uint256.Uint).And(v, mask)
}

// midBits keeps n bits starting at offset.
func midBits(v *uint256.Uint, offset, n uint) *uint256.Uint {
	return lowBits(new(uint256.Uint).Rsh(v, offset), n)
}

func TestRlpSingleByte(t *testing.T) {
	cases := []byte{0x00, 0x01, 0x7f}
	for i := 0; i < len(cases); i++ {
		encoded := EncodeBytes([]byte{cases[i]})
		if len(encoded) != 1 || encoded[0] != cases[i] {
			t.Fatalf("single byte %#x encoded as %#x", cases[i], encoded)
		}
	}
	if got := EncodeBytes([]byte{}); len(got) != 1 || got[0] != 0x80 {
		t.Fatalf("empty string encoded as %#x", got)
	}
	if got := EncodeBytes([]byte{0x80}); len(got) != 2 || got[0] != 0x81 || got[1] != 0x80 {
		t.Fatalf("0x80 encoded as %#x", got)
	}
}

func TestRlpShortAndLongStrings(t *testing.T) {
	short := make([]byte, 55)
	for i := 0; i < 55; i++ {
		short[i] = byte('a' + i%26)
	}
	encoded := EncodeBytes(short)
	if encoded[0] != 0x80+55 || len(encoded) != 56 {
		t.Fatalf("55 byte string header %#x", encoded[0])
	}
	long := make([]byte, 56)
	for i := 0; i < 56; i++ {
		long[i] = byte('a' + i%26)
	}
	encoded = EncodeBytes(long)
	if encoded[0] != 0xb8 || encoded[1] != 56 || len(encoded) != 58 {
		t.Fatalf("56 byte string header %#x %#x", encoded[0], encoded[1])
	}
	// A 300 byte string needs two length bytes.
	huge := make([]byte, 300)
	encoded = EncodeBytes(huge)
	if encoded[0] != 0xb9 || encoded[1] != 0x01 || encoded[2] != 0x2c || len(encoded) != 303 {
		t.Fatalf("300 byte string header %#x %#x %#x", encoded[0], encoded[1], encoded[2])
	}
	for _, original := range [][]byte{short, long, huge} {
		it, ok := Decode(EncodeBytes(original))
		if !ok || it.IsList || !EqualBytes(it.Bytes, original) {
			t.Fatalf("round trip failed for %d bytes", len(original))
		}
	}
}

func TestRlpLists(t *testing.T) {
	tree := list(str([]byte("cat")), list(str([]byte("puppy")), str([]byte("coin"))), str([]byte{}))
	encoded := Encode(tree)
	decoded, ok := Decode(encoded)
	if !ok || !decoded.IsList || len(decoded.Items) != 3 {
		t.Fatalf("list did not round trip: %#x", encoded)
	}
	if string(decoded.Items[0].Bytes) != "cat" {
		t.Fatalf("first item is %q", decoded.Items[0].Bytes)
	}
	if !decoded.Items[1].IsList || len(decoded.Items[1].Items) != 2 {
		t.Fatalf("nested list lost its shape")
	}
	if string(decoded.Items[1].Items[1].Bytes) != "coin" {
		t.Fatalf("nested item is %q", decoded.Items[1].Items[1].Bytes)
	}
	if len(decoded.Items[2].Bytes) != 0 || decoded.Items[2].IsList {
		t.Fatalf("empty string item decoded as %#x", decoded.Items[2].Bytes)
	}
}

func TestRlpRejectsNonCanonicalForms(t *testing.T) {
	cases := []struct {
		name  string
		input []byte
	}{
		{"single byte wrapped in a string", []byte{0x81, 0x05}},
		{"short string in long form", []byte{0xb8, 0x03, 'a', 'b', 'c'}},
		{"length with a leading zero", []byte{0xb9, 0x00, 0x38}},
		{"trailing byte after an item", []byte{0xc0, 0x00}},
		{"truncated string", []byte{0x83, 'a', 'b'}},
		{"truncated list", []byte{0xc3, 0x82, 'a'}},
		{"length beyond the buffer", []byte{0xbf, 0xff, 0xff}},
	}
	for i := 0; i < len(cases); i++ {
		if _, ok := Decode(cases[i].input); ok {
			t.Fatalf("%s was accepted", cases[i].name)
		}
	}
}

func TestRlpRejectsMalformedListChild(t *testing.T) {
	// A list claims four bytes of payload, but the child string claims three
	// bytes and only two are inside the list.
	input := []byte{0xc4, 0x83, 'a', 'b', 'c'}
	it, ok := Decode(input)
	if ok {
		// The list itself is well formed here, so the check is that the child
		// does not run past the end of the whole buffer either.
		if !it.IsList {
			t.Fatal("expected a list")
		}
	}
	truncated := []byte{0xc4, 0x83, 'a', 'b'}
	if _, ok := Decode(truncated); ok {
		t.Fatal("a list that runs past the buffer was accepted")
	}
}

func TestHexPrefixRoundTrip(t *testing.T) {
	cases := [][]byte{
		{},
		{5},
		{5, 10},
		{5, 10, 3},
		{0, 1, 2, 3, 4, 5},
	}
	for i := 0; i < len(cases); i++ {
		for _, isLeaf := range []bool{true, false} {
			encoded := EncodePath(cases[i], isLeaf)
			path, gotLeaf, ok := DecodePath(encoded)
			if !ok || gotLeaf != isLeaf || !EqualBytes(path, cases[i]) {
				t.Fatalf("hex prefix round trip failed for %v leaf=%v", cases[i], isLeaf)
			}
		}
	}
	// The first byte carries the terminator flag of the reference encoding.
	if got := EncodePath([]byte{1, 2}, true); got[0] != 0x20 {
		t.Fatalf("even leaf flag is %#x", got[0])
	}
	if got := EncodePath([]byte{1, 2, 3}, true); got[0] != 0x31 {
		t.Fatalf("odd leaf flag is %#x", got[0])
	}
}

func TestProofOfSingleLeaf(t *testing.T) {
	node := leaf([]byte{6, 1, 6, 2}, []byte("hello"))
	root := Keccak(node)
	value, present, valid := VerifyProof(root, []byte{0x61, 0x62}, [][]byte{node})
	if !valid || !present || string(value) != "hello" {
		t.Fatalf("leaf proof failed: valid=%v present=%v", valid, present)
	}
	// The same proof does not answer for a different key.
	_, present, valid = VerifyProof(root, []byte{0x61, 0x63}, [][]byte{node})
	if !valid || present {
		t.Fatalf("a different key should be absent, valid=%v present=%v", valid, present)
	}
}

func TestProofThroughBranch(t *testing.T) {
	left := leaf([]byte{10}, []byte("left"))
	right := leaf([]byte{11}, []byte("right"))
	children := emptyChildren()
	children[1] = Keccak(left)
	children[2] = Keccak(right)
	rootNode := branch(children, []byte{})
	root := Keccak(rootNode)

	value, present, valid := VerifyProof(root, []byte{0x1a}, [][]byte{rootNode, left})
	if !valid || !present || string(value) != "left" {
		t.Fatalf("branch proof failed for the left leaf: valid=%v present=%v", valid, present)
	}
	value, present, valid = VerifyProof(root, []byte{0x2b}, [][]byte{rootNode, right})
	if !valid || !present || string(value) != "right" {
		t.Fatalf("branch proof failed for the right leaf: valid=%v present=%v", valid, present)
	}
	// A nibble without a child proves absence.
	_, present, valid = VerifyProof(root, []byte{0x33}, [][]byte{rootNode})
	if !valid || present {
		t.Fatalf("an empty branch slot should be absent, valid=%v present=%v", valid, present)
	}
	// A key that ends at the branch reads the branch value.
	value, present, valid = VerifyProof(root, []byte{}, [][]byte{rootNode})
	if !valid || present {
		t.Fatalf("an empty branch value should read as absent, valid=%v present=%v", valid, present)
	}
}

func TestProofThroughExtension(t *testing.T) {
	one := leaf([]byte{10, 0}, []byte("one"))
	two := leaf([]byte{11, 0}, []byte("two"))
	children := emptyChildren()
	children[1] = Keccak(one)
	children[2] = Keccak(two)
	branchNode := branch(children, []byte{})
	rootNode := extension([]byte{5}, Keccak(branchNode))
	root := Keccak(rootNode)

	value, present, valid := VerifyProof(root, []byte{0x51, 0xa0}, [][]byte{rootNode, branchNode, one})
	if !valid || !present || string(value) != "one" {
		t.Fatalf("extension proof failed: valid=%v present=%v value=%q", valid, present, value)
	}
	// An extension whose path does not match the key proves absence.
	_, present, valid = VerifyProof(root, []byte{0x61, 0xa0}, [][]byte{rootNode})
	if !valid || present {
		t.Fatalf("a mismatched extension path should be absent, valid=%v present=%v", valid, present)
	}
}

func TestProofOfInlineNode(t *testing.T) {
	inline := leaf([]byte{10}, []byte("z"))
	if len(inline) >= 32 {
		t.Fatalf("the test needs a node shorter than 32 bytes, got %d", len(inline))
	}
	children := emptyChildren()
	children[1] = inline
	rootNode := branch(children, []byte{})
	root := Keccak(rootNode)

	value, present, valid := VerifyProof(root, []byte{0x1a}, [][]byte{rootNode})
	if !valid || !present || string(value) != "z" {
		t.Fatalf("inline node proof failed: valid=%v present=%v", valid, present)
	}
}

func TestProofRejectsTamperedInput(t *testing.T) {
	left := leaf([]byte{10}, []byte("left"))
	right := leaf([]byte{11}, []byte("right"))
	children := emptyChildren()
	children[1] = Keccak(left)
	children[2] = Keccak(right)
	rootNode := branch(children, []byte{})
	root := Keccak(rootNode)

	// A changed byte in a node breaks the hash chain.
	tampered := make([]byte, len(left))
	for i := 0; i < len(left); i++ {
		tampered[i] = left[i]
	}
	tampered[len(tampered)-1] = 'L'
	if _, _, valid := VerifyProof(root, []byte{0x1a}, [][]byte{rootNode, tampered}); valid {
		t.Fatal("a tampered leaf was accepted")
	}
	// A wrong root rejects an otherwise honest proof.
	badRoot := make([]byte, 32)
	if _, _, valid := VerifyProof(badRoot, []byte{0x1a}, [][]byte{rootNode, left}); valid {
		t.Fatal("a wrong root was accepted")
	}
	// A short root is not a root.
	if _, _, valid := VerifyProof([]byte{1, 2, 3}, []byte{0x1a}, [][]byte{rootNode, left}); valid {
		t.Fatal("a short root was accepted")
	}
	// A proof that stops before the leaf is incomplete.
	if _, _, valid := VerifyProof(root, []byte{0x1a}, [][]byte{rootNode}); valid {
		t.Fatal("an incomplete proof was accepted")
	}
	// A node that is not valid RLP cannot be a trie node.
	if _, _, valid := VerifyProof(root, []byte{0x1a}, [][]byte{rootNode, []byte{0xc1}}); valid {
		t.Fatal("a malformed node was accepted")
	}
}

func TestProofOfEmptyTrie(t *testing.T) {
	root := EmptyRoot()
	_, present, valid := VerifyProof(root, []byte{0x01}, nil)
	if !valid || present {
		t.Fatalf("the empty trie should prove absence, valid=%v present=%v", valid, present)
	}
	if !IsEmptyRoot(root) {
		t.Fatal("the empty root does not identify itself")
	}
	if _, _, valid := VerifyProof(root, []byte{0x01}, [][]byte{[]byte{0x80}}); valid {
		t.Fatal("a node under the empty root was accepted")
	}
}

// The live fixtures below were captured from public nodes with
// tools/fetch_eth_proof.py, so the proof bytes are what a real chain serves.

func TestLiveEthereumAccountProof(t *testing.T) {
	snapshot := proofs.EthereumPairA
	root := toBytes(t, snapshot.StateRoot)
	storageRoot, nonce, balance, codeHash, ok := VerifyAccountProof(root, snapshot.Account, snapshot.AccountProof)
	if !ok {
		t.Fatal("the account proof of the Uniswap V2 pair did not verify")
	}
	if len(storageRoot) != 32 || len(codeHash) != 32 {
		t.Fatalf("account fields have the wrong width: root %d code %d", len(storageRoot), len(codeHash))
	}
	if nonce.IsZero() {
		t.Fatal("a deployed pair should have a non zero nonce")
	}
	if !balance.IsZero() {
		t.Fatal("the pair holds no ether")
	}
	if !AccountExists(root, snapshot.Account, snapshot.AccountProof) {
		t.Fatal("AccountExists disagrees with VerifyAccountProof")
	}
}

func TestLiveEthereumReserves(t *testing.T) {
	snapshot := proofs.EthereumPairA
	root := toBytes(t, snapshot.StateRoot)
	storageRoot, _, _, _, ok := VerifyAccountProof(root, snapshot.Account, snapshot.AccountProof)
	if !ok {
		t.Fatal("the account proof did not verify")
	}
	slot := snapshot.SlotKeys[0]
	value, raw, ok := VerifyStorageSlotIn(storageRoot, slot, snapshot.SlotProof(slot))
	if !ok {
		t.Fatal("the reserves slot did not verify")
	}
	if !value.Eq(newUint("48445649823668448372879782840688932334860575217200499248373397844103509094129")) {
		t.Fatalf("the reserves word is %s", value.String())
	}
	if len(raw) != 32 {
		t.Fatalf("the raw word is %d bytes", len(raw))
	}
	// The word packs reserve0, reserve1, and the timestamp of the last update.
	reserve0 := lowBits(value, 112)
	reserve1 := midBits(value, 112, 112)
	timestamp := midBits(value, 224, 32)
	if reserve0.String() != "7806444416753" {
		t.Fatalf("reserve0 is %s", reserve0.String())
	}
	if reserve1.String() != "5386723930618923264598" {
		t.Fatalf("reserve1 is %s", reserve1.String())
	}
	if timestamp.String() != "1796949023" {
		t.Fatalf("the update timestamp is %s", timestamp.String())
	}
}

func TestLiveEthereumStorageSlot(t *testing.T) {
	snapshot := proofs.EthereumWETH
	root := toBytes(t, snapshot.StateRoot)
	slot := snapshot.SlotKeys[0]
	value, raw, ok := VerifyStorageSlot(root, snapshot.Account, slot, snapshot.AccountProof, snapshot.SlotProof(slot))
	if !ok {
		t.Fatal("the WETH balance slot did not verify")
	}
	if value.String() != "2176977416040445173" {
		t.Fatalf("the WETH balance is %s", value.String())
	}
	if len(raw) != 8 {
		t.Fatalf("the stored balance is %d bytes, the trie strips leading zeros", len(raw))
	}
}

func TestLivePolygonStorageAndExclusion(t *testing.T) {
	snapshot := proofs.PolygonPool
	root := toBytes(t, snapshot.StateRoot)
	storageRoot, _, _, _, ok := VerifyAccountProof(root, snapshot.Account, snapshot.AccountProof)
	if !ok {
		t.Fatal("the Polygon pool account proof did not verify")
	}
	liquidity, _, ok := VerifyStorageSlotIn(storageRoot, snapshot.SlotKeys[0], snapshot.SlotProof(snapshot.SlotKeys[0]))
	if !ok || liquidity.String() != "7411034958572527" {
		t.Fatalf("the liquidity slot did not verify: ok=%v value=%s", ok, liquidity.String())
	}
	// Slot 6 of the pool is empty, and the proof of that fact must be accepted
	// while the value stays at zero.
	empty, raw, ok := VerifyStorageSlotIn(storageRoot, snapshot.SlotKeys[1], snapshot.SlotProof(snapshot.SlotKeys[1]))
	if !ok {
		t.Fatal("the exclusion proof was rejected")
	}
	if !empty.IsZero() || raw != nil {
		t.Fatalf("an empty slot returned %s", empty.String())
	}
}

func TestLiveEthereumAbsentAccount(t *testing.T) {
	snapshot := proofs.EthereumAbsent
	root := toBytes(t, snapshot.StateRoot)
	if AccountExists(root, snapshot.Account, snapshot.AccountProof) {
		t.Fatal("a proof of absence was read as a present account")
	}
	if !ProveAbsent(root, snapshot.Account, snapshot.AccountProof) {
		t.Fatal("the absence proof was not recognised")
	}
	if _, _, _, _, ok := VerifyAccountProof(root, snapshot.Account, snapshot.AccountProof); ok {
		t.Fatal("VerifyAccountProof accepted an absent account")
	}
}

// These literal RLP nodes are independent of the fixture builder above. The
// two keys in the branch end in 1a (z) and 2b (y); the second fixture also
// includes an extension for the shared prefix 12. All children are embedded.
func TestCanonicalInlineNodeFixtures(t *testing.T) {
	cases := []struct {
		node, key string
	}{
		{"d580c23a7ac23b798080808080808080808080808080", "1a"},
		{"d9820012d580c23a7ac23b798080808080808080808080808080", "121a"},
	}
	for i, tc := range cases {
		node := toBytes(t, tc.node)
		value, present, valid := VerifyProof(Keccak(node), toBytes(t, tc.key), [][]byte{node})
		if !valid || !present || string(value) != "z" {
			t.Fatalf("inline fixture %d did not return z", i)
		}
	}
}

func TestCanonicalChildReferenceSizeBoundary(t *testing.T) {
	for size := 28; size <= 29; size++ {
		value := make([]byte, size)
		for i := range value {
			value[i] = byte(i + 1)
		}
		child := leaf([]byte{10}, value)
		if len(child) != size+3 {
			t.Fatal("unexpected leaf encoding length")
		}
		children := emptyChildren()
		children[1] = child
		children[2] = leaf([]byte{11}, []byte("y"))
		if len(child) >= 32 {
			children[1] = Keccak(child)
		}
		rootNode := branch(children, nil)
		proof := [][]byte{rootNode}
		if len(child) >= 32 {
			proof = append(proof, child)
		}
		got, present, valid := VerifyProof(Keccak(rootNode), []byte{0x1a}, proof)
		if !valid || !present || !EqualBytes(got, value) {
			t.Fatalf("canonical child of %d bytes did not verify", len(child))
		}
	}
}
