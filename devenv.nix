{
  cd-pipeline = {
    forge.kind = "github";
    forge.runners.main.alternate.non-functional-requirements = "ubuntu-24.04";
    forge.secrets.commit = [ "CD_DIAG_ONE" ];
    forge.secrets.deploy = [
      "CD_DIAG_ONE"
      "CD_DIAG_TWO"
    ];
    records.prefix = "europe-west1-docker.pkg.dev/ai-ci-pipeline";
    records.namespace = "github-forge-arm";
    servingCheck = ''
      git cat-file -e "$CD_SERVING_REV^{commit}"
    '';
    verbs = {
      commit.tasks.smoke.exec = "echo smoke";
      artifact = null;
      deploy.tasks.source-member.exec = "exec cd-deploy-source-member";
      non-functional-requirements = null;
      acceptance.tasks.lab.exec = "echo lab";
    };
  };
}
