# Build Image and Publish to Registry

GitHub Actions workflow that, on every tag push, builds the repository Dockerfile and publishes the image to the GitHub Container Registry (ghcr.io), tagged with the git tag

## How to use

Edit the environment variables in the [workflow file](./build-image-and-publish-to-registry.yml) and copy it into the `.github/workflows` directory of your repository.
