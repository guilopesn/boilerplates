# Updates Kubernetes Deployment's Image Version

GitHub Actions workflow, triggered manually with the new version, that updates the image version of a Kubernetes deployment manifest in another (GitOps) repository and pushes the change

## How to use

Edit the environment variables in the [workflow file](./update-kubernetes-deployments-image-version.yml) and copy it into the `.github/workflows` directory of your repository.
