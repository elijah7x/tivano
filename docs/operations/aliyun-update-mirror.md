# Domestic update mirror

## Endpoints and ownership

- Feed: `https://elijah.ac.cn/tivano/updates.json`
- Installer: `https://elijah.ac.cn/tivano/releases/vX.Y.Z/Tivano-X.Y.Z.dmg`
- Web root: `<mirror-web-root>`, owned by an unprivileged publisher; Nginx only reads it.
- Server receiver: `<receiver-path>`, owned by root.
- The publisher host keeps its key at a locally configured private-key path.
  A configured SSH alias selects the unprivileged publishing account.
  Never copy this private key to another machine or store it in the repository.
- The authorized key is restricted to the receiver: no remote shell, PTY,
  forwarding or arbitrary upload paths. SSH and the existing gateway were not changed.

## Publishing

After the notarized DMG and canonical GitHub feed are published, `publish_release.sh`
creates a canonical feed from that exact release and syncs the mirror. It does not
wait for the asynchronous Pages deployment. No GitHub token is sent to the mirror.
Select the publishing SSH alias with `--host` or `TIVANO_MIRROR_HOST`; select
a relay with `--via` or `TIVANO_MIRROR_VIA` when direct access is unavailable.
Historical script defaults are installation-specific; supply these parameters
explicitly on another installation.
Do not pretend a missing SSH route is a successful mirror publication.

A mirror failure occurs **after** the GitHub release is public. Retry only the
mirror command, never recreate or delete the release:

```sh
# On the publisher host:
python3 scripts/publish_update_mirror.py --host "$TIVANO_MIRROR_HOST" \
  --dmg /path/to/Tivano-X.Y.Z.dmg --feed /path/to/canonical-updates.json

# From the owner host, using the publisher host's identity without copying its key:
python3 scripts/publish_update_mirror.py --via "$TIVANO_MIRROR_VIA" --host "$TIVANO_MIRROR_HOST" \
  --dmg /path/to/Tivano-X.Y.Z.dmg --feed /path/to/canonical-updates.json
```

Without `--feed`, the command reads the public Pages feed; confirm that Pages
already contains the intended release. The receiver validates size, SHA256, tag,
name and canonical asset URL, rejects older feeds and replacement of an existing
installer with different bytes, and serializes publication. Installer bytes are
written and synced before the feed is atomically replaced. Input is capped at
64 MiB including base64 encoding. Larger future installers need a reviewed
streaming publication change, not removal of input limits.

## Nginx configuration and abuse limits

- `scripts/deploy/aliyun/tivano-zones.conf` -> `<nginx-conf-dir>/00-tivano-zones.conf`
  (must precede the main vhost: log formats are resolved when parsing locations).
- `scripts/deploy/aliyun/tivano-locations.conf` -> `<nginx-snippet-dir>/tivano-locations.conf`
- One include in the existing mirror HTTPS server; unrelated routes remain unchanged.
- Strict routes, no directory listing or SPA fallback; unknown files return 404.
- Feed and installers accept GET/HEAD only. Other methods return 405.
- Per IP: 2 requests/s with burst 10; excess requests return 429.
- Installer: 2 concurrent requests per IP, 4 across the vhost; excess returns 429.
- Each installer request is limited from its first byte to 4 MiB/s; 4 slots give
  an approximately 16 MiB/s (~134 Mbps) sustained payload budget, keeping ~36 MB
  installers around ~9s while leaving headroom for unrelated services. This is
  **not** a hard packet-level bandwidth cap: buffering, headers and rejected traffic
  add overhead. Shared-office IPs or excess slots return 429 and clients fall back
  to GitHub. Check actual traffic before changing thresholds.
- Range downloads are supported, limited to one range per request.
- Feed requires cache revalidation; immutable, versioned DMGs cache for a year.
- Dedicated `<mirror-log-path>` contains timestamps, status,
  bytes, duration and limit outcomes, not client IPs or request contents.
  The existing global logrotate timer was disabled. A dedicated
  `tivano-mirror-logrotate.timer` now checks only this log hourly, with daily
  rotation or earlier above 10 MiB, seven archives and compression. The old
  global timer/configuration was not changed. No new notification service
  has been commissioned.

Verified with Nginx 1.30.2. Reference:
https://nginx.org/en/docs/http/ngx_http_limit_conn_module.html
https://nginx.org/en/docs/http/ngx_http_limit_req_module.html
https://nginx.org/en/docs/http/ngx_http_core_module.html#limit_rate
HTTP/2 concurrent requests count separately for connection limits.

## Emergency disable and rollback

A root operator can disable both feed and new downloads without a reload:

```sh
touch "$MIRROR_WEB_ROOT/.disabled"  # endpoints return 503; clients use fallback
rm "$MIRROR_WEB_ROOT/.disabled"    # resume
```

This does not stop downloads already in progress or mitigate upstream DDoS.
The marker is deliberately not accessible through HTTP.

`install.sh` backs up affected Nginx files in `<mirror-backup-root>/<UTC time>`
and restores them on configuration/reload failure. The first successful installation's
private backup contains the original main vhost before the mirror include;
resolve its location from the deployment record. Before rollback, compare any later operator
changes; remove only the mirror include if restoring the whole backup would
clobber unrelated work. Remove the mirror-only zones/snippet, run `nginx -t`,
then reload Nginx. Disable
`tivano-mirror-logrotate.timer` if removing the mirror permanently. Preserve
installer bytes, publisher identity and backups until the removal is verified.
Never roll back by overwriting the feed with an older release.

## Security and client rollout boundaries

Hosting capacity, DDoS protection and firewall policy belong in private deployment
configuration. Nginx cannot prevent upstream link saturation. Preserve a verified
administration path before changing firewall or SSH allowlists.

Clients before this change do not discover the mirror. The new client requests
mirror, Pages and raw feeds concurrently with a two-second whole-resource deadline
per request. It chooses the highest successfully observed version; for the same
highest observed version across static feeds within the two-second window, it
prefers a canonical GitHub download URL whenever a GitHub static feed succeeds,
falling back to the mirror URL only when no GitHub static feed responds in time.
Feed latency is not a throughput benchmark for its installer. A slow/unreachable
source outside the window is still unknown, so the UI says no newer update was
found, not that this is globally latest. All static sources failing, or being
older than a known cached version, triggers API fallback. Cached versions never
downgrade or lose known integrity metadata. Conflicting hashes/sizes for the
highest observed version fail closed.

The installer accepts exact canonical GitHub or mirror paths from static feeds;
transport failures (including 429 and idle timeout) retry the other trusted origin
once, in either direction, only with a known checksum. Installer downloads also
fall back once to the other trusted origin if sustained average throughput drops
below 256 KiB/s after a 5s grace window with at least 2 MiB remaining, with no
slow-transfer abort on the fallback attempt. The download idle deadline is eight
seconds; active transfers can take longer, up to the resource limit. GitHub's
HTTPS asset CDN redirects are allowed; foreign hosts, HTTP downgrade and
nonstandard ports are rejected. The mirror has no legitimate redirects. Cancellation
terminates the URLSession task, settles its continuation once and removes its file.
A checksum or signature failure stays a hard failure. Developer ID, bundle identifier,
version and Gatekeeper checks remain in place. SHA256 from the same server is an
integrity check, not independent proof of publisher authenticity; server access
and signing credentials must remain separate.

Server deployment does not authorize a client release, local integration into dev,
push, installation or relaunch. Build verification is not a real cross-version
update acceptance test.

## Deployment verification — 2026-10-10

- Published v1.0.3 through the forced-command publisher account. DMG: 6,348,243
  bytes; SHA256 `cdab001beb764b972d99e4db4df9e73c639d118d56eaef194462da829b793749`.
- Public JSON returned 200/application-json; full DMG download matched the
  canonical size/hash; a 32-byte Range request returned 206 and matching bytes.
- Unknown paths, a directory request and the private lock path returned 404;
  POST to the feed returned 405.
- A bounded five-request download check returned four 200 and one 429.
  A bounded sixteen-request feed burst returned eleven 200 and five 429.
  No high-volume load or DDoS test was performed; the eight-slot global limit
  was initially checked against the loaded configuration. Subsequent bounded
  verification used 12 simultaneous requests from three machines: eight were
  accepted and four rejected; error-log aggregation confirmed the four global
  `tivano_downloads` rejections.
- Disable marker made the feed and installer return 503 while the homepage
  remained 200; removing it restored the feed.
- Unrelated existing routes retained their previous response behavior. Nginx configuration passed.
- An attempted remote shell command with the publishing key was forced into
  JSON validation instead of executing the shell command.
- Receiver checks covered valid/idempotent publication and rejection of a bad
  digest, traversal tag and foreign source. Release hook mock checks covered
  direct publication, relay selection, explicit relay and sync failure reporting.
- Mirror-only rotation timer is active; its oneshot service completed successfully.
- Client Debug build succeeded using the repository's existing
  `-skipPackagePluginValidation` build convention. The initial plain build was
  blocked by SwiftTerm's plugin trust validation, not a source compilation error.
- Client changes and release automation are task-worktree changes only. No dev
  integration, push, release, application installation/relaunch or real GUI
  cross-version update test was performed. Future full relay publication from
  the owner host has not been completed end-to-end; initial successful publication ran
  directly on the publisher host.

### Initial client regression: failed (subsequently repaired below)

A standalone Swift harness extracted the actual current feed selection, parser,
Downloader and transport fallback code and used localhost HTTP fixtures.
18 of 21 cases passed. Three failed: a stale mirror masks a newer GitHub release,
a slow mirror delays a fast GitHub source because requests are sequential, and
cancelling a caller task does not cancel its URLSession download. The real
8-second request timeout fell back successfully, but still imposes that delay.

These findings blocked the original sequential source-selection policy.
No production source repair was made in that initial verification turn;
the subsequent authorized repairs are recorded below.
UI, persisted state, notification behavior, production API credentials and real
installation/Gatekeeper remain untested.

Evidence outside Git: `private-artifacts/update-regression-20261010/REPORT.md`
in the Tivano wrapper directory, with case results and the reproduction harness.
The bounded live workload preserved unrelated route responses;
it is not an authenticated inference benchmark or DDoS resilience test.

### Authorized client repairs and post-fix regression

The subsequent repair replaced the failed sequential policy and added cancellation
handling. 59 component scenarios passed using extracted actual production code,
including the check controller with MainActor isolation and the Core ISO8601 parser.
A separate 120-iteration cancellation stress case passed without leaked files or
continuation errors. Real repaired-Downloader transfers from both public origins
matched the original 6,348,243-byte installer and SHA256; the GitHub asset-CDN
redirect was accepted. Debug build and six zh-Hans entries were validated.

The response-comparison contract is now explicitly bounded at two seconds. It waits
for a slower newer source within the window instead of promising an immediate
first-response result. The original provisional 200 ms assertion was replaced by
that contract and measured concurrent request-start timing. An unresponsive source
is not claimed current. This fixes the three demonstrated defects without claiming
the entire UI/install lifecycle has been accepted.

Evidence: `private-artifacts/update-regression-fixed-20261010/REPORT.md` in the
Tivano wrapper directory. Real preferences/notifications, native rendering,
Gatekeeper-enabled installation, replacement failure and restart remain untested.
No merge into dev, public release, installation or application launch occurred.
