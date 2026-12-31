// Package main binds Saluyot's Radiance process launcher to verified GPU identities.
package main

import (
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	model = "/mnt/models/radiance-nano-2121/nemochonk-nano-iq2r-xl-mtp.rad"
	image = "docker.io/stilldeadcode/radiance@sha256:fe3b8c875dc2160bd49f7256544aeed34cb83f879174832b9054fe6a5624edc8"
	ref   = "e00c6ee79ba6e5a3"
	nitro = "252c560c6f8cf86b"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func checkCards(sysfs string) error {
	for card, want := range map[string]string{"card1": ref, "card2": nitro} {
		dir := filepath.Join(sysfs, card, "device")
		id, err := os.ReadFile(filepath.Join(dir, "unique_id"))
		if err != nil || strings.TrimSpace(string(id)) != want {
			return fmt.Errorf("unexpected identity for %s; reconcile scheduler selectors before serving", card)
		}
		used, err := os.ReadFile(filepath.Join(dir, "mem_info_vram_used"))
		if err != nil {
			return err
		}
		n, err := strconv.ParseUint(strings.TrimSpace(string(used)), 10, 64)
		if err != nil || n > 1<<30 {
			return fmt.Errorf("%s is busy or telemetry is invalid; refusing a second heavy workload", card)
		}
	}
	return nil
}

func render(template, lane, port string) (config, devices, hip string, err error) {
	p, err := strconv.Atoi(port)
	if err != nil || p < 1024 || p > 65535 || strconv.Itoa(p) != port {
		return "", "", "", errors.New("invalid local backend port")
	}
	if strings.Count(template, "port: PORT") != 1 || strings.Count(template, "    tp: 1\n") != 1 {
		return "", "", "", errors.New("unexpected Radiance template")
	}
	config = strings.Replace(template, "port: PORT", "port: "+port, 1)
	switch lane {
	case "reference":
		return config, "GPU-" + ref, "0", nil
	case "nitro":
		return config, "GPU-" + nitro, "0", nil
	case "dual":
		return strings.Replace(config, "    tp: 1\n", "    tp: 2\n", 1), "GPU-" + nitro + ",GPU-" + ref, "0,1", nil
	default:
		return "", "", "", errors.New("unknown Saluyot lane")
	}
}

func run(args []string) error {
	if len(args) != 1 && len(args) != 6 {
		return errors.New("usage: saluyot-radiance check | launch LANE PORT PODMAN TEMPLATE WORKDIR")
	}
	if err := checkCards("/sys/class/drm"); err != nil {
		return err
	}
	if probe, err := net.DialTimeout("tcp", "127.0.0.1:18121", time.Second); err == nil {
		probe.Close()
		return errors.New("manual Radiance listener on port 18121 is still up; drain it first")
	}
	info, err := os.Stat(model)
	if err != nil || !info.Mode().IsRegular() || info.Size() != 37267935232 {
		return errors.New("the verified 37,267,935,232-byte checkpoint is missing or has the wrong size")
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
	lane, port, podman, template, work := args[1], args[2], args[3], args[4], args[5]
	b, err := os.ReadFile(template)
	if err != nil {
		return err
	}
	cfg, devices, hip, err := render(string(b), lane, port)
	if err != nil {
		return err
	}
	path := filepath.Join(work, "radiance.yaml")
	if err := os.WriteFile(path, []byte(cfg), 0644); err != nil {
		return err
	}
	return syscall.Exec(podman, []string{podman, "--root", "/mnt/models/.saluyot-oci", "--storage-driver", "vfs",
		"run", "--rm", "--pull=never", "--name", "saluyot-radiance", "--network=host", "--ipc=host",
		"--ulimit", "memlock=-1:-1", "--device", "/dev/kfd", "--device", "/dev/dri",
		"--env", "RADIANCE_API_KEY", "--env", "ROCR_VISIBLE_DEVICES=" + devices,
		"--env", "HIP_VISIBLE_DEVICES=" + hip, "--env", "GPU_MAX_HW_QUEUES=2",
		"--volume", path + ":/bench/radiance.yaml:ro",
		"--volume", model + ":/bench/" + filepath.Base(model) + ":ro", image,
		"--config", "/bench/radiance.yaml"}, os.Environ())
}
