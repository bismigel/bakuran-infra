package main

import (
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRender(t *testing.T) {
	tpl := "server:\n  port: PORT\nmodels:\n  mistral-5-nano:\n    max-model-len: MAX_MODEL_LEN\n    max-num-seqs: MAX_NUM_SEQS\n"
	want := map[string][2]string{
		"1m":   {"1048576", "1"},
		"2m":   {"1048576", "2"},
		"512k": {"524288", "2"},
		"262k": {"262144", "4"},
	}
	for opt, exp := range want {
		cfg, err := render(tpl, opt, "18400")
		if err != nil {
			t.Fatalf("render(%q): %v", opt, err)
		}
		if !strings.Contains(cfg, "port: 18400\n") ||
			!strings.Contains(cfg, "max-model-len: "+exp[0]+"\n") ||
			!strings.Contains(cfg, "max-num-seqs: "+exp[1]+"\n") {
			t.Fatalf("render(%q) unexpected config:\n%s", opt, cfg)
		}
	}
	for _, pair := range [][2]string{{"stale", "18400"}, {"2m", "18121\nserver:"}, {"1m", "80"}} {
		if _, err := render(tpl, pair[0], pair[1]); err == nil {
			t.Errorf("accepted invalid inputs %v", pair)
		}
	}
}

func TestVerifyFileSHA256(t *testing.T) {
	path := filepath.Join(t.TempDir(), "libr3d.so")
	payload := []byte("selector test payload")
	if err := os.WriteFile(path, payload, 0444); err != nil {
		t.Fatal(err)
	}
	wantSHA := fmt.Sprintf("%x", sha256.Sum256(payload))
	if err := verifyFileSHA256(path, int64(len(payload)), wantSHA); err != nil {
		t.Fatalf("rejected a verified file: %v", err)
	}
	if err := verifyFileSHA256(path, int64(len(payload)+1), wantSHA); err == nil {
		t.Fatal("accepted a wrong size")
	}
	if err := verifyFileSHA256(path, int64(len(payload)), strings.Repeat("0", 64)); err == nil {
		t.Fatal("accepted a wrong SHA-256")
	}
	if err := verifyFileSHA256(path+"-missing", int64(len(payload)), wantSHA); err == nil {
		t.Fatal("accepted a missing file")
	}
	if err := verifyFileSHA256(t.TempDir(), int64(len(payload)), wantSHA); err == nil {
		t.Fatal("accepted a directory")
	}
}

func TestCheckCardsFailsClosed(t *testing.T) {
	root := t.TempDir()
	write := func(card, name, value string) {
		t.Helper()
		dir := filepath.Join(root, card, "device")
		if err := os.MkdirAll(dir, 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, name), []byte(value), 0644); err != nil {
			t.Fatal(err)
		}
	}
	write("card1", "unique_id", refUID)
	write("card2", "unique_id", nitroUID)
	write("card1", "mem_info_vram_used", "15")
	write("card2", "mem_info_vram_used", "15")
	if err := checkCards(root, busyVRAMLimit); err != nil {
		t.Fatal(err)
	}
	write("card1", "unique_id", nitroUID)
	if err := checkCards(root, busyVRAMLimit); err == nil {
		t.Fatal("accepted a changed card identity")
	}
	write("card1", "unique_id", refUID)
	write("card2", "mem_info_vram_used", "2147483649")
	if err := checkCards(root, busyVRAMLimit); err == nil {
		t.Fatal("accepted a busy GPU")
	}
	write("card2", "mem_info_vram_used", "invalid")
	if err := checkCards(root, busyVRAMLimit); err == nil {
		t.Fatal("accepted invalid telemetry")
	}
}
