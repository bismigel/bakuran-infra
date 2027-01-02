// Command backup-preflight refuses a backup when the root filesystem cannot hold its temporary files.
package main

import (
	"os"

	"github.com/bismigel/bakuran-infra/internal/backuppreflight"
)

func main() {
	os.Exit(backuppreflight.Main(os.Args[1:], os.Stdout, os.Stderr, backuppreflight.System{}))
}
