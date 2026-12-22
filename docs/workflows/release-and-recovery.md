# Workflow: Release & Recovery

How `godspeedai/swe_seed` turns merged changes into a published GitHub Release, and how to recover when a release run fails part-way. The workflow definition is [.github/workflows/release.yml](../../.github/workflows/release.yml); the packaging it calls is [.github/workflows/native-candidate.yml](../../.github/workflows/native-candidate.yml).

---

## 1. Summary

This workflow keeps a release hidden until its packages are attached and verified. Merging the release-please PR creates a **draft** GitHub Release; the workflow then builds the native packages from exactly the release commit, waits for a green `just ci` run on that same commit, verifies and attaches every package, and only then publishes the draft. Publishing is also what creates the git tag, at the commit whose packages and CI were verified. The workflow cannot stop someone with write access from publishing the draft or creating the tag themselves; it detects both, fails, and R6 says what to do. Nothing is published to crates.io or npm.

A run that fails before publication leaves a hidden draft behind (R6 covers the one failure after it). Any later push to `main`, or a manual dispatch of the Release workflow on `main`, resumes it automatically: the workflow finds the single pending draft, re-verifies its commit, rebuilds the packages, and publishes.

---

## 2. Sequence (fresh release)

1. **Release PR merge**: release-please keeps a release PR open (version bumps in `Cargo.toml`/`Cargo.lock`/manifest). Merging it does not tag anything.
2. **Draft creation**: the next push to `main` runs `release-please`, which creates a **draft** release (`draft: true` in `.github/release-please-config.json`) named `vX.Y.Z`, pinned to the release PR's merge commit. The draft is invisible to non-maintainers and has no tag yet.
3. **Resolve**: the workflow verifies the release commit (40-hex SHA, reachable from the default branch, tag/commit identity if the tag already exists) and emits `mode`, `sha`, `tag`, `version` as job outputs. It refuses while another draft is already pending (see R3), so an older release is never left behind to be published after a newer one. A lookup GitHub did not answer (the release list, the tag) stops the run: the decision is made on a complete answer or not at all.
4. **Packages**: `native-candidate.yml` is called with `ref: <release sha>`; five native runners build, smoke-test, and upload the archives, `.deb` packages, and `SHA256SUMS` as artifacts.
5. **CI gate**: in parallel, the workflow waits (up to 35 minutes) for the `ci.yml` **push** runs on exactly the release commit to complete, and fails closed unless at least one succeeded. Only a push run counts, because it checks out the pushed commit itself; a pull request run with the same head commit checks out a synthetic merge. Because `ci.yml` runs on every push to `main`, the release commit already has such a run.
6. **Verify**: first the `publish` job checks that the release is still the draft for the release commit. If another run has published it meanwhile, its tag names that commit and every package is attached, the job succeeds without writing anything; any other state is refused. Then it checks every expected package is present, that each archive/`.deb` carries the released `VERSION`, and that `SHA256SUMS` verifies.
7. **Attach and publish (creates the tag)**: one last step reads the release and the tag again, immediately before the first write, and refuses unless the release is still the draft for the release commit and the tag is absent or names it. (Only runs of this workflow are serialized with each other; a person or another integration acting on the release in between is caught here.) It attaches the packages with `gh release upload`, reads the release and the tag once more, refuses to go on unless the draft holds exactly the expected packages, then publishes with `gh release edit <tag> --draft=false --target <sha>`, which creates the tag at the release commit. GitHub does not move a tag that already exists, so if one created at another commit in the meantime is seen by that second read, nothing is published. One created after it is not seen until the release is public. The tag is read once more after publication: the run fails, and says so, if the release names another commit than its packages. This is the last step, so this workflow makes the release public only with complete, verified packages. If that last read finds another commit, the release is already public and must be hidden by hand (R6).

---

## 3. Sequence (resume)

When a run does not finish, the draft remains. The next trigger of the Release workflow (a later push to `main`, or `workflow_dispatch` on the default branch) resolves to `resume` mode:

1. List draft releases via the GitHub API and filter to the release grammar `vX.Y.Z` (manual drafts with other tag names are ignored).
2. If exactly one pending draft exists, take its `target_commitish` as the release commit and run the same verify -> packages -> ci-gate -> publish path as a fresh release.
3. If zero drafts exist, the run is a no-op. If more than one exists, the run fails closed and lists them. Delete the stale ones (see R3); publishing one by hand would make it public without its packages and without the CI gate.

There is no caller-typed ref input anywhere: the only commit a run may build is the release commit resolved from release-please or the draft itself.

---

## 4. Recovery procedures

All commands assume `GH_REPO` is set or you are in a checkout.

### R1: A package build or the publish job failed

The release is still a hidden draft, unless the publish job failed or was interrupted at or after its last write: then look first whether it is public (`gh release view <tag> --json isDraft`), and if it is, follow "Public, but the run did not say ..." in R6. For a draft, rerun by dispatching the workflow on the default branch, or just wait for the next push to `main`:

```bash
gh workflow run release.yml --ref main
```

### R2: The CI gate failed because `just ci` was red (or cancelled) on the release commit

The gate never publishes without a green CI run on exactly the release commit. Fix forward with a new release PR, or rerun the CI run for that commit, then dispatch as in R1. A fix-forward has one more step: delete the failed release's draft (as in R3) **before merging the new release PR**. The resolver refuses to start a new release while an older draft is pending (see R3), so merging first leaves both as drafts and the new release's run fails at the resolver:

```bash
gh run list --workflow ci.yml --commit <release-sha>
gh run rerun <run-id> --failed
gh workflow run release.yml --ref main
```

### R3: More than one pending draft ("found N pending draft releases, expected exactly one", or "another pending draft release exists besides vX.Y.Z")

A draft stays behind when its own run never finished. The resolver refuses to resume while more than one is pending, and refuses to start a fresh release while an older one is pending (publishing the newer one would leave the older one behind, for a later run to publish out of order). Delete every stale draft you do not intend to finish (a draft has no tag yet, so deleting it leaves nothing else behind), then dispatch as in R1:

```bash
gh release list --json tagName,isDraft
gh release delete <tag> --yes
```

Keep exactly one pending draft for the release you want to complete.

### R4: Abandoning a release

Delete the draft as in R3. The version was already recorded in `.github/release-please-manifest.json`, so release-please will not recreate the draft on its own; recreating a release for the same or a later version is a manual task (create the draft or cut a new release PR).

### R5: Rerunning a Release run

- `gh run rerun <run-id> --failed` reruns only the failed jobs. A resolver job that succeeded keeps its answers, so the run finishes the release it resolved, in its original mode; the resolver does not run again.
- `gh run rerun <run-id>` (all jobs) runs the resolver again: `release-please` reports no new release, and the run proceeds in `resume` mode, which looks for a pending draft. If the release is already public there is none: the run succeeds without building, publishing or checking anything, and says nothing about that release.

Neither writes to a release that is already public. When the `publish` job runs for one (`--failed`, or a release published while the run was building), it finds the release published, checks that its tag names the commit it built and that it holds exactly the expected packages, and succeeds without writing anything; otherwise it fails (R6). It never replaces the packages of a public release.

### R6: A release needs repair by hand

Some failures leave a state the workflow does not repair itself. Dispatching as in R1 before the repair does not help.

- **"was published, but its tag points at ..."**: another integration created the tag between the last check and the publication. The release is public under the wrong commit. Hide it first, then settle which commit the tag must name and correct or delete the tag, then dispatch as in R1:

  ```bash
  gh release edit <tag> --draft=true
  ```

- **"was published, but it does not hold exactly the verified packages"**: someone changed the release's files in the instant of publication. Turn it back into a draft with the same command, delete any file marked `not verified` as below, then dispatch as in R1; the run attaches the missing ones again.
- **Public, but the run did not say `published <tag> at ...`**: the run was interrupted, or GitHub did not answer, after the publication and before its last check. Rerun the failed job: `gh run rerun <run-id> --failed` checks the tag and the list of files, and writes nothing. (A new dispatch does not look at a public release.) If GitHub no longer offers that rerun, compare by hand: `gh release view <tag> --json assets` with the list `PACKAGES` in `release.yml`, and `git ls-remote origin "refs/tags/<tag>*"` with the release commit.
- **"is already published, but does not hold exactly the verified packages"**: a package is `missing`, usually because someone published the draft by hand before its packages were attached, or a file is `not verified` because this workflow did not build it. Delete a file that is not verified as below. Turn it back into a draft with the same command and delete the tag that publication created (`git push origin :refs/tags/<tag>`) if it names the wrong commit, then dispatch as in R1.
- **"the draft ... does not hold exactly the verified packages"**: the release is still a draft. For a file marked `missing`, dispatching as in R1 is enough. A file marked `not verified` was not built by this workflow, usually because the draft was recreated by hand. Delete it, then dispatch as in R1:

  ```bash
  gh release delete-asset <tag> <file> --yes
  ```

---

## 5. States

| State         | Meaning                                                              | Visible publicly | Tag exists |
| ------------- | -------------------------------------------------------------------- | ---------------- | ---------- |
| pending draft | Draft `vX.Y.Z` created, packages not yet verified and attached       | no               | no         |
| published     | Draft published after verify + upload; tag created at release commit | yes              | yes        |
| none          | No pending draft; Release workflow runs are no-ops                   | n/a              | n/a        |

---

## 6. Guarantees

- A release this workflow publishes has exactly these packages attached: five native archives (`x86_64`/`aarch64` Linux `.tar.gz`, `x86_64`/`aarch64` macOS `.tar.gz`, `x86_64` Windows `.zip`), two `.deb` packages (`amd64`, `arm64`), and `SHA256SUMS`.
- Every package was built from the release commit, the one the tag points at. A tag that exists and points elsewhere stops the run, in the resolver and again right before publication.
- `just ci` (the repo's CI union on Linux) was green on exactly that commit, on a run that checked out that commit (a push run).
- A run writes only to the draft it resolved, for the commit it built, and reads the release and the tag again in the step that writes. It never replaces the packages of a public release.
- The run never reports success for a release whose tag names another commit than its packages: the tag is read once more after publication.
- A lookup GitHub did not answer stops the run. No decision is made on a partial answer: an unreadable release list is not "no draft pending", and an unreadable tag is not "no tag yet".
- A run that fails before publication leaves the release hidden. One exception makes a failed run's release visible: someone else creates the tag or changes the release's files after the last check, in the instant of publication. Both are read again after it; the run then fails and says so, and the release must be hidden by hand (R6).
- A run never reports success for a public release that lacks a package. It compares the names of the attached files; it does not download and verify the files of a release another run published.

---

## 7. Out of scope

- crates.io and npm publishing: intentionally not part of this workflow.
- Non-Linux `just ci` coverage: the CI gate waits for `ci.yml`, which runs on `ubuntu-latest`; platform coverage comes from the native smoke tests in `native-candidate.yml`.
