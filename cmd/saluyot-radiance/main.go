// Package main binds Saluyot's Radiance process launcher to verified GPU identities
// and guarantees clean container teardown + VRAM release before exiting.
package main

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	modelPath     = "/mnt/models/radiance-nano-2121/nemochonk-nano-heretic-iq3r-mtp-df2.rad"
	modelSize     = int64(47656536064)
	pluginPath    = "/mnt/models/radiance-nano-2121/heretic-plugin/mistrallarge5.so"
	pluginSize    = int64(6074128)
	kernelPath    = "/mnt/models/radiance-nano-2121/hardened-selector/libr3d.so"
	kernelSize    = int64(56880968)
	kernelSHA256  = "d53844adc264f161a20a1834aa0da304f2d2d0b9d749027a4a3417981db9214f"
	image         = "docker.io/stilldeadcode/radiance:2.12.0@sha256:492916619739d14bfa5fb972c5e6a87f0d8e0637e65044f7b3daf2873d4460e8"
	podmanRoot    = "/mnt/models/radiance-bench/containers"
	podmanRunroot = "/run/saluyot-radiance-bench"
	containerName = "saluyot-radiance"
	refUID        = "e00c6ee79ba6e5a3"
	nitroUID      = "252c560c6f8cf86b"
	busyVRAMLimit = uint64(2 << 30) // 2 GiB
	freeVRAMLimit = uint64(1 << 30) // 1 GiB
)

type optionSpec struct {
	maxModelLen string
	maxNumSeqs  string
}

var options = map[string]optionSpec{
	"1m":   {maxModelLen: "1048576", maxNumSeqs: "1"},
	"2m":   {maxModelLen: "1048576", maxNumSeqs: "2"},
	"512k": {maxModelLen: "524288", maxNumSeqs: "2"},
	"262k": {maxModelLen: "262144", maxNumSeqs: "4"},
}

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func readVRAMUsed(sysfs, card string) (uint64, error) {
	b, err := os.ReadFile(filepath.Join(sysfs, card, "device", "mem_info_vram_used"))
	if err != nil {
		return 0, err
	}
	return strconv.ParseUint(strings.TrimSpace(string(b)), 10, 64)
}

func checkCards(sysfs string, limit uint64) error {
	for card, want := range map[string]string{"card1": refUID, "card2": nitroUID} {
		dir := filepath.Join(sysfs, card, "device")
		id, err := os.ReadFile(filepath.Join(dir, "unique_id"))
		if err != nil || strings.TrimSpace(string(id)) != want {
			return fmt.Errorf("unexpected identity for %s; reconcile scheduler selectors before serving", card)
		}
		used, err := readVRAMUsed(sysfs, card)
		if err != nil || used > limit {
			return fmt.Errorf("%s is busy (%d bytes) or telemetry is invalid; refusing a second heavy workload", card, used)
		}
	}
	return nil
}

func verifyFileSHA256(path string, wantSize int64, wantSHA string) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() {
		return fmt.Errorf("%s is not a regular file", path)
	}
	if info.Size() != wantSize {
		return fmt.Errorf("%s has size %d, want %d", path, info.Size(), wantSize)
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	if int64(len(b)) != wantSize {
		return fmt.Errorf("%s changed while being read", path)
	}
	got := fmt.Sprintf("%x", sha256.Sum256(b))
	if got != wantSHA {
		return fmt.Errorf("%s has SHA-256 %s, want %s", path, got, wantSHA)
	}
	return nil
}

func waitForVRAMRelease(sysfs string, timeout time.Duration) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		v1, err1 := readVRAMUsed(sysfs, "card1")
		v2, err2 := readVRAMUsed(sysfs, "card2")
		if err1 == nil && err2 == nil && v1 < freeVRAMLimit && v2 < freeVRAMLimit {
			return
		}
		time.Sleep(250 * time.Millisecond)
	}
}

func render(template, opt, port string) (string, error) {
	p, err := strconv.Atoi(port)
	if err != nil || p < 1024 || p > 65535 || strconv.Itoa(p) != port {
		return "", errors.New("invalid local backend port")
	}
	spec, ok := options[opt]
	if !ok {
		return "", fmt.Errorf("unknown Saluyot option %q", opt)
	}
	if strings.Count(template, "port: PORT") != 1 ||
		strings.Count(template, "max-model-len: MAX_MODEL_LEN") != 1 ||
		strings.Count(template, "max-num-seqs: MAX_NUM_SEQS") != 1 {
		return "", errors.New("unexpected Radiance template placeholders")
	}
	cfg := strings.Replace(template, "port: PORT", "port: "+port, 1)
	cfg = strings.Replace(cfg, "max-model-len: MAX_MODEL_LEN", "max-model-len: "+spec.maxModelLen, 1)
	cfg = strings.Replace(cfg, "max-num-seqs: MAX_NUM_SEQS", "max-num-seqs: "+spec.maxNumSeqs, 1)
	return cfg, nil
}

func podmanBaseArgs() []string {
	return []string{
		"--root", podmanRoot,
		"--runroot", podmanRunroot,
		"--storage-driver", "vfs",
		"--runtime", "crun",
	}
}

func podmanCmd(podman string, extra ...string) *exec.Cmd {
	args := append(podmanBaseArgs(), extra...)
	cmd := exec.Command(podman, args...)
	return cmd
}

func cleanupContainer(podman, work string) {
	if out, err := podmanCmd(podman, "logs", "--tail", "200", containerName).CombinedOutput(); err == nil && len(out) > 0 {
		_ = os.WriteFile(filepath.Join(work, "last-radiance.log"), out, 0644)
	}
	_ = podmanCmd(podman, "stop", "--time", "8", containerName).Run()
	_ = podmanCmd(podman, "rm", "-f", containerName).Run()
	waitForVRAMRelease("/sys/class/drm", 15*time.Second)
}

func run(args []string) error {
	if len(args) != 1 && len(args) != 6 {
		return errors.New("usage: saluyot-radiance check | launch OPTION PORT PODMAN TEMPLATE WORKDIR")
	}
	if err := checkCards("/sys/class/drm", busyVRAMLimit); err != nil {
		return err
	}
	if probe, err := net.DialTimeout("tcp", "127.0.0.1:18121", time.Second); err == nil {
		probe.Close()
		return errors.New("manual Radiance listener on port 18121 is still up; drain it first")
	}
	info, err := os.Stat(modelPath)
	if err != nil || !info.Mode().IsRegular() || info.Size() != modelSize {
		return fmt.Errorf("the verified %d-byte Heretic IQ3R checkpoint is missing or has the wrong size", modelSize)
	}
	pluginInfo, err := os.Stat(pluginPath)
	if err != nil || !pluginInfo.Mode().IsRegular() || pluginInfo.Size() != pluginSize {
		return fmt.Errorf("the verified %d-byte Heretic mistrallarge5 plugin is missing or has the wrong size", pluginSize)
	}
	if err := verifyFileSHA256(kernelPath, kernelSize, kernelSHA256); err != nil {
		return fmt.Errorf("hardened selector kernel verification failed: %w", err)
	}
	if os.Getenv("RADIANCE_API_KEY") == "" || os.Getenv("VRAMSCHED_API_KEYS") == "" || os.Getenv("VRAMSCHED_ADMIN_TOKEN") == "" {
		return errors.New("missing Radiance or scheduler credential")
	}
	if len(args) == 1 && args[0] == "check" {
		return nil
	}
	if len(args) != 6 || args[0] != "launch" {
		return errors.New("invalid launcher invocation")
	}

	opt, port, podman, template, work := args[1], args[2], args[3], args[4], args[5]
	b, err := os.ReadFile(template)
	if err != nil {
		return err
	}
	cfg, err := render(string(b), opt, port)
	if err != nil {
		return err
	}
	cfgPath := filepath.Join(work, "radiance-"+opt+".yaml")
	if err := os.WriteFile(cfgPath, []byte(cfg), 0644); err != nil {
		return err
	}
	if err := os.Chmod(cfgPath, 0644); err != nil {
		return err
	}

	// Remove any leftover container with the same name before launching.
	_ = podmanCmd(podman, "rm", "-f", containerName).Run()

	runCmd := podmanCmd(podman,
		"run", "--detach", "--pull=never", "--name", containerName,
		"--network=host", "--ipc=host", "--ulimit", "memlock=-1:-1",
		"--device", "/dev/kfd", "--device", "/dev/dri",
		"--env", "RADIANCE_API_KEY",
		"--env", "GPU_MAX_HW_QUEUES=2",
		"--volume", cfgPath+":/bench/radiance.yaml:ro",
		"--volume", modelPath+":/bench/"+filepath.Base(modelPath)+":ro",
		"--volume", pluginPath+":/opt/radiance/share/radiance/architectures/mistrallarge5.so:ro",
		"--volume", kernelPath+":/opt/radiance/share/radiance/kernels/libr3d.so:ro",
		image, "--config", "/bench/radiance.yaml",
	)
	if out, err := runCmd.CombinedOutput(); err != nil {
		return fmt.Errorf("podman run failed: %w: %s", err, strings.TrimSpace(string(out)))
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	defer signal.Stop(sigCh)

	waitCmd := podmanCmd(podman, "wait", containerName)
	waitDone := make(chan error, 1)
	go func() {
		waitDone <- waitCmd.Run()
	}()

	select {
	case <-sigCh:
		if waitCmd.Process != nil {
			_ = waitCmd.Process.Kill()
		}
		cleanupContainer(podman, work)
		return nil
	case err := <-waitDone:
		cleanupContainer(podman, work)
		return err
	}
}
