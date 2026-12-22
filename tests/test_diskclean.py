"""磁盘清理的安全检查。只在临时目录里造假文件当家目录，不移动、不删除任何真实文件。
运行：python3 -B tests/test_diskclean.py
"""
import http.client
import os
import shutil
import sys
import tempfile
import threading
import unittest

TMP = os.path.realpath(tempfile.mkdtemp(prefix="memclean-test-"))
os.environ["HOME"] = TMP
os.environ["PYTEST_CURRENT_TEST"] = "1"  # 出错不上报网关
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "Resources", "diskclean"))
import diskclean as dc  # noqa: E402
import diskclean_mcp as mcp  # noqa: E402


def make(rel, data=b"x"):
    p = os.path.join(TMP, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "wb") as f:
        f.write(data)
    return p


class Duplicates(unittest.TestCase):
    def dups(self, paths):
        dc.state["items"].clear()
        for p in paths:
            dc.add_item(p, os.path.getsize(p), "其他", False)
        dc.mark_duplicates({os.path.getsize(paths[0]): list(paths)})
        return [i for i in dc.state["items"].values() if i.get("duplicate_of")]

    def test_middle_differs_is_not_duplicate(self):
        head, tail = b"h" * (4 << 20), b"t" * (4 << 20)
        a = make("dup/a.bin2", head + b"A" * 1024 + tail)
        b = make("dup/b.bin2", head + b"B" * 1024 + tail)
        self.assertEqual(self.dups([a, b]), [])

    def test_identical_is_duplicate(self):
        a = make("dup/c.dat", b"same" * 1000)
        b = make("dup/d.dat", b"same" * 1000)
        self.assertEqual(len(self.dups([a, b])), 1)

    def test_hardlink_is_not_duplicate(self):
        a = make("dup/e.dat", b"link" * 1000)
        b = os.path.join(TMP, "dup/f.dat")
        os.link(a, b)
        self.assertEqual(self.dups([a, b]), [])


class TrashCheck(unittest.TestCase):
    def test_refuses_app_data(self):
        for rel in ["Library/Keychains/login.keychain-db", "Library/Mobile Documents/com~apple~CloudDocs",
                    "Library/Mobile Documents/com~apple~CloudDocs/合同", "Library/Application Support/SomeApp",
                    "Library/Containers/com.example.app", "Library/Group Containers/group.x", "Library/Mail/V10",
                    "Library/Messages/chat.db", "Library/Preferences/com.example.plist", ".ssh/id_ed25519",
                    "Pictures/Photos Library.photoslibrary/database", "library/keychains/login.keychain-db"]:
            p = make(rel + ("/f" if "." not in os.path.basename(rel) else ""))
            p = os.path.join(TMP, rel)
            if os.path.lexists(p):
                self.assertTrue(mcp._check(p), rel)

    def test_allows_junk(self):
        for rel in ["Library/Caches/SomeApp/f", "Library/Logs/SomeApp/f", "Downloads/big.zip",
                    "Library/Application Support/MobileSync/Backup/uuid/f",
                    "Library/Developer/Xcode/DerivedData/p/f", "code/p/node_modules/f"]:
            make(rel)
            p = os.path.join(TMP, rel[:-2] if rel.endswith("/f") else rel)
            self.assertIsNone(mcp._check(p), rel)

    def test_preview_dedupes_nested_and_repeated(self):
        make("Downloads/pack/inner/a", b"a" * 4096)
        outer = os.path.join(TMP, "Downloads/pack")
        inner = os.path.join(TMP, "Downloads/pack/inner")
        out = mcp.trash_items({"targets": [inner, outer, outer, "~/Downloads/pack"]})
        self.assertIn("将把 1 项", out)


class Http(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = dc.ThreadingHTTPServer(("127.0.0.1", 0), dc.Handler)
        dc.PORT = cls.srv.server_address[1]
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def request(self, method, path, host=None):
        c = http.client.HTTPConnection("127.0.0.1", dc.PORT, timeout=10)
        c.putrequest(method, path, skip_host=True)
        c.putheader("Host", host or f"127.0.0.1:{dc.PORT}")
        c.putheader("Content-Length", "2" if method == "POST" else "0")
        c.endheaders(b"{}" if method == "POST" else None)
        return c.getresponse().status

    def test_foreign_host_rejected(self):
        evil = f"evil.example.com:{dc.PORT}"
        self.assertEqual(self.request("GET", "/api/log", evil), 403)
        self.assertEqual(self.request("POST", "/api/reveal", evil), 403)

    def test_own_host_ok(self):
        self.assertEqual(self.request("GET", "/api/log"), 200)
        self.assertEqual(self.request("GET", "/api/log", f"localhost:{dc.PORT}"), 200)
        self.assertEqual(self.request("POST", "/api/reveal"), 200)


if __name__ == "__main__":
    try:
        unittest.main()
    finally:
        shutil.rmtree(TMP, ignore_errors=True)
