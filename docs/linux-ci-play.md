# Linux Gitly CI on play

`vlang/v` master pushes run through Gitly CI on the `play` server. GitHub Actions
uses the dedicated `play-gitly-ci-linux` runner with label `gitly-ci-play`, sends
a signed request to the local CI API, and streams the pipeline logs into Actions.
The workflow also supports manual dispatch on master and queues every commit.

- Workflow: [Linux CI on GitHub](https://github.com/vlang/v/actions/workflows/linux_gitly_ci.yml).
- Integration commit: `88e0450ea73334636e4ce6732730d6ccfdc85db2` in `vlang/v`.
- Service: `gitly-ci.service`, running as the `gitly-ci` account.
- GitHub runner service: `actions.runner.vlang-v.play-gitly-ci-linux.service`.
- API: `http://127.0.0.1:8081`, with HMAC authentication on all API requests.
- V checkout: `/var/lib/gitly-ci/repositories/v`.
- Per-push checkouts: `/var/lib/gitly-ci/actions-runner/_work/v/v`.
- Executable and bridge: `/opt/gitly-ci/gitly_ci` and `github_ci_bridge.sh`.
- PostgreSQL database: `gitly_ci`.
- Run logs: `/var/lib/gitly-ci/ci_logs/`.

The runner reads `.gitly-ci.linux.yml` from the exact pushed commit. It builds V,
then runs doctor, self-compilation, test-runner, math, assembly, and self-test
checks. The macOS configuration is independent. Jobs run in disposable Docker
workspaces with one CPU, 1100 MB memory, one V test worker, and a 60-minute
timeout. Clang bootstrapping fits this host's memory limit; the V test jobs use bundled TCC.
The host has a persistent 2 GB swap file at `/var/swap/gitly-ci.swap` for bootstrap
peaks, while Docker retains its RAM cap and bounded swap allowance.

The private `gitly_ci/` subproject is a separate Git repository, ignored by the
main Gitly repository. Its `linux/README.md` contains installation, compilation,
deployment, and smoke-test commands. Its `linux/` directory contains the systemd
unit, pinned-image installation script, Dockerfile, workflow and pipeline copies,
and the deployment smoke test. `scripts/build_linux.sh` produces a Linux C build
bundle using the V compatibility compiler and the system Boehm collector.

The server stores generated secrets in `/etc/gitly-ci.env`; the runner receives
only the API signing secret via `/etc/gitly-ci-runner.env`. Neither file belongs
in Git. Back up the database and configuration together to retain access to
encrypted variables. The playground service remains independent.

The setup checks include compiler and formatting checks, the CI service test
suite, shell/Python syntax, YAML validation, and an authenticated smoke pipeline
that compiles and executes a C program in a non-root container. The actual
listener is checked with `ss`; the compatibility web backend needs the Linux bind
wrapper shipped with this deployment to honor `CI_HOST`.

Deployment receipts (2026-11-08):

- Private CI source revision: `fcc107f`.
- The final non-root container smoke pipelines passed, including execution from
  container `/tmp` and `$HOME/.cache/v/tools`.
- GitHub push run: [42449680658](https://github.com/vlang/v/actions/runs/42449680658).
- The initial attempt exposed container bootstrap limits; attempt 2 uses the
  corrected executable temporary mount. Attempt 3 uses Clang for bootstrapping
  because Debian TCC lacks a type macro used by the current portable snapshot.
- Run 10 built V, then exposed `noexec` on `/home/ci` when starting cached
  `vdoctor`. The home tmpfs now allows execution, while keeping its size bound,
  `nosuid`, `nodev`, and per-container lifetime. Smoke run 12 verifies this path.
- Attempt 4 (Gitly CI run 13) rebuilt commit `88e0450`, passed the real `V doctor`
  step, and advanced to V self-compilation with the corrected home mount.
- The GitHub bridge streams log files directly, preserving trailing newlines
  between polls. Regression tests cover byte offsets and error cancellation.

Executable SHA-256:

```text
cfd7124a6a950ed04b9cf30b7543f2cc9c56a63e4368e8b775573216619317e6
```

Allowed Docker image ID:

```text
sha256:89495dabd88bce5efc8794213d65383003c1fe154325e0bdc733a5a4eebb1d66
```

Useful checks:

```sh
ssh play 'systemctl status gitly-ci actions.runner.vlang-v.play-gitly-ci-linux'
ssh play 'journalctl -u gitly-ci -n 50 --no-pager'
ssh play 'ss -lntp | sed -n "/8081/p"'
gh run list --repo vlang/v --workflow linux_gitly_ci.yml
```
