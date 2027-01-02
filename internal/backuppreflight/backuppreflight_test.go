package backuppreflight

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type fakeMeasurer struct {
	total, available, stage uint64
	rootErr, stageErr       error
	rootPath, stagePath     string
}

func (f *fakeMeasurer) Root(path string) (uint64, uint64, error) {
	f.rootPath = path
	return f.total, f.available, f.rootErr
}

func (f *fakeMeasurer) Stage(path string) (uint64, error) {
	f.stagePath = path
	return f.stage, f.stageErr
}

func TestStartAcceptsBoundaryAndRefusesBelowIt(t *testing.T) {
	for _, tc := range []struct {
		name      string
		available uint64
		wantCode  int
		want      string
	}{
		{name: "above", available: 301, wantCode: 0, want: "result=ok"},
		{name: "boundary", available: 300, wantCode: 0, want: "result=ok"},
		{name: "below", available: 299, wantCode: 1, want: "result=refused"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			measurer := &fakeMeasurer{total: 1000, available: tc.available}
			var stdout, stderr strings.Builder
			code := Run(Options{Phase: PhaseStart, Root: "/", MinimumPercent: 30}, measurer, &stdout, &stderr)
			if code != tc.wantCode || !strings.Contains(stdout.String(), tc.want) {
				t.Fatalf("code=%d want=%d stdout=%q stderr=%q", code, tc.wantCode, stdout.String(), stderr.String())
			}
			if !strings.Contains(stdout.String(), "required_bytes=300") {
				t.Fatalf("wrong requirement: %q", stdout.String())
			}
		})
	}
}

func TestArchiveAcceptsBoundaryAndRefusesBelowIt(t *testing.T) {
	for _, tc := range []struct {
		name      string
		available uint64
		wantCode  int
		want      string
	}{
		{name: "above", available: 221, wantCode: 0, want: "result=ok"},
		{name: "boundary", available: 220, wantCode: 0, want: "result=ok"},
		{name: "below", available: 219, wantCode: 1, want: "result=refused"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			measurer := &fakeMeasurer{total: 1000, available: tc.available, stage: 100}
			var stdout, stderr strings.Builder
			code := Run(Options{Phase: PhaseArchive, Root: "/", Stage: "/stage", ReservePercent: 12}, measurer, &stdout, &stderr)
			if code != tc.wantCode || !strings.Contains(stdout.String(), tc.want) {
				t.Fatalf("code=%d want=%d stdout=%q stderr=%q", code, tc.wantCode, stdout.String(), stderr.String())
			}
			for _, want := range []string{"stage_bytes=100", "reserve_bytes=120", "required_bytes=220"} {
				if !strings.Contains(stdout.String(), want) {
					t.Fatalf("output missing %q: %q", want, stdout.String())
				}
			}
			if measurer.stagePath != "/stage" {
				t.Fatalf("measured stage %q", measurer.stagePath)
			}
		})
	}
}

func TestFailuresAreNotSilent(t *testing.T) {
	for _, tc := range []struct {
		name     string
		opts     Options
		measurer *fakeMeasurer
		wantCode int
	}{
		{name: "phase", opts: Options{Phase: "other", Root: "/"}, measurer: &fakeMeasurer{total: 1000}, wantCode: 2},
		{name: "root required", opts: Options{Phase: PhaseStart}, measurer: &fakeMeasurer{total: 1000}, wantCode: 2},
		{name: "percentage", opts: Options{Phase: PhaseStart, Root: "/", MinimumPercent: 101}, measurer: &fakeMeasurer{total: 1000}, wantCode: 2},
		{name: "root error", opts: Options{Phase: PhaseStart, Root: "/", MinimumPercent: 30}, measurer: &fakeMeasurer{rootErr: errors.New("statfs failed")}, wantCode: 1},
		{name: "zero total", opts: Options{Phase: PhaseStart, Root: "/", MinimumPercent: 30}, measurer: &fakeMeasurer{}, wantCode: 1},
		{name: "stage required", opts: Options{Phase: PhaseArchive, Root: "/", ReservePercent: 12}, measurer: &fakeMeasurer{total: 1000}, wantCode: 2},
		{name: "stage error", opts: Options{Phase: PhaseArchive, Root: "/", Stage: "/gone", ReservePercent: 12}, measurer: &fakeMeasurer{total: 1000, stageErr: errors.New("walk failed")}, wantCode: 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var stdout, stderr strings.Builder
			if code := Run(tc.opts, tc.measurer, &stdout, &stderr); code != tc.wantCode {
				t.Fatalf("code=%d want=%d stdout=%q stderr=%q", code, tc.wantCode, stdout.String(), stderr.String())
			}
			if tc.wantCode != 0 && stderr.Len() == 0 {
				t.Fatal("failure produced no stderr")
			}
		})
	}
}

func TestSystemMeasuresRealFiles(t *testing.T) {
	root := t.TempDir()
	if err := os.Mkdir(filepath.Join(root, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	for name, size := range map[string]int{"a": 3, "sub/b": 5} {
		if err := os.WriteFile(filepath.Join(root, name), make([]byte, size), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	system := System{}
	stageBytes, err := system.Stage(root)
	if err != nil || stageBytes != 8 {
		t.Fatalf("stage bytes=%d err=%v, want 8", stageBytes, err)
	}
	total, available, err := system.Root(root)
	if err != nil || total == 0 || available == 0 {
		t.Fatalf("total=%d available=%d err=%v", total, available, err)
	}
}

func TestPercentOfRoundsLikeIntegerArithmetic(t *testing.T) {
	for _, tc := range []struct{ total, percent, want uint64 }{
		{total: 101, percent: 30, want: 30},
		{total: 199, percent: 30, want: 59},
		{total: 1000, percent: 12, want: 120},
	} {
		if got := percentOf(tc.total, tc.percent); got != tc.want {
			t.Fatalf("percentOf(%d, %d)=%d, want %d", tc.total, tc.percent, got, tc.want)
		}
	}
}
