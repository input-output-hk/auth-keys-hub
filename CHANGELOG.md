# Changelog

## 0.2.0

### Breaking

- The NixOS and nix-darwin modules now require a locally declared SSH key in
  `users.users.<name>.openssh.authorizedKeys`. NixOS serves it through
  sshd's `AuthorizedKeysFile`. On nix-darwin the module's wrapper reads the
  local keys before calling the binary, so the keys still depend on that
  wrapper. To recover from a wrapper failure, configure an independent
  `AuthorizedKeysFile` or arrange out-of-band access.

  Hosts with out-of-band access such as a serial console or IPMI can opt out
  with `programs.auth-keys-hub.breakGlass.acknowledgeLockoutRisk = true`.
  `fallback` deliberately does not satisfy the requirement: sshd only reaches
  it by running this program, so it cannot help when the program is what is
  broken.

- `github.users`, `github.teams`, `gitlab.users` and `gitlab.groups` now
  validate each entry during Nix evaluation. Rejected entries include commas,
  which would split one entry into multiple grants, and malformed names, paths
  and login restrictions. `github.users` accepts Enterprise Managed User names
  such as `mona-cat_octo`.

- Cache files start with the line `# auth-keys-hub cache v1`, and a cache
  without it is rejected like an unreadable one. Caches written by 0.1.x are
  therefore never served: they could hold only a since-rotated fallback key or
  the result of a partial refresh. After upgrading, each login serves the
  configured fallback, if any, until its first refresh writes a new cache. A
  host upgraded during an upstream outage relies on its break-glass key or the
  fallback until upstream recovers.

- `--fallback` and the modules' `fallback` option reject an empty string.
  Leave the option unset to disable the fallback key.

- Direct CLI invocations require `--dir`, `--ssh-keygen`, `--github-host`,
  `--gitlab-host`, `--ttl`, `--retry-cooldown`, `--timeout`, `--max-attempts` and
  `--log-max-bytes`. The Nix modules supply these flags from their options.
  The command resolves the cache directory and requires every directory from
  `/` through that path to be owned by root or the effective user, with group
  and other writes disabled. The cache file must be a regular file with the
  same ownership and write restrictions. Cache symlinks are rejected. An
  unreadable cache allows the configured fallback to be served. The Nix modules
  require an absolute `dataDir` without whitespace or percent signs.

- Upstream public keys must be single OpenSSH key lines without key options.
  Supported formats are RSA, Ed25519, ECDSA on NIST P-256, P-384 and P-521, and
  OpenSSH security keys using Ed25519 or ECDSA P-256. The required
  `--ssh-keygen` flag takes the absolute path to OpenSSH's validator.

### Added

- Retries for transient HTTP failures (5xx, connection errors, timeouts).
  `--max-attempts` limits the attempts and `--timeout` applies to each
  socket connect, read, or write operation.
- `--retry-cooldown` defaults to `1m` in the Nix modules. After an incomplete
  refresh, the command records the failure and retries once the cooldown has
  passed, even if the cache is still within its TTL. sshd can invoke the command
  for an unsigned key probe and again for signed authentication. `--force`
  ignores the cooldown.
- A lock serializes refreshes for each login. While a refresh runs, other
  invocations serve a readable cache immediately. Invocations without a
  readable cache wait for the refresh lock and then check the TTL again.
- Log rotation via `--log-max-bytes` keeps one previous generation and checks
  the threshold when opening the log.
- NixOS and nix-darwin options `timeout`, `maxAttempts`, `logMaxBytes`,
  `retryCooldown` and `breakGlass.acknowledgeLockoutRisk`.
- A generated option reference in `docs/options.md`, with a check that
  regenerates and diffs it so it cannot drift from the module.
- Evaluation checks cover the NixOS and nix-darwin module flags and the
  break-glass requirement. Both module checks run on Linux.
- NixOS integration coverage for retry exhaustion, rate limiting, partial key
  and roster failures, concurrent refreshes and log rotation.

### Changed

- A refresh that could not see all of upstream never replaces or deletes a
  readable cache. This covers roster listings, individual pages of them,
  malformed entries and per-user key fetches, and is reported through a single
  `refresh incomplete` log line intended for alerting. A partial result is only
  written when there is no cache to fall back to.
- `--fallback` supplies its key only when the cache is missing or unreadable.
  The key is served directly, even if the cache directory is unwritable.
- The command exits `1` when neither a readable cache nor a fallback key is
  available. Serving either source exits `0`, including a readable empty cache.
- Rate limits are reported for `429` and for `403` with
  `x-ratelimit-remaining: 0`. Other `403` responses are request failures. The
  cooldown uses the incomplete refresh marker's age and ignores `Retry-After`
  and rate-limit reset headers.
- The default log level is `info` instead of `debug`. Use `--debug` or
  `LOG_LEVEL=DEBUG` for the previous verbosity. `--debug` no longer resets the
  log backend, which used to route messages to stdout.
- `--force` now refreshes without deleting the cache first, keeping it
  available as a fallback if the refresh fails.
- The GitHub REST API is queried under `/api/v3` for hosts other than
  `github.com`, which is where GitHub Enterprise Server serves it. Team
  membership lookups against a GitHub Enterprise host previously went to a
  non-existent path.
- Flake builds inject the version at compile time. Local builds without an
  injected version report `dev`.
- Building requires Crystal 1.21 or later. The flake updates the locked
  `nixos-unstable` nixpkgs revision from `02c087f` to `2786a2a`.
- `hydraJobs` is derived from `checks` as well as `packages`, so CI runs the
  tests rather than only building the package.

### Fixed

- Waiting for the cache lock and refreshing from upstream share one
  `--max-attempts` × `--timeout` deadline, including during stalled DNS
  lookups and cache writes. At expiry, the command serves a readable cache
  or the configured fallback key. A refresh that times out while holding
  the lock starts the retry cooldown. `--timeout 0s` skips refresh entirely.
  Key serving proceeds even when diagnostic pipes are full.
- A cache rejected by file validation is due for refresh, subject to the
  retry cooldown.
- `programs.auth-keys-hub.package` defaulted to `pkgs.auth-keys-hub`, which no
  overlay ever provided, so importing the module as documented — without
  setting `package` — failed to evaluate on both NixOS and nix-darwin. This had
  been the case since the first commit; the integration test hid it by
  overriding `package`.
- A failed team or group roster listing was not counted as a failure, so an
  unreadable roster was treated as an empty one. With users configured
  alongside a team the cache was rewritten without the members that could not
  be listed, silently revoking their access; with only teams or groups
  configured no users resolved at all and the cache was **deleted**, locking
  that login out entirely. Pagination had the same flaw, where a first page
  succeeding and a second failing produced a partial roster treated as
  complete.
- A complete refresh that finds no keys replaces old keys with an empty cache.
  This covers logins with no matching upstream users and matching users who
  have no usable keys. The empty cache starts the TTL and suppresses the
  fallback key.
- GitLab key lookups use account IDs from rosters or an exact, case-insensitive
  username lookup. This also supports digit-only usernames. Only accounts in
  state `active` grant access. GitLab signing-only keys are excluded. The
  command accepts keys missing `usage_type` as authentication keys.
- GitLab user key lookups follow every page. Both providers require
  consecutive pages and fetch each next page by changing only `page` in the
  original request. GitLab pagination also requires agreement with the `Link`
  header when present. GitHub accepts quoted and unquoted next relations for
  the same resource. Each
  pagination link requires a non-empty `rel`. Invalid pagination marks the
  refresh incomplete.
- On HTTP 404 from a key endpoint, a GitHub body of `Not Found` or a GitLab JSON
  message of `404 User Not Found` is treated as absence and revokes cached keys.
  An empty exact GitLab username lookup also revokes cached keys. Other 404
  responses mark the refresh incomplete.
- Upstream public keys rejected by OpenSSH's `ssh-keygen` mark the refresh
  incomplete. Validators read keys from stdin, and the refresh deadline
  stops any that are still running. A refresh cleans up only its own
  abandoned cache write.
- GitHub Enterprise roster requests retain explicit non-default ports in the
  HTTP `Host` header.
- Malformed GitHub or GitLab roster JSON and malformed GitLab key JSON mark
  the refresh incomplete. The command logs `refresh incomplete` and records
  the failure for the retry cooldown.
- Truncated HTTP responses and exhausted transport retries mark the refresh
  incomplete, preserving the existing cache and starting the retry cooldown.
- Exceptions during a locked refresh also record an incomplete refresh and
  start the retry cooldown.
- A missing, unreadable or blank configured token file marks the affected
  roster or GitLab user refresh incomplete, preserving the existing cache.
  The command reads token files after opening `${dataDir}/log`. Direct GitLab
  user lookups can still run anonymously when no token file is configured.
- A `github.teams` entry without a `/` raised `IndexError`, which aborted the
  entire refresh: nothing was fetched for anyone and the process still exited
  0. Malformed entries are now reported and no longer discard the cache.
- Malformed entries such as `alice:dev:extra` now mark the refresh incomplete.
  A GitHub team entry such as `acme/ops/sub` previously resolved as `acme/ops`.
  The command now rejects and reports the malformed entry.
- The CLI rejects empty durations. Nix validates duration syntax during
  evaluation. Both bound each duration component and `maxAttempts` to the
  32-bit signed range. The CLI accepts `logMaxBytes` through the 64-bit signed
  maximum.
- User names, organizations, teams and groups are URL-encoded before being put
  into request paths. Nested GitLab groups (`parent/child`) now resolve.
- GitLab group and user entries follow the same namespace rules in Nix and
  the CLI. Paths such as `ops_` remain valid.
- Login names such as `user@domain` and `name$` remain valid. Empty names and
  names with a slash, NUL, or leading dot are rejected and logged.
- Cache sidecar filenames start with a dot so login names ending in `.failed`,
  `.lock`, or `.tmp` keep independent caches.
- Cache writes use mode `0644`, sync the temporary file before renaming it,
  and sync the directory afterward. Failed writes clean up the temporary file.
- Failed key fetches are logged with the user they belong to, rather than an
  unrelated name.
- `dataDir` chose its default from `targetPlatform`, which describes what a
  compiler emits rather than where the cache lives. It coincides with
  `hostPlatform` outside cross builds.
- The README's example configuration was not valid Nix, missing a semicolon
  after the `github` block.
- File logging errors are reported on stderr and leave key output and exit
  status intact. Deadline diagnostics go to stderr if the file logger is busy.
- nix-darwin checks `users.knownUsers` and `users.knownGroups` against the
  configured service account and group. The wrapper propagates the binary's
  exit status when it serves no locally declared keys.

## 0.1.0

Initial release.
