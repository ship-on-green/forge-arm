# forge-arm

Puts a Forgejo repository on [continuous-delivery](https://github.com/ship-on-green/continuous-delivery).
`forgejo/forge-arm.sh <owner/name>` seeds the devenv and the workflows in a pull request, then applies
the branch protection, labels and collaborators. Run it inside `devenv shell`; `--help` lists its steps.

It arms with the cd-pipeline release that `devenv.yaml` pins.

- `forgejo/forge-arm-batch.sh` arms a list of repositories.
- `forgejo/forge-setup.sh` applies the forge settings alone.
- `forgejo/forge-setup-github.sh` applies and reads back the same kind of settings on a GitHub repository.
- `forgejo/forge-arm-lab.sh` arms sample repositories on a throwaway Forgejo and compares each with its
  golden. It needs no token. `--bless` rewrites the goldens.

## This repository's own pipeline

This repository runs on the pipeline it installs, on standard GitHub-hosted runners. The setup is not
finished: the pipeline cannot merge or release here until its GitHub App and Google Cloud access exist.

An admin of the repository applies the settings by hand, with their own `gh` login. No pipeline job does it.

```sh
gh label create merge-when-green --repo <owner/name>
forgejo/forge-setup-github.sh --app-id <the pipeline App's numeric id> <owner/name>
```

Run the script after `merge-request.yml` and `gates.yml` are on `main`, with the App installed: it requires
their checks, and a check that never reports blocks every pull request. `--help` lists the settings.

After that, only the App can move `main`. GitHub refuses its own merge button for everyone, an admin
included. To merge a pull request, put the `merge-when-green` label on it.
