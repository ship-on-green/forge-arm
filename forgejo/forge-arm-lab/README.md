# The forge-arm lab

The lab runs the real `forgejo/forge-arm.sh` and `forgejo/forge-setup.sh`
against a throwaway Forgejo, and compares what they do with a reviewed golden
per repository shape. Run it before you merge a change to either script:

```sh
devenv --profile forge-arm-lab shell -- forgejo/forge-arm-lab.sh
```

The run takes about three minutes and needs no token. It starts Forgejo on a
free port of 127.0.0.1 under a `mktemp` directory, with sqlite and two users,
`rob` and `cd-pipeline`. It never reaches `forgejo.clarob.uk`. The corpus
names the lab forge in place of that forge, git sends that forge's URLs to a
dead local port, and the lab stops if the arm prints the name. The lab
removes the directory when it exits.

## What one shape does

1. The lab puts this working tree on the lab forge as `rob/continuous-delivery`,
   tagged `v1.99.0` and `stable`. The arm runs with `CD_PIPELINE_REF=v1.99.0`.
2. It creates `rob/<shape>` and puts the shape's corpus on `main`.
3. It runs the arm. If the arm opens a seed pull request, the lab runs the arm
   again with the pull request open, merges it as `rob`, and runs the arm a
   third time. If the arm opens none, the lab runs it once more to show that a
   second run changes nothing.
4. It records the arm's output and exit code, the files on `main` and on
   `forge-arm-seed`, and the repository settings, collaborators, protections,
   secret names and pull requests.

The golden replaces the lab URL with `@FORGE@`, the mirror rev with
`<cd-rev>`, and the pin and lock rev of this repository's own `devenv.yaml`
and `devenv.lock` with `<cd-self-pin>` and `<cd-self-lock-rev>`, and a
`/nix/store/<hash>-source` path in a Nix error with `/nix/store/<source>`. In `upgrade` it replaces the
rev of `OLD_ARM_REV` with `<old-arm-rev>` first, so that golden does not move
when this repository moves its own pin. A file shows
as `same as rob/continuous-delivery` or `as the fixture` when its blob is
identical. A `devenv.lock` shows as its input names and its `cd-pipeline`
lock, because its `nixpkgs` lock moves on its own.

## The shapes

Each shape runs the arm, except `queue-stop`. That shape builds
`cd-merge-queue` from this tree with `cargo` and runs it against the lab
forge, as `cd-pipeline`, to check that the queue and Forgejo agree on which
pull request can merge.

| Shape | Corpus layers | What it shows |
| --- | --- | --- |
| `new` | none, `--create` | a new repository |
| `new-pytest` | `new-pytest` | a new repository with a pytest suite |
| `new-bun` | `new-bun` | a new repository with a bun suite |
| `workload-pruner` | `workload-pruner` | an adopter armed before the generated gate callers: the arm writes the acknowledgement gate caller to `main`, and the seed replaces the hand-written freeze gate and adds no missing caller, because the adopter's pin bump writes them |
| `proton-drive-mount` | `proton-drive-mount` | an adopter with hand-written callers and a records prefix under the shared registry |
| `hand-written` | `proton-drive-mount`, `hand-written` | hand-written callers with the records config already correct: the seed replaces each hand-written caller, and names the local actions no workflow uses after it |
| `fos-rulings-research` | `fos-rulings-research` | an adopter armed before the generated gate callers: the arm writes the acknowledgement gate caller to `main`, and the seed replaces the hand-written freeze gate and adds no missing caller, because the adopter's pin bump writes them |
| `records-under` | `workload-pruner`, `records-under` | a records prefix under the shared registry |
| `records-set` | `workload-pruner`, `records-set` | a nested `records` attribute set |
| `records-computed` | `workload-pruner`, `records-computed` | a records prefix that is not a literal |
| `records-none` | `workload-pruner`, `records-none` | no records config |
| `pin-old` | `workload-pruner`, `pin-old` | a pin older than v1.8.0 |
| `pin-branch` | `workload-pruner`, `pin-branch` | a pin at a branch |
| `pin-no-train` | `workload-pruner`, `pin-no-train` | a pin and lock at `v1.66.1`, the last release before `v1.67.0`, which has no `gates.yml`: the arm refuses it. A pin older than the newest callee is refused the same way whichever callee it lacks, so one shape at the boundary covers the refusal |
| `lock-old` | `fos-rulings-research`, `lock-old` | a lock older than v1.8.0 |
| `stale-caller` | `fos-rulings-research`, `stale-caller` | a caller pinned at a rev other than the lock |
| `upgrade` | none, `--create` | the arm of `v1.67.1` arms the repository with `CD_PIPELINE_REF=v1.67.1`, and its seed pull request merges. Then this arm takes over a repository that an old arm armed |
| `cd-self` | the mirror | `rob/continuous-delivery` itself |
| `empty` | none, made with no first commit | an empty repository: the arm writes `README.md` to `main` as its first commit |
| `queue-stop` | none | not the arm: the real `cd-merge-queue` with a stop that a later push made stale (MAC-1702). Forgejo refuses the merge, the queue does not board the pull request and takes it off the train, and it boards once `rob` dismisses the stop |

The `workload-pruner`, `proton-drive-mount` and `fos-rulings-research` layers
are copies of those repositories' pipeline files, read once from the real
forge. Their cd-pipeline pins and caller revs were then moved to `v1.67.0`,
the first release with `gates.yml`. Each file ends in `.in`, so the tree lint does not read it as a
workflow or a Nix file. The lab writes each layer over the one before it.

The `upgrade` shape runs the old arm with the caller manifest and the
`cd-forge-workflows` of this tree's profile, because the lab cannot enter the
old tree's devenv shell. The seeded devenv pins the old release, so the seed
is checked against the old release. When a new release changes what the arm
seeds, move `OLD_ARM_REV` to a release whose seed this tree still accepts,
then bless `upgrade` and read its diff.

## Forgejo version

The `forge-arm-lab` profile takes Forgejo from the devenv lock: 17.0.3 on
2026-12-19. The real forge ran 16.0.6 on that day. A fault that only one of
the two versions has can pass the lab. When the real forge or the lock moves
to a new version, update this note.

## Kill rate

Each row puts the bug of one past fix back into the arm of this tree, by hand,
and runs the lab on the result. The tests of each fix's day missed its bug.
The lab kills a mutant when one or more shapes differ from their golden.

| Fix | The bug | The mutant | Shapes that differ |
| --- | --- | --- | --- |
| `f546d61` (#1356) | the queue boards a pull request with a stop that is not dismissed, and it holds the train | `stops` keeps no review | `queue-stop` |
| `c1fa35b` (#920) | the seed names the coverage script after the suite, not `<language>.<tool>` | `nix_head` takes `$seed_suite` | `new-pytest`, `new-bun` |
| `b351193` (#874) | the seed runs no pytest or bun suite | `seed_suite=none` after `detect_suite` | `new-pytest`, `new-bun` |
| `498ff19` (#872) | an old `devenv.lock` stays, so the gate profile is missing | `check_existing_lock` returns at once | 14, `lock-old` among them |
| `de428ce` (#845) | the gate goes in the seed pull request, not on `main` | `plan_file` in place of `plan_main_gate` | `new`, `new-pytest`, `new-bun`, `cd-self` |
| `c267c9d` (#812) | the seed puts the repository name in `records.prefix` | one `records.prefix` with the name, no `records.namespace` | `new`, `new-pytest`, `new-bun` |
| `d5fba49` (#808) | the seed adds `.devenv/` to `.gitignore` | the seed plans a `.gitignore` | `new`, `new-pytest`, `new-bun` |
| `b476371` (#807) | whitespace in `CD_PIPELINE_REF` goes into the input URL | no trim, no refusal | none: the lab gives a clean ref |
| `77db1ac` (#802) | the seeded verbs fail the seeded merge-request caller | no `servingCheck`, `commit` and `artifact` left at their defaults | `new`, `new-pytest`, `new-bun` |
| `f82f47e` (#797) | the arm writes to `main`, not to a seed pull request | `branch_put` writes to `$BRANCH` | `new`, `new-pytest`, `new-bun`, `lock-old`, `stale-caller` |
| `25aed3f` (#794) | the arm seeds no devenv | `seed_devenv` returns at once | `new`, `new-pytest`, `new-bun` |

The lab kills 10 of the 11. `forge-arm-ref-test.sh` covers the one it misses.

## Change a golden

When a change to the arm changes what a shape gives, the lab prints the
`diff -u` and exits 1. Write the new goldens, then read their diff before you
commit it:

```sh
devenv --profile forge-arm-lab shell -- forgejo/forge-arm-lab.sh --bless
git diff forgejo/forge-arm-lab/golden
```

Name shapes after the options to run only those shapes.
