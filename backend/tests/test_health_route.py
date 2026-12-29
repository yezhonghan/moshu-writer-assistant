import unittest

from fastapi.testclient import TestClient

from app.main import app


class HealthRouteTest(unittest.TestCase):
    def test_api_health_returns_json_before_spa_catch_all(self):
        client = TestClient(app)
        resp = client.get("/api/health")
        self.assertEqual(resp.status_code, 200)
        self.assertIn("application/json", resp.headers.get("content-type", ""))
        self.assertEqual(resp.json(), {"status": "ok"})


if __name__ == "__main__":
    unittest.main()
