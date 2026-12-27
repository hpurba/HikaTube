#!/usr/bin/env python3
"""Read-only readiness/config preparation for an isolated CloudFront Free gateway.

--apply can configure only an existing, tagged HikaTube distribution with an
ACTIVE/FREE subscription. It never creates a distribution, WAF ACL, plan, IAM
identity, hosted zone or certificate, and never changes an existing DNS target.
"""

from __future__ import annotations

import argparse
from copy import deepcopy
import json
import os
from pathlib import Path
import re
import subprocess
import sys

# Set this one hostname in a private copy. See README.md.
DOMAIN = "video.example.org"
ZONE_NAME = DOMAIN.partition(".")[2] + "."
CF_ZONE = "Z2FDTNDATAQYW2"
PROJECT = "hikatube"
ROOT = Path(__file__).resolve().parents[2]
DEFAULT_OUTPUT = ROOT / ".artifacts" / "cloudfront-free" / "review"


class PreparationError(Exception):
    pass


class AWS:
    def __init__(self, profile: str | None):
        self.profile = profile

    def call(self, service: str, operation: str, *args: str):
        command = ["aws", "--no-cli-pager", "--region", "us-east-1", "--output", "json"]
        if self.profile:
            command += ["--profile", self.profile]
        command += [service, operation, *args]
        try:
            result = subprocess.run(command, capture_output=True, text=True, timeout=60, check=False)
        except (OSError, subprocess.TimeoutExpired) as error:
            raise PreparationError("AWS CLI did not respond; no raw CLI output was printed.") from error
        if result.returncode:
            match = re.search(r"An error occurred \(([A-Za-z0-9]+)\)", result.stderr)
            kind = match.group(1) if match else "CLI failure (check owner login/permissions)"
            raise PreparationError(f"AWS {service} {operation}: {kind}. Raw output was suppressed.")
        try:
            return json.loads(result.stdout) if result.stdout.strip() else {}
        except ValueError as error:
            raise PreparationError("AWS CLI returned an unsupported response.") from error


def valid_hostname(host: str) -> bool:
    return len(host) <= 253 and all(
        re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
        for label in host.split(".")
    )


def check_origin(origin: str) -> str:
    origin = origin.rstrip(".").lower()
    if not origin.endswith(".ts.net") or not valid_hostname(origin):
        raise PreparationError("Origin must be a bare, valid Funnel ts.net hostname, without URL/path/port.")
    return origin


def ensure_free(subscription: dict, distribution_arn: str, waf_arn: str) -> None:
    resources = subscription.get("resourceArns") or []
    if (
        subscription.get("planFamily") != "CloudFront"
        or subscription.get("planTier") != "FREE"
        or subscription.get("status") != "ACTIVE"
        or subscription.get("scheduledChange")
        or set(resources) != {distribution_arn, waf_arn}
        or len(resources) != 2
        or ":wafv2:us-east-1:" not in waf_arn
        or ":global/webacl/" not in waf_arn
    ):
        raise PreparationError("Require an ACTIVE/FREE dedicated plan covering only this distribution and its WAF; no scheduled change or hosted-zone attachment.")


def managed_policy(aws: AWS, operation: str, collection: str, item: str, name: str) -> str:
    values = aws.call("cloudfront", operation, "--type", "managed", "--query", f"{collection}.Items[].{item}") or []
    matches = [value["Id"] for value in values if value.get(item + "Config", {}).get("Name") == name]
    if len(matches) != 1:
        raise PreparationError("Required managed policy is unavailable: " + name)
    return matches[0]


def distribution_config(existing: dict, origin: str, certificate_arn: str, policies: dict, publish: bool) -> dict:
    config = deepcopy(existing)
    config.update({
        "Comment": "HikaTube isolated Free HTTPS gateway",
        "Aliases": {"Quantity": 1, "Items": [DOMAIN]},
        "DefaultRootObject": "",
        "Origins": {"Quantity": 1, "Items": [{
            "Id": "HikaTubeMac", "DomainName": origin, "OriginPath": "",
            "CustomHeaders": {"Quantity": 0},
            "CustomOriginConfig": {
                "HTTPPort": 80, "HTTPSPort": 443, "OriginProtocolPolicy": "https-only",
                "OriginSslProtocols": {"Quantity": 1, "Items": ["TLSv1.2"]},
                "OriginReadTimeout": 60, "OriginKeepaliveTimeout": 5,
            },
            "ConnectionAttempts": 3, "ConnectionTimeout": 10,
            "OriginShield": {"Enabled": False},
            "OriginAccessControlId": "",
        }]},
        "OriginGroups": {"Quantity": 0},
        "DefaultCacheBehavior": {
            "TargetOriginId": "HikaTubeMac", "ViewerProtocolPolicy": "https-only",
            "FieldLevelEncryptionId": "",
            "AllowedMethods": {"Quantity": 7, "Items": ["GET", "HEAD", "OPTIONS", "PUT", "PATCH", "POST", "DELETE"],
                               "CachedMethods": {"Quantity": 2, "Items": ["GET", "HEAD"]}},
            "CachePolicyId": policies["cache"], "OriginRequestPolicyId": policies["origin"],
            "ResponseHeadersPolicyId": policies["headers"], "Compress": False,
            "TrustedSigners": {"Enabled": False, "Quantity": 0},
            "TrustedKeyGroups": {"Enabled": False, "Quantity": 0},
            "LambdaFunctionAssociations": {"Quantity": 0}, "FunctionAssociations": {"Quantity": 0},
            "SmoothStreaming": False,
        },
        "CacheBehaviors": {"Quantity": 0},
        "CustomErrorResponses": {"Quantity": 7, "Items": [
            {"ErrorCode": code, "ErrorCachingMinTTL": 0, "ResponseCode": "", "ResponsePagePath": ""}
            for code in (400, 403, 404, 500, 502, 503, 504)
        ]},
        "Logging": {"Enabled": False, "IncludeCookies": False, "Bucket": "", "Prefix": ""},
        "PriceClass": "PriceClass_All", "Enabled": bool(existing.get("Enabled")) or publish,
        "ViewerCertificate": {
            "ACMCertificateArn": certificate_arn, "SSLSupportMethod": "sni-only",
            "MinimumProtocolVersion": "TLSv1.2_2025",
        },
        "Restrictions": {"GeoRestriction": {"RestrictionType": "none", "Quantity": 0}},
        "HttpVersion": "http2and3", "IsIPV6Enabled": True,
    })
    for unsupported in ("ContinuousDeploymentPolicyId", "AnycastIpListId", "Staging"):
        if config.get(unsupported):
            raise PreparationError("Dedicated distribution has unsupported advanced configuration; review it manually.")
    return config


def equivalent_config(expected, actual, *, _field="") -> bool:
    """Ignore response-only/default fields while comparing every requested setting."""
    if isinstance(expected, dict):
        return isinstance(actual, dict) and all(
            equivalent_config(value, actual.get(key, False if value is False else None), _field=key)
            for key, value in expected.items()
        )
    if isinstance(expected, list):
        if not isinstance(actual, list) or len(expected) != len(actual):
            return False
        if _field == "Items" and all(isinstance(value, str) for value in expected + actual):
            return sorted(expected) == sorted(actual)
        return all(
            equivalent_config(left, right) for left, right in zip(expected, actual)
        )
    return expected == actual


def matching_records(aws: AWS, zone_id: str, name: str) -> list:
    return aws.call(
        "route53", "list-resource-record-sets", "--hosted-zone-id", zone_id,
        "--start-record-name", name, "--max-items", "10",
        "--query", "ResourceRecordSets[?Name==`" + name.rstrip(".") + ".`]",
    ) or []


def alias_changes(records: list, cloudfront_domain: str) -> dict:
    wanted = [{"Name": DOMAIN + ".", "Type": family, "AliasTarget": {
        "HostedZoneId": CF_ZONE, "DNSName": cloudfront_domain, "EvaluateTargetHealth": False,
    }} for family in ("A", "AAAA")]
    for record in records:
        if record.get("Type") not in ("A", "AAAA") or set(record) - {"Name", "Type", "AliasTarget"}:
            raise PreparationError("The target hostname already has unrelated DNS configuration; nothing will overwrite it.")
        target = record.get("AliasTarget") or {}
        if target.get("DNSName", "").rstrip(".") != cloudfront_domain.rstrip(".") or target.get("HostedZoneId") != CF_ZONE or target.get("EvaluateTargetHealth"):
            raise PreparationError("The target hostname points elsewhere; no DNS overwrite is permitted.")
    existing_types = {record["Type"] for record in records}
    return {"Comment": "HikaTube isolated HTTPS gateway", "Changes": [
        {"Action": "CREATE", "ResourceRecordSet": record} for record in wanted if record["Type"] not in existing_types
    ]}


def certificate_changes(aws: AWS, zone_id: str, certificate: dict) -> dict:
    changes = []
    for option in certificate.get("DomainValidationOptions") or []:
        record = option.get("ResourceRecord")
        if not record:
            continue
        if option.get("DomainName") != DOMAIN or record.get("Type") != "CNAME" or not record.get("Name", "").endswith("." + DOMAIN + "."):
            raise PreparationError("Certificate validation record is outside the isolated HikaTube hostname.")
        existing = matching_records(aws, zone_id, record["Name"])
        desired = {"Name": record["Name"], "Type": "CNAME", "TTL": 300, "ResourceRecords": [{"Value": record["Value"]}]}
        if existing:
            if len(existing) != 1 or existing[0].get("Type") != "CNAME" or existing[0].get("ResourceRecords") != desired["ResourceRecords"]:
                raise PreparationError("Certificate validation DNS conflicts with an existing record; no overwrite allowed.")
        else:
            changes.append({"Action": "CREATE", "ResourceRecordSet": desired})
    return {"Comment": "HikaTube dedicated certificate validation only", "Changes": changes}


def write_json(directory: Path, name: str, value: dict) -> Path:
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    if directory.is_symlink():
        raise PreparationError("Refusing a symlink output directory.")
    path = directory / name
    if path.is_symlink():
        raise PreparationError("Refusing a symlink review file.")
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(descriptor, "w") as handle:
        json.dump(value, handle, indent=2)
        handle.write("\n")
    path.chmod(0o600)
    return path


def prepare(args, aws: AWS) -> dict:
    origin = check_origin(args.origin)
    account = aws.call("sts", "get-caller-identity", "--query", "Account")
    if args.expected_account and args.expected_account != account:
        raise PreparationError("Authenticated AWS account differs from --expected-account.")
    zones = aws.call("route53", "list-hosted-zones-by-name", "--dns-name", ZONE_NAME, "--max-items", "1",
                     "--query", "HostedZones[?Name==`" + ZONE_NAME + "`].{Id:Id,Private:Config.PrivateZone}") or []
    if len(zones) != 1 or zones[0].get("Private"):
        raise PreparationError("The authenticated account does not own the exact public parent zone.")
    zone_id = zones[0]["Id"].split("/")[-1]
    subscriptions = aws.call("pricing-plan-manager", "list-subscriptions").get("subscriptionSummaries", [])
    free_count = sum(sub.get("planTier") == "FREE" and sub.get("status") != "CANCELLED" for sub in subscriptions)
    distributions = aws.call("cloudfront", "list-distributions", "--query", "DistributionList.Items[].{Id:Id,Aliases:Aliases.Items}") or []
    for distribution in distributions:
        if distribution["Id"] != args.distribution_id and any(
            alias in (DOMAIN, "*." + ZONE_NAME.rstrip(".")) for alias in distribution.get("Aliases") or []
        ):
            raise PreparationError("Another distribution claims the HikaTube hostname; no existing distribution will be changed.")
    readiness = {"account": account, "zone_id": zone_id, "hostname": DOMAIN, "origin": origin,
                 "free_plans_used": free_count, "free_plan_account_limit": 3,
                 "distribution_id": args.distribution_id, "mutations_requested": args.apply}
    if not args.distribution_id:
        write_json(args.output, "readiness.json", readiness)
        if args.apply:
            raise PreparationError("Create a dedicated disabled/tagged Free-plan distribution in the console first; this tool never bootstraps billable resources.")
        print("Domain ownership verified. Free-plan subscriptions used: " + str(free_count) + "/3.")
        print("No HikaTube distribution selected. Create it via the console's Free-plan flow, tag Project=hikatube, and keep it disabled.")
        return readiness
    distribution_arn = f"arn:aws:cloudfront::{account}:distribution/{args.distribution_id}"
    tags = aws.call("cloudfront", "list-tags-for-resource", "--resource", distribution_arn,
                    "--query", "Tags.Items[?Key==`Project`].Value") or []
    if tags != [PROJECT]:
        raise PreparationError("Distribution must be dedicated to HikaTube and tagged Project=hikatube; its configuration was not read.")
    response = aws.call("cloudfront", "get-distribution-config", "--id", args.distribution_id)
    existing = response["DistributionConfig"]
    if any(alias != DOMAIN for alias in existing.get("Aliases", {}).get("Items", [])):
        raise PreparationError("The selected distribution also serves another hostname; it will not be changed.")
    subscription = next((sub for sub in subscriptions if distribution_arn in sub.get("resourceArns", [])), {})
    ensure_free(subscription, distribution_arn, existing.get("WebACLId", ""))
    detail = aws.call("cloudfront", "get-distribution", "--id", args.distribution_id,
                     "--query", "Distribution.{DomainName:DomainName,Status:Status}")
    records = matching_records(aws, zone_id, DOMAIN)
    aliases = alias_changes(records, detail["DomainName"])
    policies = {
        "cache": managed_policy(aws, "list-cache-policies", "CachePolicyList", "CachePolicy", "Managed-CachingDisabled"),
        "origin": managed_policy(aws, "list-origin-request-policies", "OriginRequestPolicyList", "OriginRequestPolicy", "Managed-AllViewerExceptHostHeader"),
        "headers": managed_policy(aws, "list-response-headers-policies", "ResponseHeadersPolicyList", "ResponseHeadersPolicy", "Managed-SecurityHeadersPolicy"),
    }
    certificate = {}
    if args.certificate_arn:
        if not re.fullmatch(r"arn:aws:acm:us-east-1:" + account + r":certificate/[a-f0-9-]+", args.certificate_arn):
            raise PreparationError("Certificate must be in us-east-1 in the authenticated account.")
        certificate = aws.call("acm", "describe-certificate", "--certificate-arn", args.certificate_arn)["Certificate"]
        if certificate.get("DomainName") != DOMAIN or certificate.get("SubjectAlternativeNames") != [DOMAIN] or certificate.get("Type") != "AMAZON_ISSUED" or certificate.get("Options", {}).get("Export") == "ENABLED":
            raise PreparationError("Require a dedicated ACM-issued certificate covering only the HikaTube hostname.")
    validation = certificate_changes(aws, zone_id, certificate)
    config = distribution_config(existing, origin, args.certificate_arn or "__ISSUED_DEDICATED_ACM_CERTIFICATE_ARN__", policies, args.publish)
    config_file = write_json(args.output, "distribution-config.json", config)
    validation_file = write_json(args.output, "certificate-validation-change.json", validation)
    alias_file = write_json(args.output, "alias-change.json", aliases)
    readiness.update({"subscription_status": subscription["status"], "plan_tier": subscription["planTier"],
                      "certificate_status": certificate.get("Status", "NOT_SELECTED"),
                      "publish_requested": args.publish, "distribution_status": detail["Status"]})
    write_json(args.output, "readiness.json", readiness)
    print("Dedicated distribution is ACTIVE/FREE. Review files: " + str(args.output))
    print("Prepared: HTTPS origin, caching disabled, bearer/query forwarding, no request logs, only isolated hostname/certificate DNS.")
    if not args.apply:
        print("Read-only preparation complete; no AWS settings changed.")
        return readiness
    if not args.expected_account:
        raise PreparationError("--apply requires --expected-account from the reviewed readiness file.")
    if not certificate:
        raise PreparationError("Select a dedicated ACM certificate with --certificate-arn; the helper never creates one.")
    # Re-validate billing immediately before changing even our own resource.
    fresh = aws.call("pricing-plan-manager", "get-subscription", "--arn", subscription["arn"])["subscription"]
    ensure_free(fresh, distribution_arn, existing["WebACLId"])
    if certificate.get("Status") != "ISSUED":
        if certificate.get("Status") == "PENDING_VALIDATION" and validation["Changes"]:
            aws.call("route53", "change-resource-record-sets", "--hosted-zone-id", zone_id,
                     "--change-batch", "file://" + str(validation_file))
            print("Created only the dedicated certificate-validation CNAME. Wait for ISSUED and rerun the reviewed command.")
            return readiness
        raise PreparationError("Certificate is not ISSUED; distribution and public alias were not changed.")
    if not equivalent_config(config, existing):
        aws.call("cloudfront", "update-distribution", "--id", args.distribution_id,
                 "--if-match", response["ETag"], "--distribution-config", "file://" + str(config_file))
        print("Updated only the dedicated HikaTube distribution. Wait for Deployed, then rerun to finish an approved DNS publication.")
        return readiness
    if args.publish and aliases["Changes"]:
        if detail["Status"] != "Deployed":
            raise PreparationError("Distribution is still deploying; public DNS was not changed. Rerun after Deployed.")
        aws.call("route53", "change-resource-record-sets", "--hosted-zone-id", zone_id,
                 "--change-batch", "file://" + str(alias_file))
        print("Created only HikaTube's missing A/AAAA aliases. Verify authenticated requests and media ranges externally.")
    else:
        print("Reviewed configuration already matches; no additional changes needed.")
    return readiness


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--origin", required=True, help="bare Funnel ts.net hostname")
    parser.add_argument("--profile", help="existing AWS CLI profile; no credential files are read by this script")
    parser.add_argument("--distribution-id", help="dedicated console-created HikaTube distribution")
    parser.add_argument("--certificate-arn", help="dedicated ACM certificate already requested in us-east-1")
    parser.add_argument("--expected-account", help="require the reviewed AWS account; mandatory with --apply")
    parser.add_argument("--publish", action="store_true", help="include enabling delivery and creating only missing isolated aliases in the plan")
    parser.add_argument("--apply", action="store_true", help="execute the prepared changes after all Free/ownership checks")
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args(argv)
    if DOMAIN.endswith(".example.org") or DOMAIN.count(".") < 2 or not valid_hostname(DOMAIN):
        parser.error("Set DOMAIN in a private copy to a dedicated hostname under your public hosted zone. See README.md.")
    try:
        prepare(args, AWS(args.profile))
        return 0
    except PreparationError as error:
        print("CloudFront preparation: " + str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
