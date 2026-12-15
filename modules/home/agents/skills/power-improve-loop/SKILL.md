---
name: power-improve-loop
description: Autonomous power and system improvement loop for MySettings (VAIO / Chromebook NixOS). Use when asked to run a power/idle optimization loop, verify power regressions, or continuously tune MySettings with automatic snapshot, safe non-kernel apply, telemetry verification, and rollback.
---

# MySettings Power & System Improvement Loop

Run an evidence-driven, rollback-safe optimization loop on `/home/mitac/MySettings` using the passwordless Nix-store helpers `power-probe` and `power-loop-apply` (defined in `modules/nixos/laptop/power-loop.nix`).

## Hard Guardrails

1. **Always snapshot first**: run `power-loop-apply snapshot` before touching any config so `/nix/var/nix/gcroots/per-user/root/power-loop-baseline` pins the pre-work generation.
2. **Never degrade normal-mode performance or convenience**:
   - Cuts that affect UX, responsiveness, or auto-connect (Bluetooth, `system76-scheduler`, `warp-taskbar`, `jquake`, `syncthing`, etc.) MUST be scoped to `power-save` mode (`pkgs/power-save` or `power-save-cpu-on/off`).
   - Always-on changes must be zero-regression (runtime PM on unused devices, kernel/driver idle power saving, removing truly unused daemons).
3. **Kernel / `kernelParams` changes stop at human handoff**:
   - `power-loop-apply switch` automatically refuses to switch (exit code `2`, `status: "needs_reboot"`) if `kernel` or `kernel-params` changed. Never bypass this gate; commit the verified change (after `nix fmt` + `nix eval`) and hand off to the user for manual `rebuild` + reboot.
4. **One hypothesis per iteration**: change one clear lever per cycle so before/after attribution is unambiguous.
5. **Rollback on regression or health failure**: if `d_state_count > 0`, new `aer_badtlp_count`, new `i915_hang_count`, critical service failure, or worse power metrics occur, immediately run `power-loop-apply rollback` and revert the working tree.

## Loop Procedure

### Step 1: Baseline Snapshot & Telemetry
```bash
power-loop-apply snapshot
power-probe --save 10
```
- Inspect the JSON output (and recent entries in `~/.local/state/power-loop/history.jsonl`).
- Note `battery.status`:
  - If `Discharging`: track `battery.avg_w`, `rapl.psys_w`, `rapl.uncore_w`, `rapl.platform_w`, `package_cstates.pc10_pct`.
  - If `Charging` (AC): ignore `battery.avg_w` (it reports charging rate) and track `rapl.psys_w`, `rapl.package_w`, `rapl.core_w`, `package_cstates.pc10_pct`, `lte.power_state`, `pci_active`, `usb_active`, `top_processes`, `top_interrupts`.

### Step 2: Pick One High-Impact Target
Prioritize in order:
1. Unintended active devices (`pci_active`, `usb_active`, `lte.power_state == "on"` on Wi-Fi).
2. `power-save` leaks (services in `defaultServices` still active while `power-save` is ON).
3. High idle CPU/IRQ offenders (`top_processes`, `top_interrupts`).
4. Package C-state / Display DC blockers (`package_cstates.pc10_pct`, `i915_dmc`).

If no clear improvement remains without sacrificing normal-mode UX, stop the loop and report the current steady-state metrics.

### Step 3: Edit & Pre-Flight Checks
1. Make the minimal edit in `/home/mitac/MySettings` (on `main`).
2. Format modified `.nix` files: `nix fmt -- <files>`
3. Run unit tests if Go/C++ packages were touched (e.g., `pkgs/power-save`).
4. Fast sanity-eval both hosts:
   ```bash
   nix eval .#nixosConfigurations.vaio.config.networking.hostName
   nix eval .#nixosConfigurations.chromebook.config.networking.hostName
   ```

### Step 4: Safe Apply
```bash
power-loop-apply switch
```
- **Exit 0 (`status: "switched"`)**: wait 5–10s for services to settle, then proceed to Step 5.
- **Exit 2 (`status: "needs_reboot"`)**: do NOT force switch. Bump `system.nixos.tags` in `modules/nixos/core/release.nix`, commit on `main`, and inform the user that a manual `rebuild` + reboot is needed to activate the kernel/boot parameter change.
- **Non-zero error**: inspect error, fix or revert, and run `power-loop-apply rollback` if partially applied.

### Step 5: Verify & Decide
```bash
power-probe --save 10
```
Compare against Step 1 baseline:
- **Health gate**: `health.d_state_count == 0`, no increase in `aer_badtlp_count` or `i915_hang_count`, critical user/system units (`colorshell`, `NetworkManager`) still active.
- **Metric gate**: target metric improved (or bug fixed) with no power regression.
- **Pass**: bump `system.nixos.tags` in `modules/nixos/core/release.nix`, commit on `main` (HEREDOC message, do not push without asking), and optionally start the next iteration.
- **Fail**: run `power-loop-apply rollback`, restore working tree (`git checkout -- <files>`), and log why the hypothesis failed.

## Reporting
Summarize concisely with before/after metrics (Watts, PC10%, active devices/processes), commits created, baseline rollback generation (`power-loop-apply status`), and any items waiting for manual reboot.
