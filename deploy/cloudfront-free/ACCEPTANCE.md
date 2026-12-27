# Public HTTPS acceptance checklist

Prepared checks, not a record of a completed deployment. Wait for the owner's
publication approval before enabling routes or changing AWS, DNS or app settings.
YouTube requests require their separate approval. Do not rerun the loopback
`scripts/smoke_test.py` for this: it imports/deletes media, restarts the service,
changes watch deadlines and substitutes loopback for the returned playback host.

1. **Readiness and scope.** Run the existing read-only Funnel preflight and
   `prepare.py` against only the dedicated HikaTube distribution. Require the
   expected AWS account, `Project=hikatube`, an ACTIVE/FREE subscription with no
   scheduled change or hosted-zone attachment, an ISSUED dedicated certificate,
   and CloudFront `Deployed`. Confirm the origin is the intended Mac's HTTPS
   Funnel host; managed CachingDisabled and AllViewerExceptHostHeader are selected;
   the cache behavior allows all seven methods and the viewer requires HTTPS. Follow the approved
   deployment procedure separately. Missing HTTPS/Funnel permissions, unpublished
   DNS, or a disabled distribution are blockers, not passed acceptance checks.

2. **Privacy before traffic.** Inspect only this distribution and its WAF ACL.
   Require legacy CloudFront logging disabled, no real-time log configuration on
   any cache behavior, and no CloudWatch Logs delivery source/delivery associated
   with this distribution (standard logging v2). Require WAF logging absent and
   `SampledRequestsEnabled=false` on both the ACL and every rule. Disabling legacy
   distribution logging alone does not prove the other paths are disabled. Keep
   bearer values and complete signed URLs out of shell arguments, screenshots,
   command output and saved acceptance reports; record statuses and byte counts.

3. **Public API and authentication.** Through the exact configured public HTTPS
   origin, require `/readyz` HTTP 200 with `status=ready`, then `/api/v1/queue`
   HTTP 401 with no bearer and with an invalid bearer. With your HikaTube
   bearer, require `/api/v1/config`, `/api/v1/queue` and a synthetic ready
   item's metadata to return 200. Repeat an unauthenticated queue read after an
   authenticated one and still require 401. Use HTTPS certificate verification
   and refuse redirects while carrying credentials. These reads need no provider
   calls. Test the HTTP listener without credentials and require HTTPS redirection
   or denial; never transmit a bearer or signed query over HTTP. Require
   `Cache-Control: no-store` on private successes and errors. After separate
   YouTube approval, make only the planned single catalog
   read; do not enqueue/download or generate an overview for gateway acceptance.

4. **Signed playback and seeking, without a bearer.** Request one stream URL for
   that existing ready item. Require its returned scheme/host to equal the public
   origin, then use the full returned URL without replacing its host. Check HEAD
   200 and `Content-Length`; GET `bytes=0-1023` must return 206, exactly 1024 bytes,
   an MP4 header, `Accept-Ranges: bytes` and a correct `Content-Range`. GET
   `bytes=-512` must return 206 with the last 512 bytes and matching total size.
   An out-of-file range must return 416. An unsigned URL and a modified signature
   must return 401, including after a valid range request. For expiration, use
   `app.security.sign_stream` inside the backend with its existing private secret
   to sign a timestamp at least 60 seconds in the past; request it without a
   bearer and require 401. Changing only `expires` in a valid URL tests an invalid
   signature, not a correctly signed expired URL. Never print the signed URL or
   extract the secret into a report. No watch events or item deletion are needed.

5. **WAF transcript compatibility, separately bounded.** This is the only
   content-writing check here. Use a dedicated disposable synthetic item with no
   existing transcript or overview.
   Submit ordinary UTF-8 transcript JSON larger than 8192 bytes (for example,
   12 KiB) and below the backend's 2 MiB total-body limit. Require HTTP 200 with
   `status=saved` and the correct character count. If the managed body-size rule
   blocks it, review a narrowly scoped `SizeRestrictions_BODY` Count override;
   do not disable the whole rule group or retry with a smaller body and call it
   passed. Do not POST the overview endpoint, which would invoke a provider.

6. **Phone and throughput.** With iPhone Wi-Fi and VPN off, verify connection,
   queue browsing and playback/seeking of the generated HD item. Use a bounded
   transfer from that same item to measure sustained throughput and compare it
   with its media bitrate; record bytes, elapsed time and any stalls. A small
   range request or Mac-side readiness does not establish cellular HD playback.
   Funnel's fixed bandwidth limit and the Mac/home uplink still apply behind
   CloudFront. Gateway HTTP probes must leave the retained fixture and its watch
   deadlines unchanged. Actual app playback sends normal watch events and starts
   the requested retention clock; record that deadline rather than disabling
   watch tracking for the phone test.

Record each check as passed, failed or pending, with timestamp and nonsensitive
evidence. Publication, Google catalog access and WAF transcript writes have
separate prerequisites; an unexecuted check remains pending.
