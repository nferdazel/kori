# Runbook

Operational procedures for `kori`: protected `main` workflow, permanent release tags, backups, auth
token management, smoke/deploy log triage, and live traffic tuning.

Repository settings (`enforce_admins`, `required_signatures`, `protect-release-tags`) live in
GitHub, not in the tree. Re-check them anytime with:

```sh
gh api repos/nferdazel/kori/branches/main/protection --jq '.enforce_admins.enabled, .required_status_checks.contexts'
gh api repos/nferdazel/kori/rulesets --jq '.[] | {name, target, enforcement}'
```

---

## 1. Getting a change onto `main`

`main` enforces `Gate` as the single required status check, `strict` up-to-date branches,
`enforce_admins`, and signed commits. **Every change enters through a branch and pull request.**

```sh
git switch -c fix/cooldown-after-401 main
# ... commits ...
git push -u origin fix/cooldown-after-401
```

`ops/scripts/deploy-vps.sh` treats commits touching only `docs/`, `.github/`, `ops/`, or root
`*.md` as `OPS_ONLY=1`: no image pull/rebuild, only unit/edge sync when changed.

---

## 2. Cutting a release: tag after merge, never before

`refs/tags/v*` is protected by `protect-release-tags` (delete, update, and force-push blocked with
no bypass). Always tag `origin/main` **after** the release PR merges:

1. **Prepare on a release branch**: write `## [Unreleased]` in `CHANGELOG.md`, run
   `./task release minor` (or `patch`/`major`) without `--push` (or cut `VERSION`, `CHANGELOG.md`,
   and run `sh task.d/release.local.sh <new> <old>`), push the branch, and merge via PR once `Gate`
   is green.
2. **Tag the merged `main` commit**:
   ```sh
   git switch main
   git pull --ff-only origin main
   git tag -f -a -m "release vX.Y.Z" vX.Y.Z "$(git rev-parse origin/main)"
   test "$(git rev-list -n1 vX.Y.Z)" = "$(git rev-parse origin/main)" && echo "tag is on origin/main"
   ```
3. **Push the tag**:
   ```sh
   git push origin vX.Y.Z
   ```

`.github/workflows/release.yml` runs on `push: tags: v*`, verifies the tag matches `VERSION` and
`CHANGELOG.md` has a non-empty `## [X.Y.Z]` section, and creates/updates the GitHub Release.
`./task release --push` is refused off `main` by `task` to prevent publishing a permanent tag on an
unmerged branch. If a local release bump fails before push, check `git log -1 --format=%s vX.Y.Z`
before cleanup: drop the local tag (`git tag -d vX.Y.Z`), and only `git reset --hard HEAD~1` if the
tip is `chore(release): vX.Y.Z`.

---

## 3. Auth tokens, rotation & edge mTLS on `qouver1`

Token files live in `/srv/qouver/apps/kori/auth/` (mode `0700`, files `0600`), mounted read-only
into the container at `/etc/kori-auth:ro,Z`:

- `admin.token` (`KORI_ADMIN_TOKEN_FILE=/etc/kori-auth/admin.token`): read-only dashboard & metrics.
- `api.token` (`KORI_API_TOKEN_FILE=/etc/kori-auth/api.token`): matches `KORI_EDGE_TOKEN` so clients
  calling `ai.qouver.com` work unchanged while Kori independently validates `/v1/*`.
- `admin-write.token` (`KORI_ADMIN_WRITE_TOKEN_FILE`, optional): absent on read-only hosts (`404`).

**Rotating a token**: write the new `0600` file atomically (`mv` into `/srv/qouver/apps/kori/auth/`).
Because Kori `stat`-caches token files and binds every session to the minting token's SHA-256
digest, **rotation takes effect immediately and revokes all existing sessions with zero restart**.
To invalidate sessions without rotating a token, call `POST /session/logout-all` with a valid admin
credential.

**Edge mTLS (`import cf_aop`)**: both `ai.qouver.com` and `dash.qouver.com` import `(cf_aop)` from
`/etc/caddy/Caddyfile`, enforcing Cloudflare Origin CA wildcard TLS (`/etc/caddy/origin.pem`) and
private per-zone Authenticated Origin Pulls (`CN=qouver-aop-ca`, `/etc/caddy/origin-pull-ca.pem`).
Remember `/etc/caddy/Caddyfile` runs with `admin off`: always validate with
`sudo caddy validate --config /etc/caddy/Caddyfile` and apply with `sudo systemctl restart caddy`.

---

## 4. Config & unit backups

- `ops/scripts/kori-config.sh` writes `<config>.bak-YYYYMMDD-HHMMSS-<pid>` before `--force`
  replaces a live config and retains the newest `KORI_CONFIG_BAK_KEEP` (default `2`) by mtime. One
  backup per process (`$$`) prevents same-second overwrites.
- `ops/scripts/deploy-vps.sh` writes `<service>.container.bak-YYYYMMDD-HHMMSS` before installing a
  changed Quadlet unit. Because deploys are serialized by `flock` and take longer than one second,
  same-second collisions are not reachable.

---

## 5. Reading `smoke.log` and `deploy.log`

`deploy-vps.sh` runs `smoke.sh` after the `/healthz` gate and auto-rolls back to `:prev` on failure.
When smoke fails, check whether the binary broke or the smoke assertion drifted:

```sh
tail -n 40 /srv/qouver/apps/kori/logs/smoke.log
tail -n 40 /srv/qouver/apps/kori/logs/deploy.log
curl -fsS http://127.0.0.1:8787/healthz
```

Two routine lines in `deploy.log` that are **not** failures:

- **`cosign verify did not pass ... retrying in 3s`**: `verify_signature` retries `COSIGN_ATTEMPTS`
  (default 5, 3 s apart) to absorb registry propagation lag after CI signs the digest. A first-try
  pass prints nothing; the authoritative proof line is `image pulled, digest ... verified and tagged :local`.
- **`nothing to deploy` after the pull wait**: CI never published `sha-<rev>` (e.g. a red Gate);
  the running container stays untouched. By contrast, a registry/auth outage aborts immediately with
  `is NOT 'not built'`.

Always check live version/revision via `curl -fsS http://127.0.0.1:8787/healthz`
(`{"status":"ok","version":"0.12.0","revision":"..."}`), not `src/VERSION`.

---

## 6. Splitting System One traffic (`systemone_balance`)

`systemone.legs` walks in config order unless top-level `"systemone_balance": true` (`DEC-28`).
Add `weight` (`1`–`1000`, default `1`) to each entry in `systemone.legs`, then reload in place with
`SIGHUP` (`kill -HUP $(pgrep -f 'kori --config')`). Verify on `/admin/config`; revert by setting
`systemone_balance` to `false` and sending `SIGHUP`.

---

## 7. Measuring phase-2 header latency

```sh
scp qouver1:/srv/qouver/apps/kori/logs/requests.jsonl /tmp/req.jsonl
./task phase2 /tmp/req.jsonl
```

Prints per-prompt-size bucket (`<=32`, `33-128`, `129-512`, `>512` KiB) p50/p90/p99 of `prompt_kib`
and `header_ms` plus `header_timeout` share, used to tune `timeouts.header_ms_stream_base`,
`header_ms_stream_slope_per_kib`, and `header_ms_stream_max`.
