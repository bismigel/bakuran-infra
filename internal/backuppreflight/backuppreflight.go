// Package backuppreflight checks that a backup's temporary files fit without crossing the root filesystem's reserve.
package backuppreflight

import (
	"flag"
	"fmt"
	"io"
	"io/fs"
	"path/filepath"
	"syscall"
)

const (
	PhaseStart   = "start"
	PhaseArchive = "archive"
)

// Options describes one preflight phase. Percentages apply to the root filesystem's total bytes.
type Options struct {
	Phase          string
	Root           string
	Stage          string
	MinimumPercent uint64
	ReservePercent uint64
}

// Measurer supplies filesystem measurements. Tests replace it to prove both refusal directions.
type Measurer interface {
	Root(path string) (total, available uint64, err error)
	Stage(path string) (bytes uint64, err error)
}

// System measures the live host with stdlib-only Linux interfaces.
type System struct{}

// Root returns total and available bytes for the filesystem containing path.
func (System) Root(path string) (uint64, uint64, error) {
	var stat syscall.Statfs_t
	if err := syscall.Statfs(path, &stat); err != nil {
		return 0, 0, err
	}
	if stat.Bsize <= 0 {
		return 0, 0, fmt.Errorf("invalid filesystem block size %d", stat.Bsize)
	}
	blockSize := uint64(stat.Bsize)
	return uint64(stat.Blocks) * blockSize, uint64(stat.Bavail) * blockSize, nil
}

// Stage returns logical regular-file bytes. Tar must read these bytes; the reserve covers block rounding and tar/age overhead.
func (System) Stage(root string) (uint64, error) {
	var total uint64
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if entry.IsDir() {
			return nil
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() || info.Size() < 0 {
			return nil
		}
		size := uint64(info.Size())
		if total > ^uint64(0)-size {
			return fmt.Errorf("stage size overflows uint64")
		}
		total += size
		return nil
	})
	return total, err
}

// Main parses the command line. The cmd entry point deliberately contains no policy.
func Main(args []string, stdout, stderr io.Writer, measurer Measurer) int {
	flags := flag.NewFlagSet("backup-preflight", flag.ContinueOnError)
	flags.SetOutput(stderr)
	phase := flags.String("phase", "", "preflight phase: start or archive")
	root := flags.String("root", "/", "filesystem root to measure")
	stage := flags.String("stage", "", "staged directory for the archive phase")
	minimum := flags.Uint64("minimum-percent", 30, "minimum root-free percentage for the start phase")
	reserve := flags.Uint64("reserve-percent", 12, "root percentage to preserve after archive creation")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if flags.NArg() != 0 {
		fmt.Fprintln(stderr, "backup-preflight: unexpected positional arguments")
		return 2
	}
	return Run(Options{
		Phase:          *phase,
		Root:           *root,
		Stage:          *stage,
		MinimumPercent: *minimum,
		ReservePercent: *reserve,
	}, measurer, stdout, stderr)
}

// Run evaluates one phase and returns 0 for allowed, 1 for refused or measurement failure, and 2 for invalid usage.
func Run(opts Options, measurer Measurer, stdout, stderr io.Writer) int {
	if opts.Root == "" {
		fmt.Fprintln(stderr, "backup-preflight: root is required")
		return 2
	}
	if opts.MinimumPercent > 100 || opts.ReservePercent > 100 {
		fmt.Fprintln(stderr, "backup-preflight: percentages must be between 0 and 100")
		return 2
	}
	if opts.Phase != PhaseStart && opts.Phase != PhaseArchive {
		fmt.Fprintf(stderr, "backup-preflight: unknown phase %q\n", opts.Phase)
		return 2
	}

	total, available, err := measurer.Root(opts.Root)
	if err != nil {
		fmt.Fprintf(stderr, "backup-preflight: measure root: %v\n", err)
		return 1
	}
	if total == 0 {
		fmt.Fprintln(stderr, "backup-preflight: root filesystem reports zero total bytes")
		return 1
	}

	switch opts.Phase {
	case PhaseStart:
		if opts.MinimumPercent == 0 {
			fmt.Fprintln(stderr, "backup-preflight: minimum-percent must be positive")
			return 2
		}
		required := percentOf(total, opts.MinimumPercent)
		return report(opts.Phase, opts.Root, total, available, required, stdout)
	case PhaseArchive:
		if opts.Stage == "" {
			fmt.Fprintln(stderr, "backup-preflight: stage is required for the archive phase")
			return 2
		}
		if opts.ReservePercent == 0 {
			fmt.Fprintln(stderr, "backup-preflight: reserve-percent must be positive")
			return 2
		}
		stageBytes, err := measurer.Stage(opts.Stage)
		if err != nil {
			fmt.Fprintf(stderr, "backup-preflight: measure stage: %v\n", err)
			return 1
		}
		reserve := percentOf(total, opts.ReservePercent)
		if stageBytes > ^uint64(0)-reserve {
			fmt.Fprintln(stderr, "backup-preflight: required bytes overflow uint64")
			return 1
		}
		required := stageBytes + reserve
		fmt.Fprintf(stdout, "backup-preflight: phase=archive stage=%s stage_bytes=%d reserve_bytes=%d\n", opts.Stage, stageBytes, reserve)
		return report(opts.Phase, opts.Root, total, available, required, stdout)
	}
	panic("unreachable")
}

func report(phase, root string, total, available, required uint64, stdout io.Writer) int {
	result := "ok"
	code := 0
	if available < required {
		result = "refused"
		code = 1
	}
	fmt.Fprintf(stdout, "backup-preflight: phase=%s root=%s total_bytes=%d available_bytes=%d required_bytes=%d result=%s\n",
		phase, root, total, available, required, result)
	return code
}

// percentOf avoids total*percent overflowing uint64.
func percentOf(total, percent uint64) uint64 {
	return (total/100)*percent + ((total%100)*percent)/100
}
