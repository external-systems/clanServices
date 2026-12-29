"""The user data of an elastic worker: what is taken, and what is refused."""
import importlib.util
import json
import os
import pathlib
import stat
import tempfile
import unittest

SOURCE = os.environ.get("ELASTIC", str(pathlib.Path(__file__).parent.parent / "elastic.py"))
spec = importlib.util.spec_from_file_location("elastic", SOURCE)
program = importlib.util.module_from_spec(spec)
spec.loader.exec_module(program)

PEM = "-----BEGIN CERTIFICATE-----\nQUJD\n-----END CERTIFICATE-----\n"
GOOD = {"clanElastic": 1, "cluster": "k3s", "authKey": "hskey-auth-abcdefghijkl", "token": "abcdef.0123456789abcdef", "apiCa": PEM, "apiClient": PEM}


class Elastic(unittest.TestCase):
    def run_main(self, text, instance="4711", fail=0):
        with tempfile.TemporaryDirectory() as place:
            settings = {"cluster": "k3s", "metadata": "http://m", "userDataPath": "userdata", "instanceIdPath": "id", "tries": 3, "place": f"{place}/run", "hostname": f"{place}/hostname"}
            calls = []

            def get(url):
                calls.append(url)
                if len(calls) <= fail:
                    raise OSError("no route")
                return text if url.endswith("userdata") else instance

            given = []
            program.main(settings, get, lambda _: None, lambda path, user, _: given.append((pathlib.Path(path).name, user)))
            self.assertEqual(given, [("kubeapi-ca.crt.new", "haproxy"), ("kubeapi-client.pem.new", "haproxy")])
            files = {path.name: (path.read_text(), stat.S_IMODE(path.stat().st_mode)) for path in pathlib.Path(place, "run").iterdir()}
            return pathlib.Path(place, "hostname").read_text(), files

    def test_the_machine_gets_its_name_and_its_files(self):
        name, files = self.run_main(json.dumps(GOOD), fail=2)
        self.assertEqual(name, "k3s-4711")
        self.assertEqual(files["token"], (GOOD["token"] + "\n", 0o400))
        self.assertEqual(sorted(files), ["authkey", "kubeapi-ca.crt", "kubeapi-client.pem", "token"])

    def test_nothing_is_written_without_an_answer(self):
        with self.assertRaises(SystemExit):
            self.run_main(json.dumps(GOOD), fail=9)

    def test_wrong_user_data_is_refused_and_never_shown(self):
        for change in ({"clanElastic": 2}, {"cluster": "other"}, {"token": "secret value;x"}, {"authKey": None}, {"apiCa": "x"}):
            with self.assertRaises(SystemExit) as stopped:
                self.run_main(json.dumps({**GOOD, **change}))
            self.assertNotIn("secret value", str(stopped.exception))
        for text in ("#cloud-config\n", "[]", ""):
            with self.assertRaises(SystemExit):
                self.run_main(text)

    def test_an_id_that_is_no_name_is_refused(self):
        for instance in ("", "a/b", "x" * 80, "<html>"):
            with self.assertRaises(SystemExit):
                self.run_main(json.dumps(GOOD), instance=instance)


if __name__ == "__main__":
    unittest.main()
