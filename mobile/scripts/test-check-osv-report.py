import copy
import datetime
import importlib.util
import pathlib
import unittest

spec = importlib.util.spec_from_file_location(
    "gate", pathlib.Path(__file__).with_name("check-osv-report.py")
)
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


class AuditGateTests(unittest.TestCase):
    def setUp(self):
        self.today = datetime.date(2026, 12, 13)
        self.entry = {
            "package": {"name": "paste", "version": "1.0.15", "ecosystem": "crates.io"},
            "groups": [{"max_severity": ""}],
            "vulnerabilities": [{
                "id": "RUSTSEC-2024-0436",
                "affected": [{"database_specific": {"informational": "unmaintained", "cvss": None}}],
            }],
        }
        self.report = {"results": [{"packages": [self.entry]}]}

    def test_only_known_maintenance_notice_is_nonblocking(self):
        self.assertEqual(gate.validate(self.report, 1, self.today),
                         [("paste", "1.0.15", "RUSTSEC-2024-0436")])

    def test_security_finding_blocks_even_with_same_id(self):
        self.entry["vulnerabilities"][0]["severity"] = [{"type": "CVSS_V3", "score": "CVSS:3.1/AV:N"}]
        with self.assertRaises(ValueError):
            gate.validate(self.report, 1, self.today)

    def test_new_advisory_blocks(self):
        new = copy.deepcopy(self.entry["vulnerabilities"][0])
        new["id"] = "RUSTSEC-2099-0001"
        self.entry["vulnerabilities"].append(new)
        with self.assertRaises(ValueError):
            gate.validate(self.report, 1, self.today)

    def test_expiry_and_scanner_error_block(self):
        with self.assertRaises(ValueError):
            gate.validate(self.report, 1, gate.REVIEW_BY)
        with self.assertRaises(ValueError):
            gate.validate(self.report, 2, self.today)
        with self.assertRaises(ValueError):
            gate.validate({"results": []}, 1, self.today)

    def test_clean_scan(self):
        self.assertEqual(gate.validate({"results": []}, 0, self.today), [])


if __name__ == "__main__":
    unittest.main()
