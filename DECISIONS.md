# Decisions

Why the repository is shaped the way it is, newest first. Each entry is a
decision someone might otherwise undo without knowing what it cost. The rules
that follow from them are in [CONTRIBUTING.md](CONTRIBUTING.md).

A new decision is added here in the PR that makes it.

---

### edge.sh keeps or refuses what it does not manage, and never replaces it

2026-12-24 · #125

Cloudflare's updates replace the whole object, and edge.sh sent only the part it
knew. A second hostname on a tunnel took the first offline; a policy lost its
`require` and `exclude`, which made the gate weaker; `--replace-dns` deleted a
domain's mail records. So an update now starts from what is there: the tunnel's
other rules and settings, and the policy's other fields, are copied into it.

What cannot be merged is refused by name, before anything is changed: a tunnel
configured by a local YAML file, a hostname with NS records, a second policy, two
policies with the managed name, an include rule that is not a service token.
Keeping such a rule would leave a way past the tokens; removing it would undo
something a person set up. Neither is the script's to decide.

### Destructive and lockout-prone steps check the effect, not the path or the file

2026-12-24 · #122, #123, #124

An audit found one mistake in three places: acting on something other than what
had been checked. `harden` looked for a key, not for whether sshd would accept
it, and reported steps done because their commands had run. `cleanup` listed
paths and deleted by path, so a symlink, junction or newline in between sent the
delete elsewhere.

- `harden` asks sshd, ufw, systemd and apt for the effective state, and keeps
  password login whenever it is unsure. Its StrictModes check is stricter than
  Debian's sshd (which tolerates a private group), because a wrong "no" only
  leaves passwords on. `PermitRootLogin` is tightened only from `yes`.
- The same goes for what cannot be known from the host: which address the
  operator comes from, or what an `AuthorizedKeysCommand` returns. A host that
  relies on those keeps its passwords and exits 1, which is a nuisance; the
  first version assumed the best there and still locked people out in review.
  Key options are a list of harmless ones, so an unknown one counts as a no.
- `PATH` loses its relative entries instead of being fixed: a fixed one would
  hide the tools `inventory` looks for, and the tests' stubs.
- `server.sh cleanup` starts `find` at a directory no user can replace and
  deletes with `-execdir`. `rotated-logs` lists the names logrotate gives instead
  of excluding known databases: the next database's names are not known.
- `server.ps1 cleanup` deletes through a handle opened without following links,
  using Win32 calls compiled by `Add-Type`. PowerShell has no cmdlet that can,
  and checking the path first only narrows the race.

### A module is a subject, and what it does is an action

2026-10-01 · #69, #70, #73, #74

The module names had become a mix — verbs (harden, cleanup), nouns
(inventory, secrets), words too broad for what they covered (upgrade,
database, access). Settled on `<subject> <action>`, like `gh pr create`: one
script per subject, the action as its first argument — `server.sh harden |
cleanup | inventory`, `container.sh upgrade`, `db.sh maintain`, `edge.sh
tunnel | access`, `secrets.sh env`, `vmlab.sh create | …`.

One file per subject rather than per action, so a fetch is still one
standalone, checksummed file. Subjects stay neutral — `edge`, not `cloudflare`
— and the vendor stays a `--provider`, as decided for v4.

Each old script moved unchanged into an action function (PowerShell: a
scriptblock with its own `param` block), its header becoming the action's
`--help`, and the test suites — changed only in how they call the script — were
the check. They caught what moving did change: in PowerShell, `$script:` inside
an action means the file's scope, and an empty array returned from a function
is no longer turned back into an array by the script's typed parameter; one
silenced a failure, the other broke `-Only`.

`server.sh harden`, never tested automatically before, now runs for real on
every PR on CI's disposable Ubuntu runner — including a new key login after
hardening.

### Scripts brought in are named for what they do, and their secrets handled as data

2026-10-01 · #55, #63, #65

Three more came over from the project this repository was extracted from:
its Cloudflare tunnel script, and its PocketBase upgrade and maintenance
scripts. Read again rather than copied, two of them turned out to be more
general than their names: the upgrade's value — a consistent snapshot, a
rollback of the image *and* the data — holds for any containerised service,
and the maintenance is SQLite's. So they are `upgrade/` and `database/`, with
PocketBase as `--app pocketbase`, the same way a vendor is a `--provider`.

Each had ways of handling secrets that the rules here forbid, and each is
fixed rather than carried over: an env file `source`d — run as shell — is
read as `KEY=VALUE` data; a password put into JSON with `printf` and handed to
curl as an argument goes on stdin, JSON-escaped; a heartbeat URL taken from the
environment, which is a credential too, comes from a file. The tunnel script
also replaced any DNS record at its hostname without a word; it now refuses
one that is not its own unless told.

### cleanup reports first, and asks before anything that might be wanted

2026-10-01 · #49, #50, #52, #54, #58, #60

A cleanup script is easy to write and easy to make dangerous. Every run
reports what each category would free; only `--apply` / `-Apply` deletes, and
then each category is sized again so "freed" is measured. The owning tool does
the work where there is one. Categories split in two: safe ones run by default
(caches, old temp files, an oversized journal, old logs, dumps, thumbnails);
ones that remove something wanted on some machines — Docker images, packages,
snap revisions, the Windows component store, the Recycle Bin, package
caches — run only when named.

Numbers have to be honest. Docker's images were first sized by adding up
their sizes, which counted shared layers once per image and promised twice
what pruning frees; they are sized by unique size now. The journal was
reported reclaimable after every run, though only archived files can be
vacuumed. DISM gives a package count but no bytes, so the Windows component
store shows its size as unknown until cleaned rather than an invented figure.

While developing it, a `--apply` meant to check a message was run against the
development machine's own Docker and pruned its dangling images. Since then a
destructive mode is only ever exercised against fakes, a `--root` copy or a lab
VM — now a rule in CONTRIBUTING.

### Windows: ops-get.ps1, PowerShell 5.1, ASCII, and a Windows CI job

2026-09-30 · #44

The first Windows module needed a way onto Windows with the same guarantees,
so `ops-get.ps1` is a twin of `ops-get`: pinned, `SHA256SUMS` first, fail
closed, `MANIFEST` verified, `-List` marking what does not run here. It targets
Windows PowerShell 5.1 because that is what is on every Windows machine, and is
tested under 5.1 and PowerShell 7 on GitHub's Windows runners — there is no
Windows machine here, and a claim of `windows` needs one.

Two things found on the way are now rules. PowerShell files are ASCII: 5.1
reads BOM-less UTF-8 as Windows-1252, and the em dash in one of ops-get.ps1's
error messages would have ended its string early. And `pwsh -Command` runs any
extra arguments as part of the command: the first version of the release's
parse check executed `ops-get.ps1` instead of parsing it.

### A result that is partly wrong is never saved as the whole

2026-09-30 · #42

`inventory.sh` saves every scan and reads it back later. Testing it found that
one package manager failing to answer stopped the whole scan with no message.
Now a collector that fails is named, the rest is still shown, the run exits
`1` — and the list is not saved, since a later run would read a partial list
back as the truth. The same rule protects the file itself: it is never written
over a file that is not an inventory.

Two things from real systems shaped the output. apt calls every package
"local" when it has no package lists, as in most container images, so that
case is detected rather than reported as hundreds of hand-installed packages;
and apt drops the "automatic" flag for any package with an update, so whether a
package was installed on purpose comes from `apt-mark` instead.

### --list shows every script, marking what does not run here

2026-09-30 · #39

Windows may be supported later, so a user needs to see what runs on their
platform. The choice was between listing only what runs here and listing
everything with a mark; marking won, because a hidden module looks like one
that does not exist. Each script declares its platforms in a header line —
only those it has been run on, so everything says `linux` until another
platform is actually tested. The release turns them into a `MANIFEST`,
checksummed like any asset, since a list saying "runs here" is a claim.

The release commands moved into `build-release`, run by both the workflow and
a person, instead of two copies of the same steps that could drift.

### Modules are named for the capability; the vendor is a provider

2026-09-30 · #36

`bws-env.sh` was named after Bitwarden's CLI and the file format it produced,
`cf-access.sh` after an abbreviated vendor — both carried over from where they
came from without being revisited. Names are now the operational capability,
from this repository's point of view: `access/access.sh` gates a service,
`secrets/secrets.sh` gets an environment's secrets. Cloudflare and Bitwarden
became `--provider`, the same pattern as the OS for `harden.sh`: a future
provider is a branch in the same script, not a new script and not a breaking
change. Renamed scripts are a major version, v4.0.0.

### ops-get lists a release, explains what is missing, and takes flags

2026-09-29 · #33

Using v2.0.0 on a fresh server: with no arguments `ops-get` printed a shell
error with a line number; there was no way to see which scripts a version had;
and a fetch in the seconds before v2.0.0 was published reported "no harden.sh
in v2.0.0" when the whole release did not exist yet. It now fetches
`SHA256SUMS` first — the proof and the table of contents — says when a version
is missing or still being published, names the scripts a release has, and
lists them with `--list`.

`OPS_REPO` and `OPS_BASE_URL` became `--repo` and `--base-url`, finishing #24.
Removing them is breaking, so this went straight to v3.0.0 rather than a
v2.1.0 with a deprecation period: v2.0.0 was minutes old.

### Every input is a flag; secrets come from files, never argv

2026-09-29 · #24, #25, #26, #27, #28

Modules read their inputs from environment variables. A misspelt one
(`HARDEN_ALOW`) was silently ignored, a value could leak in from an unrelated
`export`, and the command that ran did not show what it used. Every input
became a flag; unknown flags are errors.

Secrets are the exception to "a flag with a value": argv is readable by every
user through `ps`. They come from `--…-file`, or `-` for stdin. Converting
`cf-access.sh` showed the rule has to reach child processes too: it had been
passing the API token to `curl` as `-H "Authorization: Bearer …"` on every
request. A `curl` shim logging its argv found the token in 36 of 38 calls;
after the change, in none.

### One vmlab script, named for what it does

2026-09-29 · #17, #18

Four scripts were named after tools in a `create-vm.<provider>.<ext>` scheme
that was never finished; two names said `virt-manager`, which none of them
used. A single VM turned out to be a lab of one, so the sudo + `virt-install`
path was folded into `vmlab.sh` with its useful part (Launchpad keys) and
removed.

Renamed without compatibility aliases: published releases never change, so
anyone pinned to v1.x keeps working, and aliases would be duplicate code to
maintain. A rename is a major version.

### Tests run the real script against stubs, and must be shown to fail

2026-09-29 · #19, #22

Until then everything was verified by hand on VMs: thorough, not repeatable.
From the project these scripts came from: a test runs the real script against
a stub server or a fake CLI, never a copy of its logic. Tests live in their
module's `tests/` and are never release assets.

Each suite is mutation-checked — break the guarded behaviour, watch it fail.
That is how two bugs were found in the Cloudflare script brought over for
#20: `set -e` does not see a failed `$(…)` in a here-string, and does not apply
inside `$(…)` at all without `inherit_errexit`. Both let a failed API call
carry on with an empty token id.

### Reproducible releases; ops-get's own hash in the README

2026-09-29 · #3, #16

v1.1.0 was built both by the release workflow and locally from the same signed
tag; the `SHA256SUMS` were identical. When Actions is unavailable — it was, for
a while — the local build is the documented fallback, not an improvisation.

`ops-get` cannot verify itself, so its SHA-256 is printed beside the download
command. That hash is fixed before the tag exists, and trusting it means
trusting this repository — which is what trusting the release already meant.

### Changed defaults are a major version

2026-09-29 · #2, and in hindsight

v1.1.0 changed vmlab's default VM name prefix (`mon-` to `vmlab-`) in a minor
release. Nothing was published that depended on it, but it was a breaking
change under the wrong number. Since then: a changed default, like a renamed or
removed script or flag, is a major version.

### Verify on real machines; report the machine's actual state

2026-09-29 · #6, #7, #8, #9, #12

Running v1.0.0 on lab VMs the way a user would found problems that reading had
not, and every one had exited `0`:

- the firewall allowed port 22 while sshd listened on 2222 — locked out
- password SSH was disabled for an operator with no key — locked out
- an earlier sshd drop-in overrode the change, which was reported as done
- a firewall rule ufw rejected was reported as added
- fail2ban did not start on Debian 12, and banned the wrong port elsewhere
- apt was locked on a freshly booted server, the one time this script runs
- vmlab printed the previous lab's IP addresses

Hence: exit non-zero whenever a step was declined or failed; read the result
back from the system (`sshd -T`, `ufw status`, `systemctl is-active`) instead of
trusting that a file was written; and test on Ubuntu and Debian VMs before
merging anything that touches a host.

### One script per capability, branching by OS family inside it

2026-09-29 · #6

To support another distribution later, the choice was a script per
distribution, a dispatcher fetching one, or one script branching inside.
`harden.sh` reads `/etc/os-release`, refuses an unimplemented family before
changing anything, and keeps what differs behind one function. A dispatcher was
ruled out: `ops-get` verifies exactly one file, and anything that file fetched
would run unverified.

### Every module is fetched with ops-get, including those for your own machine

2026-09-29 · #1, #4

The module table said servers get scripts with `ops-get` and workstations
clone the repo. Two ways meant two sets of instructions, and one skipped the
checksum. This repo exists to hand out single, pinned, checksummed files; clone
it to work on it.

### Every change is an issue and a PR; everything is written in English

2026-09-29

Nothing lands on `main` directly. One problem, one issue, one PR that says how
it was verified. Code, comments, commits, issues and PRs are in English.

### One folder, one capability, one README

2026-09-29 · 10d3315

The first layout split scripts into `remote/` and `local/`, which is a property
of a script, not a way to organise a repository. Folders became modules, each
with a README covering every option and what it changes on the machine. The
root README is only about `ops-get`.

### Pinned releases, verified, and no "latest"

2026-09-29 · b321082, 8926bbf

The scripts were extracted from a real deployment so they could be reused
anywhere. They are distributed as flat release assets with a `SHA256SUMS`, and
`ops-get` fetches one, verifies it and fails closed — a provisioning run that
stops loudly beats one that configures a host with the wrong bytes. There is no
"latest": a consumer pins a version or does not run. Flat assets mean script
names must be unique across modules, which the release enforces.

The repository stays public. Fetching from a private release needs a token,
and putting a GitHub token on every host you are about to harden is worse than
the problem it solves.

What runs on a target host is shell with no dependencies: a fresh server is
where you cannot install a runtime first.
