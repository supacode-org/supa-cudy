# Testing rules

## Requirements

- **Every requirement ships with thorough test cases**, committed in the same change as the feature.
- Each feature's tests cover the happy path, invalid or malformed input, and permission boundaries (rejected when not logged in or not allowed).
- When fixing a bug, first write a test that reproduces it, then fix it.
- Tests must be deterministic: no dependence on run order, the internet (except `opkg` installing official packages inside the test container) or wall-clock time.
- Never make tests pass by deleting, skipping or loosening assertions. If a test genuinely has to change, say why in the commit message.

## Test categories

| Category | Location | Covers | Runs in |
|---|---|---|---|
| lint | `tests/lint/` | `shellcheck` on host scripts (bash) and on-device scripts (POSIX sh) | Host, needs `shellcheck` |
| build | `tests/build/` | Built packages: architecture, version, declared dependencies, file list, ownership and permissions, ACL matching the plugin's methods | Host, reads `out/packages/` |
| api | `scripts/smoke-test.sh`; future cases go in `tests/api/` | Calls through `/ubus`: login, ACL enforcement, success and error responses of every `supacudy.*` method | Official OpenWrt rootfs container |
| web-unit | `web/tests/unit/` | `svelte-check` type check, then components, state and utilities; zh-CN and en i18n keys complete and in sync | Node (Vitest + jsdom) |
| web-e2e | `web/tests/e2e/`, run by `scripts/test-e2e.sh` | Every page across the matrix below | Playwright (Chromium) against the api test container |
| emulator | `tests/emulator/` | A fresh QEMU VM of the full system with the emulated network ([docs/emulator.md](../emulator.md)): WAN, LAN clients over DHCP, Wi-Fi association, upstream hotspots visible to the router, UI reachable. Each feature area has a suite (`scenario`, `clients`, `lan`, `wireless`, `internet`, `tethering`, `failover`, `ports`, `dns`, `adguard`, `vpn`, `ovpn`, `tailscale`, `ddns`, `schedule`, `rescue`, `netmode`, `guard`, `system`); `system` runs last because it reboots the VM | QEMU (HVF on macOS, KVM or TCG on Linux; on CI a GitHub arm64 runner, with KVM where it has it; without acceleration every wait is ten times longer) |
| upgrade | `tests/upgrade/` | Upgrading with "keep settings" from older releases to the current image: VPN files and logins, DNS, host names and the admin password are still there and work. From the previous release, the newest one minor version and three minor versions back, and the newest of the previous major version (`versions.sh`); while some of these do not exist, the newest other releases take their places. Releases before 0.5.2 do not keep OpenVPN files: they are told to before the upgrade, and one run without that checks that the loss is reported | QEMU, one VM per release; not on CI |
| hardware | Checklists in `docs/hardware/` | Wi-Fi, Ethernet ports, USB, buttons and anything else only testable on a real device | Real TR3000, run manually |

### web-e2e matrix

Every page is covered for at least:

| Dimension | Values |
|---|---|
| Viewport | Desktop 1280×800, mobile 390×844 |
| Theme | Light, dark |
| Language | zh-CN, en |

Each combination checks: no horizontal scrolling, no missing i18n keys shown as raw keys (rendered as `⟦key⟧`), no axe violations for WCAG 2.1 A/AA (which includes color contrast), touch targets of at least 44×44px, and that the page's main action can be completed. `expectPageQuality()` in `web/tests/e2e/helpers.ts` bundles the first three; call it on every new page and dialog.

## Running

- `scripts/test.sh` is the single entry point. It runs lint → web-unit → web-build, then three chains in parallel (build-packages → build → api; web-e2e; emulator-image → emulator → upgrade, the emulator suites split over two VMs), prints a summary and exits non-zero if anything fails.
- On GitHub Actions the emulator suites run in their own job on an arm64 runner (`EMULATOR_TESTS_ELSEWHERE=1` keeps them out of the main job), from an image built by an x86 job.
- The upgrade tests build the emulator image of each older release from its tag once and keep it in `out/upgrade/`. They need the tags (`git fetch --tags`). Anything new that is stored outside `/etc/config` gets a check there.
- While iterating, `tests/emulator/run.sh SUITE...` runs selected emulator suites on one VM; it does not replace the full run before a push.
- Full logs for each category are written to `out/test-logs/`.
- When adding a category, wire it into `scripts/test.sh` and update the table above in the same change.
- For changes that can only be verified on a real device, the commit message lists which checklist items were tested.
