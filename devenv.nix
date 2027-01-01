{
  cd-pipeline = {
    forge.kind = "github";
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
