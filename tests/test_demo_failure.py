import unittest


class DemoFailure(unittest.TestCase):
    def test_fails_on_purpose(self):
        self.fail("Deliberate failure: evidence for issue #115. Never merge.")
