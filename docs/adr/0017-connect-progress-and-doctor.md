# ADR-0017: Connect Progress and Connection Doctor

- Status: Accepted
- Date: 2026-12-24

## Context

Connect runs several slow hops (endpoint resolution, SSH, kubeconfig fetch, verification, name
mapping) and returns only when all of them are done. A user cannot see what it is doing, and when
it fails there is no single place that checks each hop and says what to do next. This adds two
dispatcher commands, `get_connect_progress` and `diagnose_profile`, which is a design change to the
FFI surface (ADR-0016).

## Decision

### D1: progress is polled, not pushed

The core keeps an in-memory per-profile event log (at most 200 events). Connect, Test Connection,
Verify and kubeconfig fetch each reset it; `get_connect_progress(profile_id, since)` returns the
events from `since` on, `next`, and `active`. When operations overlap on one profile, the newest
one owns the log and the older one's events are dropped. The shell must therefore serialize these
operations per profile: the core does not queue them. Deleting a profile drops its log.

- Reason: keeps the single `invoke(command, args_json)` boundary; no UniFFI callback interface.
- Cost: about 300 ms latency and polling while busy; the log is lost on app exit.
- Escape hatch: a callback interface can replace polling without changing the event shape.

### D2: the Doctor diagnoses only

`diagnose_profile` checks the `vm`, `ssh`, `kubeconfig`, `api` and `dns` hops, bounded to 45 s
overall; each SSH host probe has its own limit, so one hung host does not hide the others. A fix is a hint naming an existing command that the shell already calls. The Doctor does
not write `profiles.yaml`, SSH config, the hosts file, resolver files or state, and does not start
an API tunnel. It uses the stored profile, not the loaders that persist refreshed endpoints.

It does reuse the existing SSH probe, so it has that probe's side effects on `known_hosts`
(trust-on-first-use entries, and pruning a changed key of a recreated VM).

For a Vagrant profile the `vm` hop runs `vagrant ssh-config`, which evaluates the project's
Vagrantfile (arbitrary Ruby). It is behind the same project-directory gate as Connect.

- Reason: no new privileged or mutating path.
- Cost: a fix takes a second step, and some findings have no fix (a Vagrant machine that is down,
  a control-plane name that matches no host). Password-auth hosts are reported as skipped.
- Escape hatch: a fix runner can be added later behind its own ADR, using the same action ids.

### D3: no secrets in messages or details

Progress messages and Doctor details contain only host names, addresses, ports and the probe and
command error text the app already shows. They never contain passwords, private keys, tokens or
kubeconfig contents.

- Reason: these strings are rendered, copied into bug reports and held in memory.
- Cost: some failures show less context than the raw files would.
- Escape hatch: none intended; widening this needs a new ADR.

The output of a password-authenticated SSH command is scrubbed of that password before it is
reported, because a server can echo it back.

### D4: Connect saves whatever it verified

Connect used to save no status when no host answered and some host was never contacted (a password
host without a password, or behind a bastion), discarding a Kubernetes verification that had run.
It now saves whenever a kubeconfig was verified or the SSH outcome is conclusive (a host answered,
or every host was contacted). With an inconclusive SSH outcome, `ssh` keeps its cached value.

- Reason: an unchecked host is not a down host, and a real API result must not be lost.
- Cost: the saved and returned `ssh` can be older than the rest of the result.
- Escape hatch: a per-field "unknown" state in `VerificationResult`.
