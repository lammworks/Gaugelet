# Gaugelet privacy notice

Last updated: December 1, 2026

## Summary

Gaugelet is a local-first menu-bar app. It has no Gaugelet account, advertising, analytics, telemetry, crash-reporting service, usage-history upload, or LammWorks backend.

Gaugelet communicates with these external boundaries:

1. The separately installed Codex CLI may contact OpenAI when Gaugelet asks its local App Server for allowance, reset/credit details, or optional token activity.
2. If you enable Cursor plan usage, Gaugelet reads the local Cursor access token and, when present, the local Grok sign-in, sends a read-only usage request to Cursor or xAI, and may refresh the Grok CLI OIDC access token by writing updated token fields back into the local Grok `auth.json`.
3. Sparkle may contact GitHub to check for and download Gaugelet updates.

Gaugelet does not sell personal information.

## Codex usage data

For live mode, Gaugelet starts the locally installed `codex app-server`, initializes a private standard-input/output session, and sends a read-only `account/rateLimits/read` request.

The response may contain:

- Usage-window names or identifiers.
- Percent used or remaining.
- Window duration and reset time, when returned.
- Plan or model labels, when returned.
- Rate-limit, workspace-credit, or spending-control state, when returned.
- Earned reset count and the earliest known future expiry among returned available resets.
- Credit balances and availability, kept separate by returned bucket and never summed.
- An account identifier, used only in memory to avoid alerts across account changes.

When **Token activity** is enabled, Gaugelet also sends the read-only `account/usage/read` request. It displays up to seven reported daily token buckets and lifetime tokens, when returned. Missing days are not filled with zeroes. The optional activity request can fail without hiding allowance data. Gaugelet does not request thread history or task status.

The **Manage usage** action opens OpenAI’s usage page. Gaugelet does not redeem resets, buy credits, change plans, or send messages.

Gaugelet does not ask this integration for conversation content, prompts, responses, message history, project files, or billing transactions.

### Authentication boundary

The Codex CLI owns authentication. Gaugelet does not read or copy browser cookies, browser storage, Codex authentication files, access or refresh tokens, API keys, or passwords.

The Codex CLI may use its existing session to communicate with OpenAI. OpenAI and the Codex CLI process data under their own terms and privacy notices; Gaugelet cannot control that separate relationship. Gaugelet does not proxy Codex traffic through LammWorks.

## Cursor and Grok plan usage

Cursor plan usage is off until you turn it on in the Cursor tab or in Settings. Enabling it is a separate choice from the Codex reading.

When it is on, Gaugelet opens Cursor’s local state database read-only and reads only the key `cursorAuth/accessToken` from `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb` (ItemTable, then `cursorDiskKV`). If that file has no token, it checks the same file for Cursor Nightly and Cursor Insiders. It does not read chat transcripts, composer sessions, prompts, project files, or the local tracking database.

Current Cursor builds seal that value. Gaugelet reads one Keychain generic password for the app that stored the database, only to unseal the token in memory. Cursor uses service `Cursor Safe Storage` and account `Cursor Key` (or the older account `Cursor`). Cursor Nightly and Cursor Insiders use the same shape with their own app name. A background refresh does not show a Keychain prompt. Turning Cursor usage on, or refreshing the Cursor tab, can show the login-keychain Allow dialog. The password and the token are not logged, stored, or shown in the interface. A plaintext token in the same database key is still accepted.

The token is held in memory for that one request and is not written to preferences, logs, or a Gaugelet file. A signed-in reading also keeps an in-memory session identifier: the account subject when the sign-in is a JSON Web Token, otherwise a short hash of the token. Gaugelet uses that identifier only so an allowance alert is not raised by switching Cursor or Grok accounts. It is not the access token, and it is not written to preferences, logs, or a file. A reading with no session identifier is not compared with another reading. Gaugelet does not refresh the token and does not write to Cursor’s database. If no token is stored, the sealed token cannot be unsealed, Cursor rejects the request, or the request times out, Gaugelet says which of those happened and asks you to open the Cursor desktop app. It does not show the token or the Keychain password.

The request is one of:

- `POST https://cursor.com/api/dashboard/get-current-period-usage`
- `POST https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage` when the first call cannot be completed

The response is used for the included percent, a distinct Auto or API percent on older plans, the cycle end, an on-demand cap when one is returned, and a prepaid balance when an amount is returned. Missing amounts stay blank.

Grok credits are read separately from the Cursor plan. Gaugelet reads one bearer from `$GROK_HOME/auth.json` when `GROK_HOME` is set, otherwise from `~/.grok/auth.json`. The current Grok CLI stores that bearer as `key` under an `https://auth.x.ai` entry, with `expires_at` and a `refresh_token`. A top-level `access_token` is still accepted. Gaugelet does not read the macOS keychain for Grok and does not send an `xai::api_key` value.

When the access token is past `expires_at` (with a short skew) or the billing request returns unauthorized, and the same entry still has a usable `refresh_token` plus an OIDC client id (`oidc_client_id` or the `https://auth.x.ai::<client id>` scope suffix), Gaugelet posts a standard OIDC refresh only to the pinned xAI endpoint `https://auth.x.ai/oauth2/token`. An `oidc_issuer` value is accepted only when it is that same https host; any other scheme or host is ignored so a tampered issuer cannot receive the refresh token. On success it locks the auth file for the read/compare/write, creates the replacement with restrictive permissions before writing token bytes, and rewrites only that entry’s `key`, `refresh_token`, and `expires_at`, preserving the file’s permissions when possible (otherwise `0600`). It does not change other keys, email, or user metadata. Token values are never logged, shown in the interface, or written to Gaugelet preferences. If refresh is rejected, Gaugelet asks you to run `grok login` again and does not keep trying with a dead refresh token.

When the sign-in is usable, Gaugelet sends that bearer only to `GET https://cli-chat-proxy.grok.com/v1/billing?format=credits`, with the header `X-XAI-Token-Auth: xai-grok-cli`. If the same entry includes `user_id`, that identifier is sent as `x-userid` on this request and is not stored. The Cursor rows and the Grok rows are shown together when both sign-ins exist. They are not added into one percent. Aside from the Grok `auth.json` write-back above, the token and `user_id` are held in memory for that request and are not written to preferences, logs, or a Gaugelet file.

**Manage usage** opens `https://grok.com/dashboard` for a weekly pool and Cursor’s spending dashboard for an older plan. Gaugelet does not buy credit, change plans, or redeem anything.

Cursor and xAI process these requests under their own terms. Gaugelet does not proxy that traffic through LammWorks.

## Update checks

Gaugelet includes Sparkle 2.9.6. If you accept automatic update checks, Sparkle normally requests this GitHub-hosted appcast about once every 24 hours. A manual **Check for Updates** request uses the same channel:

`https://github.com/lammworks/Gaugelet/releases/latest/download/appcast.xml`

If you approve an update, Sparkle downloads the selected DMG from GitHub Releases. GitHub and its network providers may receive ordinary network metadata such as the source IP address, request time, requested URL, transport details, and user-agent information. Their handling of that data is governed by their own policies.

Gaugelet disables Sparkle system profiling. It does not deliberately attach a hardware or macOS system profile to update requests. Gaugelet also disables silent update installation: download and installation require user confirmation.

Sparkle verifies the signed update feed and enclosure before extraction. Its update authentication is separate from Apple’s Developer ID signing and notarization checks, which apply to official Gaugelet releases starting with 1.1.1.

## Local storage

Gaugelet stores preferences with the standard macOS preferences system, including settings such as:

- Menu-bar percentage and hover behavior.
- Warning threshold, usage alerts, and optional allowance-restored alerts.
- Pinned menu-bar counter identifier and token-activity preference.
- Launch-at-login intent and status-related state.
- Selected icon theme.
- Selected source mode, demo scenario, and whether Cursor plan usage is enabled.
- Selected usage plan in the menu-bar popover.
- Sparkle update-check preference, managed by Sparkle.

Live percentages, account identifiers, credit/reset details, and token activity remain in process memory. A last successful reading may remain in memory briefly enough to be shown as explicitly stale after a refresh failure. Gaugelet does not maintain a persistent usage-history database.

When notifications are enabled, Gaugelet asks macOS to deliver a local notification when any live window crosses the selected threshold or reaches its limit. With restoration alerts enabled, it also notifies after a fresh reading confirms a blocked window is available again. Demo and stale readings never trigger an alert. Gaugelet does not send notification content to LammWorks.

macOS and GitHub may independently retain operational records such as system logs, crash logs, quarantine data, access logs, or release-download logs. Gaugelet does not upload macOS logs.

## Demo, stale, unavailable, and signed-out states

Demo data is generated locally and labeled as demo. If a refresh fails after a successful reading, Gaugelet may show the last reading as stale with its original update time and the failure reason. If no successful reading exists, Gaugelet shows unavailable or signed out. It does not replace missing account data with plausible percentages.

## Retention and deletion

Because Gaugelet operates no backend, there is no Gaugelet server account or server-side usage history to delete.

Removing Gaugelet deletes the app but may leave its macOS preferences. To remove those preferences, quit Gaugelet and run:

```bash
defaults delete com.lammworks.gaugelet
```

This affects Gaugelet preferences only. It does not modify Codex, Cursor, or Grok credentials or account data. Use those products’ own controls for their separate systems.

## Information you choose to share

GitHub processes information you voluntarily submit in an issue, pull request, security advisory, or other repository interaction. Remove account names, file paths, tokens, cookies, keys, prompts, source code, and other sensitive material before sharing diagnostics.

Use [GitHub Issues](https://github.com/lammworks/Gaugelet/issues/new/choose) for non-sensitive privacy questions. Use [GitHub Private Vulnerability Reporting](https://github.com/lammworks/Gaugelet/security/advisories/new) for a suspected security or privacy vulnerability. No support email is represented by this project.

## Changes

This notice must be reviewed before Gaugelet adds analytics, crash reporting, persistent usage history, another data provider, account functionality, a LammWorks service, or materially different update behavior. Material changes are recorded in [CHANGELOG.md](CHANGELOG.md).

Gaugelet is independent software and is not affiliated with, endorsed by, or sponsored by OpenAI, Cursor, or xAI.

Built by LammWorks.
