# Changelog

## 1.6.1

- Stop a relaunch helper from ending a launch session. Antigravity, its Squirrel
  update relay and its Electron helpers all share `com.google.antigravity`; after
  the 2.38.0 update the relay announced a launch and exited 0.12 s later, the menu
  bar recorded a failed launch, and automatic recovery then killed the healthy
  app and restarted it in a loop. A process that lives under a second is now
  ignored, and an exit during startup is only a failure once the status probe
  confirms no main process is left, after a two second grace window.
- Treat "no main process" as a window measured from the last sighting instead of
  from the start of the launch, so a process handover no longer looks like a crash.
- Relaunch Antigravity once when the launch request was accepted but produced no
  process. During an in-place update macOS routes `open` to the instance that is
  still quitting, and the launch was previously reported as a crash.
- Wait for LaunchServices to release the bundle before relaunching an existing
  instance, and do not report a normal app exit as a launch failure.

## 1.6.0

- Stop background status polling from opening a modal dialog. A failed probe used
  to queue one `osascript` dialog per poll and steal focus from the menu.
- Probe modes (`--status`, `--ip-info`, `--print-config`, `--check-region`,
  `--auto-recover`) are now silent and report the reason on stdout.
- A menu-bar-driven launch presents exactly one dialog: the engine no longer adds
  its own dialog or notification on top of the menu bar's.
- A repeated identical failure alerts at most once instead of on every cycle.
- A poll that finds Antigravity running without the proxy no longer opens a modal
  restart prompt; restart is confirmed from the menu instead.
- Show the failure reason under the menu's failure detail.
- Raise the proxy reachability budget so a slow TLS handshake is no longer
  reported as "Google unreachable", and make the HEALTH_* budgets configurable.

## 1.5.0

- Remove the Codex desktop proxy menu, commands, configuration, and diagnostics.
- Keep Antigravity desktop and CLI proxy launch features.

## 1.4.0

- Add a menu bar action that opens Antigravity CLI in Terminal with the current macOS system proxy.
- Check CLI installation, proxy availability, and Google connectivity before starting a CLI session.
- Keep existing CLI sessions untouched; each menu action opens a separate Terminal session.

## 1.3.0

- Add opt-in Codex desktop proxy launch and WebSocket diagnostics.
- Detect the active macOS SOCKS endpoint and use `socks5h://` for Codex `ALL_PROXY` traffic.
- Require a successful API and Responses WebSocket preflight before restarting Codex.
- Keep Codex takeover manual so AP never silently interrupts active tasks.
- Store the latest redacted Codex doctor report under `~/Library/Logs/AntigravityProxy/`.
- Keep the IP information submenu open while a manual refresh runs and updates in place.

## 1.1.0

- Promote the persistent menu bar app to the stable `Antigravity Proxy.app`.
- Automatically take over Antigravity instances launched after the menu app.
- Prompt before safely restarting an instance that was already running.
- Add low-frequency status refresh, proxy exit IP/location details, and login-item support.
- Keep the previous menu-specific build and install commands as compatibility aliases.

## 1.0.5

- Restore the launcher's Dock icon while Antigravity is starting.
- Stop startup monitoring and the Dock animation immediately once Antigravity's
  UI is ready, instead of waiting for the full diagnostic timeout.

## 1.0.4

- Run the launcher as a background UI element so macOS no longer keeps its
  Dock icon bouncing while proxy and startup diagnostics are running.

## 1.0.3

- Added a dedicated app icon inspired by Antigravity's visual language while
  keeping the distributed launcher artwork distinct from Google's official
  application icon.

## 1.0.2

- Fixed a false "Antigravity did not finish starting" dialog when
  `language_server.log` had been replaced and its new line count was still
  below the previous launch's line count.
- Added a regression test for the rotated log scenario.

## 1.0.1

- Added a proxy exit-region check before launch.
- Added a visible warning when the selected node is in a known unsupported region.
- Added post-launch log monitoring for region errors, proxy timeouts, and Electron load failures.
- Replaced silent startup failures with actionable macOS dialogs.
- Documented the new region and startup-check settings.

## 1.0.0

- Initial public release.
- Automatic macOS system proxy detection.
- Manual proxy configuration.
- App-scoped `language_server` proxy environment.
- Google connectivity health check.
- Automatic recovery from an old unproxied or blank Antigravity instance.
