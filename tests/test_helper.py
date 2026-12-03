import contextlib
import datetime
import io
from pathlib import Path
import socket
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import helper


class Validate(unittest.TestCase):
    defaults = Path(__file__).resolve().parents[1] / "config" / "default.conf"

    def config(self, **changes):
        entries = dict(row.split("=", 1) for row in self.defaults.read_text().splitlines())
        entries.update(DOMAIN="SITE.RFM.TEST", EMAIL="test@example.com")
        entries.update(changes)
        with tempfile.TemporaryDirectory() as directory, contextlib.redirect_stdout(io.StringIO()) as out:
            config = Path(directory) / "config"
            config.write_text("\n".join(f"{k}={v}" for k, v in entries.items()), encoding="utf-8")
            helper.validate(config)
            return dict(line.split("=", 1) for line in out.getvalue().splitlines())

    def test_local_defaults_and_ipv6(self):
        self.assertEqual(self.config()["DOMAIN"], "site.rfm.test")
        self.assertEqual(self.config(LISTEN="127.0.0.1,0:0:0:0:0:0:0:1", PORT="0008443")["LISTEN"], "127.0.0.1,::1")

    def test_central_dual_stack_and_whitelist(self):
        got = self.config(MODE="central", LISTEN="0.0.0.0,::", TARGET_HOST="2001:db8::2",
                          ALLOW="192.0.2.22,2001:db8:1::/64")
        self.assertEqual(got["ALLOW"], "192.0.2.22/32,2001:db8:1::/64")

    def test_invalid_settings(self):
        for config in ({"LISTEN": "0.0.0.0"}, {"LISTEN": "127.0.0.1;include"}, {"HTTP_GLOBAL": "0"},
                       {"MODE": "central"}, {"RESPONSE_BPS": "1"}, {"BUDGET_GB": "500"},
                       {"MODE": "central", "TARGET_HOST": "example.com", "ALLOW": "::/0"}):
            with self.subTest(config=config), self.assertRaises(ValueError):
                self.config(**config)

    def test_optional_http01_email(self):
        self.assertEqual(self.config(CERT_MODE="http-01", EMAIL="")["EMAIL"], "")
        self.assertEqual(self.config(CERT_MODE="http-01")["EMAIL"], "test@example.com")
        with self.assertRaisesRegex(ValueError, "EMAIL"):
            self.config(CERT_MODE="http-01", EMAIL="invalid")
        with self.assertRaisesRegex(ValueError, "EMAIL"):
            self.config(CERT_MODE="cloudflare", EMAIL="")


class LocalHelpers(unittest.TestCase):
    def test_listener_conflict(self):
        with socket.socket() as service:
            service.bind(("127.0.0.1", 0))
            service.listen(1)
            port = str(service.getsockname()[1])
            with self.assertRaisesRegex(ValueError, "无法监听"):
                helper.port_check(port, "127.0.0.1", "")
            helper.port_check(port, "127.0.0.1", "127.0.0.1")

    def test_archive_traversal_and_symlink(self):
        for name, link in (("../escape", False), ("config", True), ("/config", False)):
            with self.subTest(name=name, link=link), tempfile.TemporaryDirectory() as d:
                archive = Path(d) / "input.tar.gz"
                with tarfile.open(archive, "w:gz") as bundle:
                    entry = tarfile.TarInfo(name)
                    if link:
                        entry.type = tarfile.SYMTYPE
                        entry.linkname = "/etc/shadow"
                    bundle.addfile(entry)
                with self.assertRaises(ValueError):
                    helper.safe_unpack(archive, d, "backup")
                self.assertFalse((Path(d) / "config").exists())

    def test_log_layers(self):
        stamp = datetime.datetime.now().timestamp()
        with tempfile.TemporaryDirectory() as d, contextlib.redirect_stdout(io.StringIO()) as out:
            Path(d, "tcp.log").write_text(f"{stamp} 127.0.0.1 200 800 1000 0.020\n")
            Path(d, "http.log").write_text(f"{stamp} 127.0.0.1 200 80 500 0.001 PASSED PASSED\n")
            helper.statistics(d)
            self.assertIn("响应体 80 B", out.getvalue())
            self.assertIn("接收 800 B · 发送 1000 B", out.getvalue())

    def test_vnstat_month(self):
        now = datetime.date.today()
        record = {"interfaces": [{"name": "eth0", "traffic": {"month": [
            {"date": {"year": now.year, "month": now.month}, "rx": 10, "tx": 5}
        ]}}]}
        import json
        original = helper.sys.stdin
        helper.sys.stdin = io.StringIO(json.dumps(record))
        try:
            with contextlib.redirect_stdout(io.StringIO()) as out:
                helper.month_total("eth0")
            self.assertEqual(out.getvalue().strip(), "15")
        finally:
            helper.sys.stdin = original


if __name__ == "__main__":
    unittest.main()
