package property

import "testing"

// A wrong mapping would make the gate random or ignore a reproduction seed.
func TestSeedMapsTheConvention(t *testing.T) {
	cases := map[string]uint64{"": GateSeed, "random": 0, "42": 42}
	for value, want := range cases {
		got, err := Seed(value)
		if err != nil || got != want {
			t.Errorf("Seed(%q) = %d, %v; want %d", value, got, err, want)
		}
	}
	for _, value := range []string{"0", "-1", "seed", "1.5"} {
		if _, err := Seed(value); err == nil {
			t.Errorf("Seed(%q) accepted", value)
		}
	}
}
