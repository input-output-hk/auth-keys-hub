# auth-keys-hub

Serves SSH authorized keys to sshd for a login name, sourced from GitHub and
GitLab users, teams and groups, so access follows upstream membership.

## Language

### Sources of access

**Roster**:
The membership list of one GitHub team or GitLab group, as listed upstream.
_Avoid_: membership snapshot, team list

**Login name**:
The local account sshd asks keys for; each has its own **Cache**.
_Avoid_: user (ambiguous with upstream user), Unix user

**Upstream user**:
A GitHub or GitLab account whose keys may be served, listed directly or via a **Roster**.
_Avoid_: member, login

### Refreshing

**Refresh**:
One attempt to rebuild a **Login name**'s keys from upstream.
_Avoid_: update, sync

**Complete refresh**:
A **Refresh** that read every **Roster**, every page of it and every **Upstream user**'s keys.
_Avoid_: successful refresh, authoritative snapshot

**Incomplete refresh**:
A **Refresh** in which anything could not be read, whether a roster, a page, a token or a user's keys.
_Avoid_: failed refresh, partial refresh

**Incomplete refresh marker**:
A sidecar file that records when the last incomplete refresh ended. Its mtime
starts the retry cooldown and its presence marks the cache outdated.

**Retry cooldown**:
The interval after an **Incomplete refresh** during which no new **Refresh** is attempted.
_Avoid_: backoff, retry delay

### Serving

**Cache**:
The keys last written for one **Login name**, served without contacting upstream.
Its first line names the format version; a file without the current one is not
a readable **Cache**.
_Avoid_: snapshot, authorized_keys file

**Empty cache**:
A readable **Cache** with no keys, produced by a **Complete refresh** that found none.
_Avoid_: missing cache, no cache

**Fallback key**:
A configured key served only when there is no readable **Cache**.
_Avoid_: break-glass key, emergency key

**Break-glass key**:
A key declared locally for recovery. On NixOS, sshd reads it through
`AuthorizedKeysFile`. On nix-darwin, the module wrapper reads locally declared
`authorizedKeys` before calling the binary. A key configured directly in
sshd's `AuthorizedKeysFile` survives wrapper failure too.
_Avoid_: fallback key

## Relationships

- A **Login name** has at most one **Cache**
- A **Complete refresh** always replaces the **Cache**, revoking whatever upstream removed
- An **Incomplete refresh** never replaces an existing **Cache**; with none it writes what it read
- An **Incomplete refresh** starts a **Retry cooldown**; a **Cache** written by one is due for **Refresh** once the cooldown passes
- A **Fallback key** is served instead of the **Cache**, never alongside it, and never written into it

## Example dialogue

> **Dev:** "GitHub timed out on the second page of `acme/ops`. Do we drop the members from page two?"
> **Domain expert:** "No, that's an **Incomplete refresh**, so the existing **Cache** stays exactly as it was until the **Retry cooldown** passes."
> **Dev:** "And if every listed user removed their keys?"
> **Domain expert:** "That's a **Complete refresh** that found nothing, so we write an **Empty cache**. Their access is gone, and the **Fallback key** doesn't stand in, because there is a readable **Cache**."

## Flagged ambiguities

- "fallback" was used for both the `--fallback` key and locally declared keys. Resolved: **Fallback key** is served by auth-keys-hub, and **Break-glass key** is configured locally and survives a failure of the auth-keys-hub binary. On nix-darwin the key served by the module still depends on its wrapper.
- PR #12's "authoritative empty snapshot" is a **Complete refresh** producing an **Empty cache**.
