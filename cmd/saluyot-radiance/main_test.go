package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRender(t *testing.T) {
	tpl := "server:\n  port: PORT\nmodels:\n  nano:\n    tp: 1\n    kv-cache-dtype: fp8\n"
	refConf, refDevices, refHIP, err := render(tpl, "reference", "18400")
	if err != nil || refDevices != "GPU-"+ref || refHIP != "0" {
		t.Fatalf("reference render: %q %q %v", refDevices, refHIP, err)
	}
	dual, dualDevices, dualHIP, err := render(tpl, "dual", "18400")
	if err != nil || dualDevices != "GPU-"+nitro+",GPU-"+ref || dualHIP != "0,1" || dual != strings.Replace(refConf, "tp: 1", "tp: 2", 1) {
		t.Fatalf("dual render: %q %q %q %v", dual, dualDevices, dualHIP, err)
	}
	for _, pair := range [][2]string{{"stale", "18400"}, {"nitro", "18121\nserver:"}} {
		if _, _, _, err := render(tpl, pair[0], pair[1]); err == nil {
			t.Errorf("accepted invalid inputs %v", pair)
		}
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
	write("card1", "unique_id", ref)
	write("card2", "unique_id", nitro)
	write("card1", "mem_info_vram_used", "15")
	write("card2", "mem_info_vram_used", "15")
	if err := checkCards(root); err != nil {
		t.Fatal(err)
	}
	write("card1", "unique_id", nitro)
	if err := checkCards(root); err == nil {
		t.Fatal("accepted a changed card identity")
	}
	write("card1", "unique_id", ref)
	write("card2", "mem_info_vram_used", "1073741825")
	if err := checkCards(root); err == nil {
		t.Fatal("accepted a busy GPU")
	}
	write("card2", "mem_info_vram_used", "invalid")
	if err := checkCards(root); err == nil {
		t.Fatal("accepted invalid telemetry")
	}
}
