# nixploy development direction

## Product contract

nixploy is a daemonless CLI for deploying and operating applications defined in
Nix. Run it from an application's repository on a laptop or CI runner against an
already-provisioned remote server. The project flake is the configuration source;
SSH is the transport; Podman runs the application; SOPS supplies secrets; Caddy
optionally routes application HTTP traffic.

This contract supersedes the control-plane, browser, and Production V1 plans.
The CLI-only implementation is integrated and its acceptance results are
recorded in [ROADMAP.md](ROADMAP.md). Existing installations must follow
[MIGRATION.md](MIGRATION.md); source cleanup does not migrate live services.

### Keep

- Nix image evaluation, builds, and remote image loading.
- Explicit deployment targets and stable repository/project/target ownership.
- SOPS dotenv secrets, fixed pre-start argv, and existing runtime configuration.
- Non-web container replacement and Caddy blue/green web deployments.
- Health checks, bounded failure recovery, and honest reporting of uncertainty.
- Scoped status, logs, cleanup, and small local history where useful.
- Named runbook commands executed inside the running application container.

### Outside the product

- The Nixploy web UI, HTTP server, browser authentication, and RPC transport.
- The Nixploy service and managed-application registration requirement.
- Managed checkouts, custody records, authority aliases, and preview receipts
  whose purpose was centralized deployment admission.
- Dashboard telemetry, background observers, queues, schedulers, and plugins.

There is no Nixploy daemon on either the operator machine or the target. The
target's existing Podman service and optional Caddy service are still required.
Server provisioning is outside the deployment CLI's scope.

## CLI contract

The command surface is:

```console
nixploy deploy --target production
nixploy deploy --target production --dry-run
nixploy unlock --target production
nixploy status --target production
nixploy logs --target production
nixploy logs --target production --since 2026-11-01T10:00:00Z
nixploy history --target production
nixploy stop --target production
nixploy prune --target production --dry-run
nixploy prune --target production --yes
nixploy prune --target production --all --yes
nixploy resources --target production
nixploy resources --target production --json --host-snapshot
nixploy prune --target production --orphan RESOURCE_KEY --dry-run
nixploy runbook --target production
nixploy run --target production migrate
```

Every command takes an explicit target from the project flake. Direct execution
is the only deployment mode, not an override or a less-trusted fallback. A normal
deployment requires no root-owned application registry or Nixploy service.

Use `--directory` (`-C`) to select the checkout and `--target` (`-t`) to select the
target. Deploy, status, logs, history, prune, resources, and runbook listing support `--json`;
`run` streams command output and has no JSON wrapper. Diagnostics and deployment
progress go to stderr. With `--json`, a command that fails before producing its
result prints one `{"error":{"code":...,"message":...}}` object on stdout (the code
is the leading `NIXPLOY_*` identifier, or null) as well as the diagnostic on
stderr; a started deploy that fails prints its deployment object instead.
Deploy/status/logs/history/prune accept `--state-db` for local SQLite history and
uncertainty evidence; status, logs, runbook listing and execution do not open
history. Local Podman client state lives in a private per-process directory, and an
unset or unusable `SSH_AUTH_SOCK` falls back to the standard per-user agent socket,
so commands behave the same in a terminal and in a sandboxed agent. Podman never
dials SSH: its connection is a local Unix socket that OpenSSH forwards to the
remote Podman API socket with the same strict options as every other remote
command, so ssh_config aliases and strict host-key checking apply throughout.

Exit codes are 0 for success, 1 for operation or command-parser errors (and
blockers found by `deploy --dry-run`), 2 for an invalid target, an invalid
`logs --since` time, or missing prune or unlock confirmation, and 130 for interruption of a started deployment. Runbook
execution propagates the child exit code exactly rather than mapping every
nonzero outcome to 1; local signal failures use 128 plus the
signal number. A transport-uncertain child status is not proof the remote command
failed to execute. Runbook child codes 125 and 255 are conservatively treated as
uncertain client/transport failures, even if the application could have returned
that number; the code is preserved and the mutation marker remains.

`deploy --dry-run` prepares the same source snapshot, evaluates the target, builds
the image and decrypts secrets locally, then observes the host read-only: SSH and
Podman connectivity, read-only bind sources, secret ownership (failing as a deploy
would on a same-name legacy secret), the owned route, the candidate slot and
whether anything already listens on its port, the mutation marker, and reboot
readiness. It never loads images, installs secrets, runs containers, changes
routes, takes the guard, or records history. Conditions that would make a deploy
fail now are reported as blockers and exit 1.

Status is read-only and never takes the mutation guard. It lists the owned
containers with their role (non-web application, active slot, or unrouted),
state, restart count, CPU, memory, and restart policy; the Caddy route; owned and
legacy secret counts; host-wide Podman storage and free disk space; whether a
mutation marker is held; and reboot readiness. It ends with a list of derived
issues. Failure to verify container ownership fails the command, while a failed
supplementary query is shown as unavailable in its own section.

Logs return a snapshot of the newest lines bounded to 500 lines and 64 KiB, not
a follow stream. nixploy asks Podman for one line more than it keeps, so
`truncated` is true when the logs held more than 500 lines or 64 KiB.
`--since TIME` reads only the lines from an RFC 3339 instant on, such as
`2026-11-01T10:00:00Z` or `2026-11-01T12:00:00+02:00` (passed to Podman in
UTC), with the same bound and the same `truncated` rule. Any other TIME, such
as a duration or a bare date, is refused with exit code 2 before the flake, SSH
or Podman is used.
History defaults to 25 operations (`--limit` accepts 1–100); it is local evidence,
not remote health.

`stop` takes a target offline under its mutation guard: it removes the owned Caddy
route first, then sets each owned container's restart policy to `no` and stops it,
so the target stays down after a reboot. It deletes nothing; `deploy` starts the
target again. Status reports a stopped target as such.

Prune requires `--yes` or `--dry-run` without prompting, checks exact ownership, and
preflights ownership before removing anything. Prune never removes a Caddy route or
a running application. `--all` removes a stopped target's owned containers, fully
owned secrets, and owned image references, and refuses (`NIXPLOY_PRUNE_ACTIVE`)
while the owned route exists or an owned container runs. Prune observes and plans
read-only before taking the mutation guard, so such a refusal leaves no marker;
the guarded run observes again before removing anything. By default (`--stale`
is accepted as an explicit synonym) prune removes only what the live deployment
does not use: containers in a placement the owned route does not serve, owned
secrets that no retained container mounts, and owned images beyond those in use and
the newest `--keep` (default 2). When the live slot cannot be identified (missing
route, undeclared port, or no container in the routed slot), stale cleanup keeps
every container and says why. `--dry-run` performs the same read-only observation
and planning without the mutation guard or history events. Prune always retains
unlabelled secrets, images outside the owned repository, volumes, and data.
Partial cleanup is an error, not a successful wipe.

`resources` lists every nixploy container, secret, owned image, Caddy route, and
mutation marker on the target's host (the same SSH account), grouped by resource key
and classified against the local flake: current, declared (another target of this
project), orphaned (this project, target no longer declared), other project, or
unattributed. It is read-only and opens no local history. `stop --orphan KEY` and
`prune --orphan KEY` do the same for one orphaned or other-project key: stop removes
its Caddy route and stops its containers; prune then removes its containers, fully
owned secrets, and owned image references, refusing while a route or running
container remains. Both refuse keys the flake declares, keys without project/target
labels, and keys whose labels conflict, take the orphan's own mutation guard,
observe the host again, and act by immutable ID only on resources whose complete
ownership labels still match.

Use `resources --json --host-snapshot` for a single read-only placement sample
instead of resource groups. See the [v1 example](ocaml/test/host_snapshot.json).
`host`, `project` and `target` identify the selected flake target, with the same
canonical host as `status`. `observedAtMs` is the CLI start time for this sample
in Unix milliseconds. The probes run in waves, so the sample is not atomic.

- `containers` includes stopped and unmanaged containers visible on the target's
  Podman socket. `managed` reports only the `io.nixploy.managed=true` label claim.
  The three optional identity fields are null for unmanaged rows. Use the normal
  ownership checks for any change to a resource.
- `systemServices` and `userServices` list loaded systemd service units in the
  system and SSH user's managers. `listeners` lists distinct TCP and UDP ports
  in the SSH network namespace. A port can appear once for each protocol.
- `hostResources` combines CPU count and total RAM from Podman with Linux
  `MemAvailable`. `disk` describes the filesystem containing the Podman store.
  `storage` reports aggregate usage on that socket, including other projects.
  Sizes are bytes. A missing measurement is null.

Check `coverage` separately for each source. `observed` covers only the scope
above. `partial` indicates missing measurements, rejected rows or a list limit.
`unavailable` means unknown, represented by `[]` for lists or `null` for objects.
A failed strict SSH preflight fails the command. Probe failures after preflight
are local to their sources. Never infer spare capacity from missing data.

Each list has a 512,000-byte row budget. Limits are 1,024 containers, 1,024 units
per manager, and 4,096 protocol/port pairs. A probe that exceeds its subprocess
output limit is unavailable. The JSON result including its newline is at most
2 MiB. It omits arbitrary labels, descriptions, commands, secrets, image
references, bind addresses, filesystem paths and probe diagnostics.

Deploy tags each loaded image as `localhost/nixploy/<resource key>:<load time>-<revision>`
and removes the archive's own tag, so the target's images are exactly those in
that repository. Removing an owned reference deletes the image only when no other
reference remains, so an image shared with another target survives. The runtime
container records the secrets it mounts in an `io.nixploy.secrets` label; stale
cleanup keeps all secrets while a retained container predates that label.

Application containers run with Podman's `always` restart policy so they return
after a host reboot. Boot-time restart depends on server provisioning that nixploy
does not perform (`podman-restart.service`, lingering for rootless accounts, and
Caddy resuming its API configuration for web targets). `deploy` and `status`
check these read-only and warn; an unknown check is never reported as ready.
A web deployment without an owned route retires the other owned slot after a
verified switch, because no route can be serving it.

Preserve the existing Git-aware local deployment snapshot policy during the
cutover: evaluate, build, and resolve secret references from one prepared source.
Do not silently change dirty-checkout behavior while removing transport code.

## Runbook: first slice

A runbook is a target's named, described operational commands declared in Nix.
Schema `v0.5`, emitted by `nixploy.lib.makeConfig`, supports the following target
fragment inside that configuration. Targets need no authority profile; obsolete
control-plane configuration is rejected by the CLI. See the complete
[flake example](README.md#configure-an-application).

```nix
targets.production.runbook = {
  migrate = {
    description = "Run database migrations";
    command = [ "/app/bin/my-app" "migrate" ];
  };

  console = {
    description = "Open the application console";
    command = [ "/app/bin/my-app" "remote" ];
    interactive = true;
  };
};
```

`nixploy runbook -t production` lists available names and descriptions without
executing them. `nixploy run -t production NAME` evaluates the selected target's
local flake and executes the named argv inside its existing running container.
The command definition comes from the operator's checkout; the executable and
application environment come from the running container. No new image is built
or deployed. Report the selected container and deployed revision when available.

Execution requirements:

- Validate names (`[a-z0-9][a-z0-9_-]{0,62}`), non-empty executable argv,
  nonblank descriptions, and boolean `interactive`; its default is false.
- Verify complete Nixploy resource ownership and running state. Execute against
  the inspected container ID, never a name that could resolve to a replacement.
- For web applications, use the owned Caddy route to identify the active slot.
  A missing, foreign, or ambiguous active application fails before exec.
- Pass argv directly to Podman without implicit shell interpretation. No arbitrary
  command strings or additional user-supplied arguments in the initial slice.
- Use the container's existing environment, secrets, user, and mounts. Do not
  decrypt or reinstall secrets to run a command.
- Stream non-interactive stdout and stderr separately and propagate the exact
  child exit status, including nonzero and transport-uncertain outcomes.
  Keep command output out of retained deployment history; it may contain secrets.
- Allocate a terminal only for an explicitly interactive command with attached
  stdin and stdout terminals. Enable stdin only for interactive execution; streams may
  merge. Reject interactive execution in a non-terminal environment clearly.
- Never automatically retry a command after an uncertain transport failure:
  migrations and other operational commands may have side effects.
- Interruption must report uncertainty honestly; killing the local client does
  not prove that an already-started remote command stopped.
- Hold the shared remote mutation guard across selection and execution so another
  cooperating deploy/prune/run cannot replace the selected slot during execution.
  A known nonzero command exit releases the guard; uncertainty retains it without
  replacing the child's exit code with a generic failure.

Pre-start commands are automatic deployment steps. Runbook commands are explicit
operator actions; neither requires a general workflow engine. One-off containers,
scheduling, command chaining, and parameterized tasks are deferred until a real
use case justifies them.

## Architecture and safety

```text
CLI -> Application operations -> Git / Nix / SSH / Podman / SOPS / Caddy
                 |
                 +------------> local state where operationally necessary
```

OCaml remains the implementation language. Preserve the working deployment
engine rather than starting another rewrite.

- Keep CLI parsing and rendering separate from deployment/runbook orchestration.
- Use focused modules with explicit `.mli` interfaces, validated invariant-bearing
  types, pure deployment decisions, and Async at effect boundaries.
- Parameterize real effects only where tests need it. A CLI-only product does not
  need abstractions for hypothetical future frontends.
- Preserve exact resource ownership, scoped cleanup, strict SSH host-key checking,
  secret-safe command construction, and bounded health/compensation operations.
- Use `Deployment_request.t` to validate one source/target selection, claim source
  preparation once, and bind execution to its history operation. It conveys no
  service admission authority and requires no registration.
- Preserve protection against overlapping mutations and interrupted deployments
  through the remote mutation guard described below. Local locks alone do not
  coordinate different laptops or CI runners.
- Keep local SQLite state only where it provides useful history or crash evidence.
  Local history is not authority over the remote server and is not proof of health.
- Do not remove or rename remote resources, delete state databases, or stop live
  services as a side effect of source cleanup. Existing service installations need
  explicit operator migration instructions before CLI cutover.

The module-design rules are in
[.agents/skills/ocaml-application-design/SKILL.md](.agents/skills/ocaml-application-design/SKILL.md).

### Mutation coordination

`Mutation_guard` acquires an atomic directory under `.nixploy-mutations/` in the
remote SSH login directory and syncs the evidence before invoking a mutation.
Remote `mkdir`, `sync`, and `rmdir` are required; no helper daemon or expiring lease
is involved. Coordination covers independent clients using the **same SSH account
and login directory**, scoped by project/target across repository and migration
identities. It does not coordinate separate remote accounts or non-cooperating
tools. Resource mutation still requires complete repository/project/target
ownership checks; the guard's broader scope is not ownership authorization.

Deploy, stop, prune, and run all use this guard. A known completed outcome clears
it. For deploy, a failure is a known outcome while the remote state is known:
before any serving container is touched (evaluation, build, image load, secret
installation), after a pre-start command's known nonzero exit (not 125 or 255),
or after a failed candidate was removed and, for web targets, the previous route
was restored and read back. Any other callback error retains the marker, as do
cancellation, lost clients, and transport uncertainty. There is no age-based
expiry, forced acquisition, or automatic replay; failure to confirm release must
also be investigated.

A failed deploy reports what failed: a pre-start command's bounded, redacted
output tail, or the failed candidate's state, exit code and last log lines,
captured before the candidate is removed. Secret values are redacted; this bounded
diagnostic is kept in local history as the deployment's error.

On acquisition the guard also writes a best-effort `<marker>.owner` file (command,
host, pid, start time) next to the directory; older clients ignore it, and the
directory alone remains the guard.

When blocked, recover with `nixploy unlock -t TARGET`, never with SSH. Without
`--yes` it shows the marker, its recorded holder and acquisition time, and the
target's full live status and issues, and exits 2. With `--yes` it removes exactly
that target's marker with `rmdir` (so unexpected content is kept), syncs, and
removes the owner file; it refuses while the recorded holder process is still
running on this machine. It cannot see processes on other machines or agents:
the operator confirms none is still acting and that the shown state is expected.
Killing a local CLI or observing an old timestamp does not prove the remote work
stopped. A retry of a side-effecting runbook command is a new explicit operator
decision, never automatic recovery.

### Existing resources and secrets

Preserve identities, labels, running containers, routes, data, and old state during
cutover. New secrets carry ownership labels. Old unlabelled secrets are retained;
deployment does not overwrite or adopt them by name. Partially labelled or
contradictory metadata fails ownership verification. Prune removes fully owned
secrets only after ownership preflight and retains unlabelled secrets with a warning.
Any legacy secret replacement requires explicit provenance and consumer checks;
follow [MIGRATION.md](MIGRATION.md#legacy-podman-secrets).

## Delivery and validation

Use small end-to-end slices with an operator-visible acceptance criterion. For
each slice, exercise the packaged CLI as well as pure and process-boundary tests.
Assert argv, ownership failures, interruption, exit status, and compensation.

```bash
nix develop . -c dune runtest --root ocaml
nix develop . -c ./nix/test-mix-expo-source.sh
nix build .#nixploy
nix build .#checks.x86_64-linux.config-contract
nix build .#checks.x86_64-linux.cli-package-contract
nix build .#checks.x86_64-linux.cli-vm-smoke
```

These commands describe acceptance tooling, not a claim that the final integrated
build or VM check has passed. Retain deployment safety tests, including independent
clients, crashes, conservative error blocking, recovery, terminal behavior, exact
exit propagation, and no replay. A real remote deployment or runbook smoke test
requires a designated test target; never use a production application implicitly.

Commit and push validated task-owned changes according to
[.agents/skills/commit-and-push/SKILL.md](.agents/skills/commit-and-push/SKILL.md).
