package main

import (
	"fmt"
	"os"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: restore-helper <move-tree|repair-vivaldi-crx|scrub-new-device> [args...]")
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "move-tree":
		if len(os.Args) < 4 {
			fmt.Fprintln(os.Stderr, "usage: restore-helper move-tree <src> <dst> [protect_path]")
			os.Exit(2)
		}
		protect := ""
		if len(os.Args) >= 5 {
			protect = os.Args[4]
		}
		err = runMoveTree(os.Args[2], os.Args[3], protect)
	case "repair-vivaldi-crx":
		if len(os.Args) < 6 {
			fmt.Fprintln(os.Stderr, "usage: restore-helper repair-vivaldi-crx <pref> <cache> <ext_root> <meta>")
			os.Exit(2)
		}
		err = runRepairVivaldiCRX(os.Args[2], os.Args[3], os.Args[4], os.Args[5])
	case "scrub-new-device":
		if len(os.Args) < 4 {
			fmt.Fprintln(os.Stderr, "usage: restore-helper scrub-new-device <stage_sys> <stage_home>")
			os.Exit(2)
		}
		err = runScrubNewDevice(os.Args[2], os.Args[3])
	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand: %s\n", os.Args[1])
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "restore-helper %s: %v\n", os.Args[1], err)
		os.Exit(1)
	}
}
