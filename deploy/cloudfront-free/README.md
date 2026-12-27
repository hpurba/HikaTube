# Optional isolated CloudFront Free gateway

This adds a custom HTTPS name in front of the Mac's public Funnel URL. The phone uses ordinary HTTPS without a VPN. The Mac continues to run Tailscale, and all uncached video traffic still crosses Funnel: CloudFront does not remove its bandwidth limits or the Mac/home-internet dependency.

The examples use `video.example.org` in the public hosted zone `example.org`. Keep the gateway separate from existing websites, distributions and certificates. The distributed helper stops before contacting AWS until you configure a dedicated hostname.

## Configure a private copy

From the repository root, copy the helper into the ignored directory. Keep this relative path so the helper still locates the review directory correctly.

```sh
mkdir -p .artifacts/cloudfront-free
cp -n deploy/cloudfront-free/prepare.py .artifacts/cloudfront-free/prepare.py
```

In the private copy, set only `DOMAIN` to a lowercase hostname one label below your public Route 53 zone. Omit the scheme, port, path and trailing dot. The helper derives the exact parent zone and checks for conflicting wildcard aliases. Use that hostname everywhere this guide shows `video.example.org`, including the certificate and client settings.

For an existing deployment, use the same hostname as before and update any local commands to run the private copy. Copying the helper leaves deployed resources unchanged. When upgrading, review the differences and refresh the private copy, since `cp -n` preserves an existing file.

## Scope and cost boundary

The helper defaults to read-only AWS inspection and writes review JSON under ignored `.artifacts/cloudfront-free/review/`. It uses the existing AWS CLI login; it does not read credential files itself, display CLI authorization output, create IAM identities, or borrow credentials from another project.

`--apply` works only against a dedicated existing distribution tagged `Project=hikatube`, with an **ACTIVE/FREE** subscription covering exactly that distribution and its dedicated WAF ACL. It rejects scheduled plan changes and hosted-zone attachment. It never creates distributions, WAF ACLs, pricing subscriptions, certificates or hosted zones, and never selects a paid fallback. Bootstrap these through the CloudFront console's explicit **Free ($0/month)** flow and verify the resulting subscription before applying configuration.

The [Free flat-rate plan](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/flat-rate-pricing-plan.html) includes 100 GB and one million requests per month with no overages. Those are soft usage allowances; sustained excess can affect delivery performance. The account must be eligible and have one of its three Free-plan slots available. This is different from the pay-as-you-go free allowance. Keep the existing hosted zone's billing association unchanged. Alias queries to CloudFront have no Route53 query charge; existing domain registration/zone costs continue. Optional paid metrics, logs, storage, Shield Advanced, Lambda@Edge and plan upgrades are not provisioned here.

## Prepare and review

1. Finish the owner-approved Funnel configuration separately and verify it from outside the private network. This helper never enables Funnel or its account permissions.
2. In `us-east-1`, use the CloudFront console to create a separate **Free** distribution and tag it `Project=hikatube`. Leave **Route 53 managed domain** blank; attach the custom hostname through this helper afterward, without enrolling the existing zone in the plan. Select its own included WAF ACL. Keep delivery disabled where the console permits it, and send no private requests or signed links until the privacy checks below pass. The console or API must report its subscription as `ACTIVE` and `FREE`, covering only this distribution and its dedicated WAF ACL.
3. Request a dedicated **non-exportable, ACM-issued** certificate in `us-east-1` for only `video.example.org`, using DNS validation. Keep its validation CNAME for automatic renewal. The helper accepts an existing certificate ARN and can prepare/create only its missing, exact validation record; it never requests or exports certificates.
4. Run the private copy in read-only mode. Supply the bare Funnel hostname as the origin.

```sh
python3 .artifacts/cloudfront-free/prepare.py \
  --origin YOUR-MAC.YOUR-TAILNET.ts.net \
  --distribution-id YOUR_HIKATUBE_DISTRIBUTION_ID \
  --certificate-arn YOUR_DEDICATED_US_EAST_1_CERTIFICATE_ARN \
  --publish
```

Add `--profile EXISTING_PROFILE` only if needed. Without a distribution ID, the script checks the current account's exact domain ownership and Free-subscription count, then stops without reading another distribution's configuration.

Review the generated `readiness.json`, `distribution-config.json`, `certificate-validation-change.json` and `alias-change.json`. They contain nonsecret infrastructure identifiers and DNS-validation data, are mode 600, and are not committed. No API token, media signature or Google credential is needed.

The config uses managed `CachingDisabled`, `AllViewerExceptHostHeader` and `SecurityHeadersPolicy`, resolving their current IDs through AWS. It forwards Authorization, X-YouTube-Access-Token, signed query parameters and byte ranges while sending the origin's `ts.net` Host header over HTTPS. All seven HTTP methods are forwarded. Compression and caching are disabled; error-cache TTLs are zero. Request logging is disabled to avoid retaining media signatures or credentials, and no optional logging infrastructure is created. No CloudFront/WAF account-wide setting is changed.

## Apply an approved change

Add `--expected-account` with the account in the review file and `--apply` to the same reviewed command. The tool checks ownership and the active Free subscription again before each apply. Without `--publish`, it preserves the current enabled state and does not create the public aliases; `--publish` includes enabling delivery and creating missing dedicated A/AAAA alias records.

If the certificate is pending, an apply may create only its missing validation CNAME, then stop. Wait for ACM `ISSUED` and rerun. If the distribution changes, the script stops after submitting its ETag-protected update. Wait for CloudFront `Deployed`, review/rerun the same command, and it will create the missing aliases. DNS uses **CREATE**, never UPSERT, so a concurrent conflicting record is not overwritten. Existing records pointing elsewhere, weighted records and other aliases stop the operation.

After publication, set `HIKATUBE_PUBLIC_BASE_URL` and the iPhone backend origin to `https://video.example.org`. The helper does not edit backend or device settings. With phone Wi-Fi/VPN off, verify authentication, queue operations, playback, seeking, expired signatures and deletion. Compare sustained bitrate with the intended videos. A Mac-side health check does not prove cellular playback.

The underlying Funnel address remains reachable; HikaTube's API bearer and expiring media signatures protect both paths. The CloudFront WAF is not a substitute for backend authentication.

## Verification

Use the [public acceptance checklist](ACCEPTANCE.md) after approved publication.
It covers the full public origin, signed ranges and expiration, WAF transcript
compatibility, logging privacy and cellular playback without restarting the
backend or changing the retained media's watch state.

```sh
python3 deploy/cloudfront-free/test_prepare.py
```

These tests cover paid/pending/shared-plan rejection, DNS preservation, output configuration and the absence of mutations in default readiness mode. Actual publication remains an owner-approved operation. No cleanup/reset command is provided; inspect the dedicated resources before intentionally removing them, and never cancel the pricing plan while leaving its resources serving traffic.
