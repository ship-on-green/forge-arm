{
  pkgs,
  lib,
  inputs,
  ...
}:
let
  # The release devenv.yaml pins, which forge-arm.sh pins a new repository at. CD_TREE is a store
  # path, not a checkout with tags, so the shell names the release.
  pinnedRelease = builtins.head (
    builtins.match ".*ref=refs/tags/(v[0-9]+\\.[0-9]+\\.[0-9]+).*" (builtins.readFile ./devenv.yaml)
  );
  unitTests = builtins.filter (lib.hasSuffix "-test.sh") (
    builtins.attrNames (builtins.readDir ./forgejo)
  );
in
{
  # skopeo reads and writes the acceptance record. The rest are what the scripts and the lab call.
  packages = [
    pkgs.curl
    pkgs.forgejo
    pkgs.gh
    pkgs.git
    pkgs.jq
    pkgs.shellcheck
    pkgs.shfmt
    pkgs.skopeo
    pkgs.util-linux
    pkgs.yq-go
  ];

  # forge-arm.sh arms a repository with the release this repository pins, so a pin bump runs the lab
  # against the new release.
  env.CD_TREE = "${inputs.cd-pipeline}";
  env.CD_TREE_RELEASE = pinnedRelease;

  cd-pipeline = {
    forge.kind = "github";
    records.prefix = "europe-west1-docker.pkg.dev/ai-ci-pipeline/github-records";
    records.namespace = "forge-arm";

    # A green main run cuts the release and promotes it with no one asked.
    automaticPromotion = true;

    # The freeze manifest marks this file frozen, and the gate has no stop for a frozen path of its own.
    acknowledgementGate.triggers.required-contexts-check.task = "forge-arm:required-contexts-stop";

    servingCheck = ''
      git cat-file -e "$CD_SERVING_REV^{commit}"
    '';

    verbs = {
      commit.tasks = {
        shell-lint.exec = ''
          files=(forgejo/*.sh forgejo/forge-arm-lab/*.sh)
          shellcheck -x --severity=warning -- "''${files[@]}" && shfmt -i 2 -ci -d -- "''${files[@]}"
        '';
        required-status-contexts.exec = "exec forgejo/forge-arm-lab.sh --required-contexts";
      }
      // lib.genAttrs' unitTests (
        name: lib.nameValuePair (lib.removeSuffix ".sh" name) { exec = "exec bash forgejo/${name}"; }
      );
      artifact = null;
      # Nothing is published: a promotion moves the stable tag to the release.
      deploy.tasks.source-member.exec = "exec cd-deploy-source-member";
      non-functional-requirements = null;
      acceptance.tasks.lab.exec = "exec forgejo/forge-arm-lab.sh";
    };
  };

  tasks."forge-arm:required-contexts-stop".exec = ''
    changed=$(git diff --no-renames --name-only "$BASE_REF" "$HEAD_REF" -- forgejo/forge-arm-lab/required-contexts.sh) || exit 2
    [ -z "$changed" ] && exit 0
    echo "This merge request changes $changed, the check that an armed repository still gets every status its main branch requires."
    exit 1
  '';
}
