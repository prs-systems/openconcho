# Scoped Honcho workspace preview

The Docker web build can run a fixed-origin, read-only preview instead of the legacy multi-instance dashboard. Set **both** variables below (lowercase DNS names, without scheme, path, or port):

```text
OPENCONCHO_SCOPED_HONCHO_HOST=honcho-logical.example.test
OPENCONCHO_SCOPED_HONCHO_DIAL_HOST=honcho-egress.example.test
```

The proxy resolves only the configured dial name and connects to port 443. It uses the logical hostname for SNI, certificate verification and HTTP Host. The nginx system CA bundle is required; TLS verification cannot be disabled by these variables, and HTTPS has no HTTP fallback. Setting only one variable, or setting either to an invalid or empty value, stops the image at startup. When both are absent, the legacy multi-instance Docker behavior remains available (including explicitly configured HTTP); HTTPS upstreams now require a valid certificate there too. The fixed path does not use the legacy upstream allowlist or runtime default URL. The browser-facing site must also be served over HTTPS outside the local fixture.

The fixed preview asks for an explicit workspace ID and an ordinary, expiring Honcho workspace JWT. Browser storage from the legacy dashboard is ignored in this mode. The supplied JWT is kept in tab memory only, and the preview clears its result and credential on a failed check or disconnect. A connected tab checks again on refresh, focus, and roughly every 30 seconds while timers run. Honcho validates the credential and enforces the workspace scope; OpenConcho does not decode claims or mint/substitute credentials. **Honcho auth must be enabled.** No server-side JWT, signer or admin token is used.

The only upstream operation is `POST /v3/workspaces/<workspace>/peers/list?page=1&size=20` with a fixed `{}` body and the user's bearer. Honcho v3.7.0 runs this through `require_auth(workspace_name="workspace_id")` and a read-only DB session. An empty peer page proves only that the scoped read was accepted, not that the workspace exists; confirm the workspace independently. No global discovery, workspace creation, chat, dreaming, writes, or general dashboard navigation is exposed by this mode. Expanding it requires a separate route/body review.

## Local verification

With pnpm 10.33.2, Docker, Python 3 and OpenSSL available, and with the digest-pinned images listed in the fixture script pulled locally:

```sh
pnpm install --frozen-lockfile
pnpm --filter @openconcho/web typecheck
pnpm --filter @openconcho/web exec vitest run --maxWorkers=2
node packages/web/scripts/test-dev-proxy.mjs
docker build --platform linux/amd64 --tag openconcho-cutover-local:review .
bash docker/test-scoped-cutover.sh openconcho-cutover-local:review
```

To include the browser smoke, install the project's Playwright Chromium (`pnpm --filter @openconcho/web exec playwright install chromium`), then prefix the fixture command with `SCOPED_BROWSER_TEST=1`. The fixture starts the pinned Honcho API with a disposable Postgres database, seeds a synthetic peer, and generates its own short-lived non-admin test JWTs. Containers run on an isolated Docker network with no exposed ports. The test fetches only checksum-verified public tokenizer assets on the host. It does not configure or test a live deployment.
