# server-guard (in-server self-monitoring and first response)

[日本語](README.md) | [English](README.en.md)

## Overview

| Item | Details |
| --- | --- |
| Version | 1.1.0 |
| Status | Installed manually per server (the current version is not necessarily running in production) |
| Install path | `/root/server-guard/` on each server (run by cron every 5 minutes) |
| Implementation | Bash (depends only on standard commands such as pm2 / python3 / curl) |

A mechanism for a server to detect anomalies itself and take first-response actions and send
notifications, even at times when external monitoring cannot respond. It was added after the
2026-11-19 p1228 Gateway stall incident, where a bot silently stopped working while pm2 still
reported it as online.

## Three-layer division of roles

| Layer | Owner | Role |
| --- | --- | --- |
| Layer 1 | In-bot watchdog | The bot itself detects a READY stall and exits; pm2 restarts it |
| Layer 2 | server-guard (this script) | Detects process stops, lost Discord connections, resource pressure, and log bloat every 5 minutes, and restarts, truncates, and notifies via Discord |
| Layer 3 | External periodic monitoring | Overall reporting and second-line response |

## Detection and response

| Detection | Condition | Response |
| --- | --- | --- |
| Process stopped | pm2 status is not online | `pm2 restart` (at most once per 30 minutes per process) |
| Discord connection lost | No established connection (:443) on 2 consecutive checks (≈10 minutes) | `pm2 restart`; exempt for the first 3 minutes after startup |
| Disk pressure | Usage at or above 85% | Notify only |
| Memory pressure | Free memory below 10% | Notify only |
| Swap pressure | Usage at or above 50% | Notify only |
| Log bloat | pm2 log over 200 MB | Truncate on the spot and notify |
| VOICEVOX / local AI unresponsive | `p1228` role only; checks `/version` / `/health` responses | Restart the affected process |

- voicevox / llama have no Discord connection, so they are exempt from the connection check.
- Writing a process name in `ignore.txt` excludes it from monitoring (for processes stopped
  intentionally).
- Nothing is notified while everything is normal. Only on anomalies or actions does it notify
  the admin webhook and update the status board.

## Configuration

| Variable | Default | Description |
| --- | --- | --- |
| `SERVER_GUARD_ROLE` | `bots` | Role switch. `p1228` enables VOICEVOX / local AI response checks and user-facing notices |
| `SERVER_GUARD_DRY_RUN` | `0` | `1` records to guard.log and notifications without taking action |
| `SERVER_GUARD_DIR` | `/root/server-guard` | Install directory |
| `SERVER_GUARD_NOTICE_FAIL_RUNS` | `2` | Consecutive failures before a user-facing notice (2 checks at 5-minute intervals ≈ 10 minutes) |
| `SERVER_GUARD_DISK_ALERT_PCT` | `85` | Disk usage notification threshold (%) |
| `SERVER_GUARD_MEM_ALERT_PCT` | `10` | Free-memory notification threshold (%) |
| `SERVER_GUARD_SWAP_ALERT_PCT` | `50` | Swap usage notification threshold (%) |
| `SERVER_GUARD_PM2_LOG_DIR` | `/root/.pm2/logs` | Directory checked for log bloat |
| `SERVER_GUARD_BIN_DIR` | (none) | Prepended to PATH only when set; a test seam |

## Files

| File | Kind | Description |
| --- | --- | --- |
| `guard.sh` | Main script | The monitoring script |
| `cron.example` | Example config | Template for `/etc/cron.d/server-guard` |
| `webhook.txt.example` | Example config | How to place the admin webhook URL |
| `public_webhook.txt.example` | Example config | How to place the user-facing webhook URL |
| `webhook.txt` | Runtime (gitignored) | Admin Discord webhook URL; chmod 600 |
| `public_webhook.txt` | Runtime (gitignored) | User-facing Discord webhook URL; chmod 600. Notices are disabled if absent |
| `state.tsv` | Runtime (gitignored) | Per-process last restart time and consecutive no-connection count |
| `notice_state.tsv` | Runtime (gitignored) | Consecutive failure counts and notified flags for user-facing notices |
| `guard.log` | Runtime (gitignored) | Execution log (the only place normal runs are recorded) |
| `guard.lock` | Runtime (gitignored) | Lock file preventing concurrent runs |
| `board_message_id` | Runtime (gitignored) | Message ID of the current status board |
| `ignore.txt` | Runtime (gitignored) | Process names excluded from monitoring (optional) |

## Status board

One status board per server is kept in the monitoring channel. Every 5 minutes the guard posts
a new board and then deletes the previous one, so the board always sits at the bottom of the
channel.

- Contents: every process's status and memory usage, free disk/memory, and the last check
  time. Colors: green = normal, orange = threshold exceeded, red = process stopped, etc.
- The webhook post (`?wait=true`) returns the new message ID, saved to `board_message_id`;
  the previous ID is deleted after posting. If deletion fails it is carried over to the next
  run, so boards never accumulate.
- Anomaly notifications are posted separately from the board.
- Compared with editing in place: the board always stays at the bottom, but a new post every
  5 minutes marks the channel unread. Webhooks cannot pin messages, so a dedicated monitoring
  channel is assumed.

## User-facing notices (optional, `p1228` role only)

Separate from monitoring notifications, this tells users in a channel they can see, in plain
language, only what is unavailable.

- Setup: put the user-facing channel's webhook URL in `public_webhook.txt` (chmod 600).
  Disabled if absent.
- Covered features: the bots themselves (星燈・言ノ葉・紡言), text-to-speech (VOICEVOX), and
  AI features (llama). Messages use a fixed three-field format — time of occurrence, scope of
  impact, and response status — with no error codes or technical details. The time of
  occurrence is the first failure detection time in Japan time, and the recovery notice shows
  the same occurrence time plus the recovery time.
- Timing: incidents fixed quickly by automatic response are not announced. After 2 consecutive
  failed checks at 5-minute intervals (≈10 minutes), one notice is posted; when service
  recovers, one recovery notice is posted. State is kept in `notice_state.tsv`.
- If the server itself goes down, this script stops too, so layer 3 (external periodic
  monitoring) covers that case with the same wording.

## Installation

1. Place `guard.sh` in `/root/server-guard/` on the target server and put the monitoring
   webhook URL in `webhook.txt` (chmod 600).
2. Place `cron.example` at `/etc/cron.d/server-guard`, choosing the role for that server.
3. First run several cycles with `SERVER_GUARD_DRY_RUN=1` and check guard.log for false
   positives such as "would restart".
4. If all looks good, remove dry-run to enable it for real.
5. After enabling, cross-check against the external periodic monitoring reports.

## Development and testing

- `./build.sh` runs syntax checks (`bash -n`, plus shellcheck if available) and the stub
  tests together.
- Tests live in `tests/` and stub out pm2 / ss / curl etc. to verify guard.sh's state machine
  (restart cooldown, the 2-check connection-loss rule, exactly-one outage and recovery
  notices, and so on).
- Design decisions are recorded in [DESIGN.md](DESIGN.md) (in Japanese).

## License

MIT License ([LICENSE](LICENSE)).

## Related documents

- [Contributing](CONTRIBUTING.en.md)
- [Security policy](SECURITY.en.md)
- [Changelog](CHANGELOG.md) (in Japanese)
- [Design record](DESIGN.md) (in Japanese)
