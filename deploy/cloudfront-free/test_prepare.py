#!/usr/bin/env python3
"""No-network checks for Free-plan, ownership, DNS and publication boundaries."""

import argparse
from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import prepare


ACCOUNT = "123456789012"
DIST = "EHIKATUBETEST"
ARN = f"arn:aws:cloudfront::{ACCOUNT}:distribution/{DIST}"
WAF = f"arn:aws:wafv2:us-east-1:{ACCOUNT}:global/webacl/hikatube/fixture"
CERT = f"arn:aws:acm:us-east-1:{ACCOUNT}:certificate/00000000-0000-0000-0000-000000000000"
ORIGIN = "mac.example.ts.net"
POLICIES = {"cache": "cache-id", "origin": "origin-id", "headers": "headers-id"}


class FakeAWS:
    def __init__(self):
        self.calls = []
        self.subscription = {"arn": "subscription-fixture", "planFamily": "CloudFront", "planTier": "FREE",
                             "status": "ACTIVE", "resourceArns": [ARN, WAF]}
        self.config = {"CallerReference": "owned-reference", "Enabled": False, "WebACLId": WAF}
        self.records = []
        self.tags = ["hikatube"]
        self.other_aliases = ["www.example.org"]
        self.certificate = {"DomainName": prepare.DOMAIN, "SubjectAlternativeNames": [prepare.DOMAIN],
                            "Type": "AMAZON_ISSUED", "Status": "ISSUED", "Options": {"Export": "DISABLED"}}

    def call(self, service, operation, *args):
        self.calls.append((service, operation, args))
        if operation == "get-caller-identity": return ACCOUNT
        if operation == "list-hosted-zones-by-name": return [{"Id": "/hostedzone/ZOWNED", "Private": False}]
        if operation == "list-subscriptions": return {"subscriptionSummaries": [deepcopy(self.subscription)]}
        if operation == "get-subscription": return {"subscription": deepcopy(self.subscription)}
        if operation == "list-distributions": return [{"Id": "OTHER", "Aliases": self.other_aliases}]
        if operation == "list-tags-for-resource": return self.tags
        if operation == "get-distribution-config": return {"ETag": "etag", "DistributionConfig": deepcopy(self.config)}
        if operation == "get-distribution": return {"DomainName": "hikatube.cloudfront.net", "Status": "Deployed"}
        if operation == "list-resource-record-sets": return deepcopy(self.records)
        if operation == "describe-certificate": return {"Certificate": deepcopy(self.certificate)}
        for kind, name, key in (
            ("cache", "Managed-CachingDisabled", "CachePolicy"),
            ("origin", "Managed-AllViewerExceptHostHeader", "OriginRequestPolicy"),
            ("headers", "Managed-SecurityHeadersPolicy", "ResponseHeadersPolicy"),
        ):
            if operation == {"cache": "list-cache-policies", "origin": "list-origin-request-policies", "headers": "list-response-headers-policies"}[kind]:
                return [{"Id": POLICIES[kind], key + "Config": {"Name": name}}]
        if operation in ("update-distribution", "change-resource-record-sets"):
            return {}
        raise AssertionError("Unexpected AWS operation: " + operation)

    def mutations(self):
        return [call for call in self.calls if call[1] in ("update-distribution", "change-resource-record-sets")]


class PreparationTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="hikatube-cloudfront-test-")
        self.addCleanup(temporary.cleanup)
        self.output = Path(temporary.name)
        self.args = argparse.Namespace(origin=ORIGIN, expected_account=ACCOUNT, distribution_id=DIST,
                                       certificate_arn=CERT, apply=False, publish=True, output=self.output)
        self.aws = FakeAWS()

    def run_prepare(self):
        with redirect_stdout(io.StringIO()):
            return prepare.prepare(self.args, self.aws)

    def test_cli_rejects_placeholder_before_aws(self):
        with patch.object(prepare, "AWS") as aws, redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as result:
                prepare.main(["--origin", ORIGIN, "--apply"])
            self.assertEqual(result.exception.code, 2)
            aws.assert_not_called()

    def test_other_distribution_cannot_claim_hostname_or_parent_wildcard(self):
        for alias in (prepare.DOMAIN, "*." + prepare.DOMAIN.partition(".")[2]):
            with self.subTest(alias=alias):
                self.aws.other_aliases = [alias]
                with self.assertRaises(prepare.PreparationError):
                    self.run_prepare()
                self.assertEqual(self.aws.mutations(), [])

    def test_default_is_read_only_and_outputs_uncached_authenticated_proxy(self):
        self.run_prepare()
        self.assertEqual(self.aws.mutations(), [])
        config = json.loads((self.output / "distribution-config.json").read_text())
        self.assertEqual(config["Aliases"]["Items"], [prepare.DOMAIN])
        self.assertFalse(config["Logging"]["Enabled"])
        self.assertEqual(config["DefaultCacheBehavior"]["FieldLevelEncryptionId"], "")
        self.assertEqual(config["DefaultCacheBehavior"]["CachePolicyId"], POLICIES["cache"])
        self.assertEqual(config["DefaultCacheBehavior"]["OriginRequestPolicyId"], POLICIES["origin"])
        for error in config["CustomErrorResponses"]["Items"]:
            self.assertEqual((error["ErrorCachingMinTTL"], error["ResponseCode"], error["ResponsePagePath"]), (0, "", ""))
        self.assertEqual(config["Origins"]["Items"][0]["CustomOriginConfig"]["OriginProtocolPolicy"], "https-only")
        self.assertEqual((self.output / "distribution-config.json").stat().st_mode & 0o777, 0o600)

    def test_untagged_resource_is_rejected_before_reading_its_configuration(self):
        self.aws.tags = ["another-project"]
        with self.assertRaises(prepare.PreparationError): self.run_prepare()
        self.assertNotIn("get-distribution-config", [call[1] for call in self.aws.calls])
        self.assertEqual(self.aws.mutations(), [])

    def test_paid_pending_scheduled_and_shared_subscriptions_are_rejected(self):
        overrides = [
            {"planTier": "PRO"}, {"status": "PENDING_APPROVAL"}, {"status": "SYNC_IN_PROGRESS"},
            {"scheduledChange": {"changeType": "CANCEL"}},
            {"resourceArns": [ARN, WAF, "arn:aws:route53:::hostedzone/ZOTHER"]},
        ]
        for override in overrides:
            with self.subTest(override=override):
                subscription = dict(deepcopy(self.aws.subscription), **override)
                with self.assertRaises(prepare.PreparationError): prepare.ensure_free(subscription, ARN, WAF)

    def test_existing_dns_target_is_never_overwritten(self):
        for records in (
            [{"Name": prepare.DOMAIN + ".", "Type": "CNAME", "ResourceRecords": [{"Value": "other.example"}]}],
            [{"Name": prepare.DOMAIN + ".", "Type": "A", "AliasTarget": {"DNSName": "other.cloudfront.net", "HostedZoneId": prepare.CF_ZONE}}],
        ):
            with self.subTest(records=records):
                with self.assertRaises(prepare.PreparationError): prepare.alias_changes(records, "hikatube.cloudfront.net")

    def test_apply_pending_certificate_only_creates_its_validation_record(self):
        self.args.apply = True
        self.aws.certificate.update(Status="PENDING_VALIDATION", DomainValidationOptions=[{
            "DomainName": prepare.DOMAIN,
            "ResourceRecord": {"Name": "_validation." + prepare.DOMAIN + ".", "Type": "CNAME", "Value": "_proof.acm-validations.aws."},
        }])
        self.run_prepare()
        self.assertEqual([call[1] for call in self.aws.mutations()], ["change-resource-record-sets"])
        batch = json.loads((self.output / "certificate-validation-change.json").read_text())
        self.assertEqual(batch["Changes"][0]["Action"], "CREATE")
        self.assertEqual(batch["Changes"][0]["ResourceRecordSet"]["Name"], "_validation." + prepare.DOMAIN + ".")

    def test_publish_is_idempotent_despite_cloudfront_response_defaults(self):
        self.args.apply = True
        self.aws.config = prepare.distribution_config(self.aws.config, ORIGIN, CERT, POLICIES, True)
        self.aws.config["ViewerCertificate"]["CertificateSource"] = "acm"
        self.aws.config["Origins"]["Items"][0]["CustomOriginConfig"]["IpAddressType"] = "ipv4"
        self.aws.config["DefaultCacheBehavior"]["AllowedMethods"]["Items"].reverse()
        self.aws.config["DefaultCacheBehavior"]["AllowedMethods"]["CachedMethods"]["Items"].reverse()
        self.run_prepare()
        self.assertEqual([call[1] for call in self.aws.mutations()], ["change-resource-record-sets"])
        aliases = json.loads((self.output / "alias-change.json").read_text())
        self.assertEqual([change["Action"] for change in aliases["Changes"]], ["CREATE", "CREATE"])
        self.assertEqual({change["ResourceRecordSet"]["Name"] for change in aliases["Changes"]}, {prepare.DOMAIN + "."})
        self.assertFalse(prepare.equivalent_config({"Items": ["GET", "HEAD"]}, {"Items": ["GET", "GET"]}))
        self.assertFalse(prepare.equivalent_config({"Items": ["GET", "HEAD"]}, {"Items": ["GET", "POST"]}))

    def test_cannot_apply_without_an_existing_free_distribution(self):
        self.args.distribution_id = None
        self.args.apply = True
        with self.assertRaises(prepare.PreparationError): self.run_prepare()
        self.assertEqual(self.aws.mutations(), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
