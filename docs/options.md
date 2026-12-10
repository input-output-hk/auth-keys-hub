## programs\.auth-keys-hub\.enable



Whether to enable auth-keys-hub\.



*Type:*
boolean



*Default:*

```nix
false
```



*Example:*

```nix
true
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.package



The derivation to use for /bin/auth-keys-hub



*Type:*
package



*Default:*

```nix
auth-keys-hub.packages.${system}.auth-keys-hub
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.breakGlass\.acknowledgeLockoutRisk

Stand down the assertion that requires at least one SSH key
declared outside of auth-keys-hub\.

Upstream keys can become unavailable when a token expires, a
team is renamed, or egress is blocked\. A key declared in
` users.users.<name>.openssh.authorizedKeys ` survives a
failure in the auth-keys-hub binary\. NixOS serves these keys
through sshd’s AuthorizedKeysFile\. On nix-darwin they still
depend on the module’s AuthorizedKeysCommand wrapper\.

Only set this when the host has out-of-band access, such as a
serial console or IPMI\.



*Type:*
boolean



*Default:*

```nix
false
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.dataDir



Absolute path to the cache directory\. The path may contain neither whitespace nor percent signs\.



*Type:*
string matching the pattern /\[^%\[:space:]]\*



*Default:*
` /var/lib/auth-keys-hub `, or ` /Library/Security/auth-keys-hub ` on darwin

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.fallback



Key served when no cache is readable\.

sshd reaches the fallback by running auth-keys-hub\. Recovery
from a broken, missing, or misconfigured binary requires a
separate access path\. Only SSH keys declared in
` users.users.<name>.openssh.authorizedKeys ` satisfy the
local-key requirement\.



*Type:*
null or non-empty string



*Default:*

```nix
null
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.github\.host



Change this when using GitHub Enterprise



*Type:*
string



*Default:*

```nix
"github.com"
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.github\.teams



list of org/team that are allowed access (e\.g\. acme/ops)



*Type:*
list of GitHub organization/team, optionally restricted to a single login name with :name (e\.g\. “acme/ops” or “acme/ops:developer”)



*Default:*

```nix
[ ]
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.github\.tokenFile



Read the GitHub token from this file, required when org/team is used



*Type:*
null or string



*Default:*

```nix
null
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.github\.users



List of GitHub user names that are allowed to login



*Type:*
list of GitHub user name, optionally restricted to a single login name with :name (e\.g\. “alice”, “alice:developer” or the managed user “alice_acme”)



*Default:*

```nix
[ ]
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.gitlab\.groups



List of GitLab groups that are allowed to login



*Type:*
list of GitLab group, nested as parent/child, optionally restricted to a single login name with :name (e\.g\. “ops” or “acme/ops:developer”)



*Default:*

```nix
[ ]
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.gitlab\.host



Change this when using self hosted GitLab



*Type:*
string



*Default:*

```nix
"gitlab.com"
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.gitlab\.tokenFile



Read the GitLab token from this file, required when groups are used



*Type:*
null or string



*Default:*

```nix
null
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.gitlab\.users



List of GitLab user names that are allowed to login



*Type:*
list of GitLab user name, optionally restricted to a single login name with :name (e\.g\. “charlie” or “charlie:developer”)



*Default:*

```nix
[ ]
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.group



The group of the user executing the AuthorizedKeysCommand



*Type:*
string



*Default:*

```nix
"auth-keys-hub"
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.logMaxBytes



Rotate ` ${dataDir}/log ` to ` log.1 ` once it reaches this size\.
The command keeps one previous log\. Individual writes can take
the active log beyond the rotation threshold\.



*Type:*
positive integer, meaning >0



*Default:*

```nix
1048576
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.maxAttempts



Maximum attempts per HTTP request\. Success and terminal
responses end retries early\. Attempts start without a delay\.
This value also multiplies
` timeout ` to set the total budget for lock wait and refresh\.



*Type:*
integer between 1 and 2147483647 (both inclusive)



*Default:*

```nix
2
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.retryCooldown



How long to keep serving the cache before retrying, after a
refresh that could not reach all of GitHub or GitLab\.

sshd may invoke the command for an unsigned public-key probe
and again when the client sends a signed authentication request\.
The cooldown limits repeated upstream requests when a refresh
cannot complete\.

` --force ` ignores this, so an operator can still refresh
immediately after fixing whatever broke\.



*Type:*
non-empty duration with optional d, h, m, and s components in that order, each at most 2147483647



*Default:*

```nix
"1m"
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.timeout



Timeout per HTTP socket operation (connect, read, write)\.
The total budget for lock wait and refresh is
` maxAttempts ` × ` timeout `\. At expiry, serve the readable cache
or the configured fallback key if there is no readable cache\.
Set ` timeout = "0s" ` to skip refresh and serve the readable
cache or configured fallback\.



*Type:*
non-empty duration with optional d, h, m, and s components in that order, each at most 2147483647



*Default:*

```nix
"5s"
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.ttl



A command invocation refreshes the cache when it is older than this duration\.



*Type:*
non-empty duration with optional d, h, m, and s components in that order, each at most 2147483647



*Default:*

```nix
"1h"
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)



## programs\.auth-keys-hub\.user



The user executing the AuthorizedKeysCommand



*Type:*
string



*Default:*

```nix
"auth-keys-hub"
```

*Declared by:*
 - [flake\.nix](https://github.com/input-output-hk/auth-keys-hub/blob/main/flake.nix)
