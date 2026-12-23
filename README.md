# DNP CORE

This package contains other core packages versions, so if something went wrong in a new release of the DAPPMANAGER, this package has the capability to solve these kind of problems.

Its main objective is to run shell scripts to improve and patch possible errors. This scripts may modify or not some parameters of the host machine. It uses a docker option to run shell commands in root mode.

![](DNP_CORE.jpg)

## Releases

The versions that core pins come from the chain, because nodes install what the package's APM repo returns and a GitHub release exists before its version is published.

1. **Propose release** runs every hour. When a pinned package has a newer version on-chain than the one the on-chain core pins, it opens or rewrites the pull request `release/next` with the new pins and the next core version. Its description lists every change and says whether nodes will auto-update.
2. The **Build** workflow comments an install hash on that pull request, so the release can be tried on a node first.
3. Merging the pull request is the approval. **Release** builds that commit and creates the GitHub pre-release with the signing link. It refuses pins that are not on-chain, pins lower than the ones already released, and a version that is not the next one after the latest on-chain.
4. A maintainer signs and publishes through the link in the pre-release.

To release changes under `src/` when no pin moved, run **Propose release** by hand with `force`. Its other inputs choose a minor or major bump and pin a version by hand instead of the on-chain latest.

To build core together with packages that are still waiting for their signature, pin them with `overrides`, merge, and run **Release** by hand with `allow_unpublished_pins`. Sign those packages before core.

The logic lives in Tropibot's `release-runner`, which the workflows run from the `dappnode/tropibot` image. It reads published versions from the DApp Explorer subgraph and treats a subgraph that is behind the chain, or unreachable, as an error and not as "not published". `plan` only edits `dappnode_package.json` and `docker-compose.yml` in the checkout, so it is safe to try locally and inspect with `git diff`:

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:$PWD" -w "$PWD" dappnode/tropibot:v0.1.18 release-runner core plan --workspace "$PWD"
```
