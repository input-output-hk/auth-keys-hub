# auth-keys-hub

auth-keys-hub is a command-line tool to automatically fetch the authorized keys
for users of [GitHub](https://github.com) and [GitLab](https://gitlab.com).
It's designed to be executed via the `AuthorizedKeysCommand` configuration in
OpenSSH which thus grants them access.

## Features

- Retrieve public keys of individual GitHub and GitLab users
- Retrieve public keys of members of a GitHub team
- Retrieve public keys of members of a GitLab group, including nested groups
- Skip expired and signing-only GitLab keys
- When only users are configured, no GitHub or GitLab token is required
- Automatically refreshes the `authorized_keys` cache when it becomes outdated
- Will still be able to work with stale data in case of a GitHub outage
- Retries transient HTTP failures, and never replaces or deletes good cached
  keys based on a partial view of GitHub or GitLab
- Does not re-request keys on every authentication attempt after a failure, so
  an unreachable API cannot be turned into a burst of API traffic
- Safe under concurrent logins: refreshes are serialized with a lock file and
  the cache is replaced atomically
- Supports GitHub Enterprise Server and self-hosted GitLab
- Integrates with OpenSSH's `AuthorizedKeysCommand` configuration
- Provide a fallback key for peace of mind

## Warning

* If you do not specify local users in your configuration, access will be
  granted to any requested user including root!

* The code in this project has not been audited by any third party yet.

* For GitHub teams and GitLab groups, the provider API is
  queried. While we can obtain up to 100 user names per query, given large
  enough teams and use of the same API key across a lot of machines, this may
  end up exhausting your quota.

* A command invocation refreshes an outdated cache. The Nix modules use a
  one-hour TTL by default. Direct invocations set `--ttl` and can use `--force`
  to refresh immediately. A longer TTL reduces API traffic and delays revocation.

* Direct CLI invocations require `--dir`. The command resolves symlinks and
  checks every directory from `/` through the resolved cache directory. Each
  must be owned by root or the effective user, with group and other write
  permissions disabled. Like OpenSSH's `StrictModes` check, this uses Unix
  mode bits and ignores ACLs. Ensure ACLs grant write access only to trusted
  users. The NixOS and nix-darwin modules default to `/var/lib/auth-keys-hub`
  and `/Library/Security/auth-keys-hub` respectively.

* **An incomplete refresh keeps serving the last good cache indefinitely.** There
  is no upper bound on how stale that cache may become. A token that expires, a
  team that gets renamed, or blocked egress will therefore leave a host granting
  access that upstream no longer grants, until someone notices. Under sshd,
  read the command diagnostics in `log` in `--dir` and alert on
  `refresh incomplete`. sshd discards the command's stderr and logs its own
  `failed, status 1` message when the command exits 1.

  This is deliberate — refusing to serve stale keys would turn every upstream
  outage into an unreachable host — but it means revocation is not guaranteed to
  take effect while lookups are failing.

* **Keep a break-glass key.** On NixOS, sshd reads
  `users.users.<name>.openssh.authorizedKeys` through `AuthorizedKeysFile`
  before calling `AuthorizedKeysCommand`. The key works even if the command
  breaks. On nix-darwin, those keys are read by the module's wrapper before
  it invokes the binary. They survive a failure in the binary and still depend
  on the wrapper. For recovery independent of the wrapper, use a key configured
  directly in sshd's `AuthorizedKeysFile` or arrange out-of-band access.
  Both modules require a key declared locally unless you set
  `breakGlass.acknowledgeLockoutRisk`.

  The `--fallback` key depends on the auth-keys-hub binary.

## Behavior

**Caching.** Each requested login name gets its own cache file in `--dir`,
containing only the keys that may log in as that user. An invocation refreshes
the cache when it is older than `--ttl`, or when `--force` is given. An exclusive
lock serializes refreshes. An invocation that waited for the lock checks the
TTL again and can reuse the cache written by the previous refresh.
While a refresh holds the lock, other invocations serve a readable cache
immediately. Invocations without a readable cache wait for the lock within
their refresh budget. Cache replacement is atomic.

The command serves only regular cache files owned by root or its effective
user, with group and other writes disabled. It rejects cache symlinks and any
cache whose first line is not `# auth-keys-hub cache v1`; that line is not
served. A missing or rejected cache is due for refresh, subject to the retry
cooldown.

**Failures.** Each HTTP request makes up to `--max-attempts` attempts, with
no delay between them. Success and terminal responses end retries early.
The total budget for the lock wait and refresh is
`--max-attempts` × `--timeout` (10 seconds with the module defaults).
`--timeout` also limits each socket connect, read, or write operation. On
deadline expiry the command logs it and serves a readable cache, or the
configured fallback key if there is no readable cache. It exits with status 1
if neither is available. A refresh that runs out of time while holding the
lock records an incomplete refresh and starts the retry cooldown. Setting
`--timeout 0s` (`timeout = "0s"` in Nix) skips refresh and serves the readable
cache or configured fallback.

`--ttl`, `--retry-cooldown`, and `--timeout` take non-empty durations such as
`1d2h3m4s`. Days, hours, minutes, and seconds are optional in that order. Each
component must be between 0 and 2147483647.

The command retries server errors (5xx), connection errors and timeouts. It
treats `429` and `403` with `x-ratelimit-remaining: 0` as rate limits. Other
`403` responses are request failures. Both kinds of `403` and `429` end the request.

A refresh is *incomplete* if anything prevented it from seeing all of upstream:
a roster listing that failed, one page of one, a malformed entry, or a user
whose keys could not be fetched. An incomplete refresh never replaces or
deletes a readable cache, because a partial view would silently revoke access
for everyone it missed. Only when there is no readable cache is a partial result
written. Every incomplete refresh logs the line `refresh incomplete` followed by
its reasons.

**Retry cooldown.** sshd may run the command for an unsigned public-key probe
and again when the client sends a signed authentication request. The cooldown
starts at the modification time of the incomplete
refresh marker, `.<cache>.failed`. It ignores `Retry-After` and rate-limit reset
headers. `--force` ignores the cooldown, so an operator can refresh immediately
after fixing the cause.

**Logging.** Messages go to stderr and are appended to `log` in `--dir`.
If the file logger is busy when the deadline expires, the command reports the
deadline on stderr. It checks the log size when it opens the file. At
`--log-max-bytes` it rotates the log to `log.1` and keeps
one previous generation. A write can take the active log beyond the threshold.
The default level is `info`. Use `--debug` or `LOG_LEVEL=DEBUG` for details.
The command writes only keys to stdout.

## Building

Building outside Nix requires [Crystal](https://crystal-lang.org/) 1.21 or later,
a C toolchain, `pkg-config`, and development libraries for OpenSSL, PCRE2,
Boehm GC (`bdw-gc` / `libgc`), and zlib. See
[Crystal's required libraries](https://crystal-lang.org/reference/1.21/man/required_libraries.html).
The flake provides the build dependencies and uses the Crystal 1.21 compiler
from nixpkgs.

The flake builds for `x86_64-linux`, `aarch64-linux`, and `aarch64-darwin`.
[Hydra](https://ci.iog.io/project/input-output-hk-auth-keys-hub) builds for
those systems and publishes to the IOG binary cache.

The NixOS VM tests cover Linux at runtime. CI evaluates the nix-darwin module's
options and assertions and builds the package for Apple silicon. Darwin
runtime support is best-effort.

### Crystal

A production version can be built with:

```sh
crystal build --release ./src/auth-keys-hub.cr
```

The executable is dynamically linked. Key validation also requires OpenSSH's
`ssh-keygen` at the absolute path supplied with `--ssh-keygen`.

### Nix

```sh
nix build .#auth-keys-hub
```

Builds for all three systems are pushed to the IOG binary cache. To use it
instead of building from source, add to your Nix configuration:

```nix
nix.settings = {
  substituters = ["https://cache.iog.io"];
  trusted-public-keys = ["hydra.iohk.io:f/Ea+s+dFdN+3Y/G+FDgSq+a5NEWhJGzdjvKNGv0/EQ="];
};
```

Note that `--version` reports `dev` unless the binary was built through the
flake, which is what injects the version at compile time.

### Tests

```sh
just test    # Crystal unit tests, no network access required
just check   # everything: build, unit tests, NixOS integration test
```

The NixOS integration test runs real sshd logins against mock GitHub and GitLab
servers, including outage, retry, rate limit and concurrency scenarios.

## Usage

### NixOS

Add this repo to your flake inputs:

    inputs.auth-keys-hub.url = "github:input-output-hk/auth-keys-hub";

Then import the module into your configuration and set your desired values.
[`docs/options.md`](./docs/options.md) is the generated reference for every
supported option; it is regenerated from the module by a check, so it cannot
drift.

For example:

* The GitHub user `alice` may log in as the `developer` SSH user.
* The GitHub users of the `acme` organizations `admins` team may log in as any SSH user.
* The GitHub users of the `acme` organizations `developers` team may log in as the `developer` SSH user.

```nix
{
  imports = [
    inputs.auth-keys-hub.nixosModules.auth-keys-hub
  ];

  programs.auth-keys-hub = {
    enable = true;
    github = {
      users = ["alice:developer"];
      teams = ["acme/admins" "acme/developers:developer"];
      tokenFile = "/run/secrets/github-token";
    };
  };

  # Required: one key that does not depend on auth-keys-hub working.
  # See the warning about break-glass access above.
  users.users.admin = {
    isNormalUser = true;
    openssh.authorizedKeys.keys = ["ssh-ed25519 AAAAC3Nz... admin"];
  };
}
```

For managing the `tokenFile` we recommend solutions like
[sops-nix](https://github.com/Mic92/sops-nix) or
[agenix](https://github.com/ryantm/agenix), but also take a look at the
[Comparison of secret managing schemes](https://nixos.wiki/wiki/Comparison_of_secret_managing_schemes)
in the NixOS Wiki.

### GitHub Enterprise Server and self-hosted GitLab

Set `github.host` or `gitlab.host` to your instance. Both accept a bare
hostname or a full URL, and the GitHub REST API is then queried under
`/api/v3` on that host, as GitHub Enterprise Server serves it:

```nix
programs.auth-keys-hub.github = {
  host = "ghe.example.com";
  teams = ["acme/ops"];
  tokenFile = "/run/secrets/ghe-token";
};
```

### Manual

Please be aware of the limitations placed on the command and read the relevant
sections of the `sshd_config(5)` manpage. In particular:

  * The program must be owned by root, not writable by group or others and specified by an absolute path.
  * If `AuthorizedKeysCommand` is specified but `AuthorizedKeysCommandUser` is not, then `sshd(8)` will refuse to start.

1. Configure OpenSSH to use `auth-keys-hub` as the `AuthorizedKeysCommand`:

Add the following line to your `/etc/ssh/sshd_config` file:

    AuthorizedKeysCommand /path/to/auth-keys-hub --dir /var/lib/auth-keys-hub --ssh-keygen /path/to/ssh-keygen --github-host github.com --gitlab-host gitlab.com --ttl 1h --retry-cooldown 1m --timeout 5s --max-attempts 2 --log-max-bytes 1048576 --github-users <your_github_username> --user %u
    AuthorizedKeysCommandUser <username>

Use absolute paths to the `auth-keys-hub` and OpenSSH `ssh-keygen` binaries.
Replace `<username>` with the account that will execute the command and create
`/var/lib/auth-keys-hub` with that account as its owner and mode `0700`.
Direct CLI invocations require both host flags, all five tuning flags, `--dir`
and `--ssh-keygen`. The Nix modules supply these flags.
Then restart the SSH service:

```sh
sudo systemctl restart sshd
```

2. Run the `auth-keys-hub` script with the desired options:

For a list of available arguments:

```sh
auth-keys-hub --help
```

## License

This project is licensed under the Apache License, Version 2.0.
