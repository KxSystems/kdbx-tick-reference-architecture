"""HTTP boundary and injection checks against a running default-port gateway."""
import concurrent.futures
import json
import unittest
import urllib.error
import urllib.parse
import urllib.request


def get(path):
    try:
        with urllib.request.urlopen('http://127.0.0.1:5013' + path, timeout=10) as response:
            return response.status, json.load(response)
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode()


class HTTP(unittest.TestCase):
    def test_happy(self):
        for table in ('energy', 'weather'):
            code, rows = get(f'/{table}/rdb')
            self.assertEqual(code, 200)
            self.assertIsInstance(rows, list)
            self.assertGreater(len(rows), 0)

    def test_missing_required_date(self):
        code, body = get('/energy/hdb')
        self.assertEqual(code, 400, body)

    def test_unknown_path(self):
        self.assertEqual(get('/not-an-endpoint')[0], 404)

    def test_unicode_and_code_are_literal_symbols(self):
        for symbol in ('日本語', '";delete from energy;"', "'; DROP TABLE energy; --", '../../../etc/passwd'):
            code, rows = get('/energy/rdb?' + urllib.parse.urlencode({'s': symbol}))
            self.assertEqual((code, rows), (200, []))
        self.assertGreater(len(get('/energy/rdb')[1]), 0)

    def test_concurrent_metadata(self):
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(get, ['/energy/meta'] * 16))
        self.assertTrue(all(code == 200 and isinstance(body, list) for code, body in results))
        self.assertTrue(all(body == results[0][1] for _, body in results))


if __name__ == '__main__':
    unittest.main(verbosity=2)
