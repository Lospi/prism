import unittest

from audit import audit, fit
from extract import extract


def song(origin, delay, pid):
    return [[origin, "start", 40, 0], [origin + delay, "transition", pid, True],
            *[[origin + n, "sample", n] for n in (10, 20, 30, 40)]]


class AuditTests(unittest.TestCase):
    def test_numeric_only(self):
        self.assertEqual(extract(dict(category="Playback", eventMessage="title timeStamp:time:10.10s")),
                         ["sample", 10.1])

    def test_dedup(self):
        self.assertIsNone(fit([(10, "sample", 10), (11, "sample", 10), (30, "sample", 30)]))

    def test_late_notice(self):
        first, last = audit(song(0, .3, 1) + song(40, .9, 1))
        self.assertTrue(first["contiguous"])
        self.assertTrue(first["terminal"])
        self.assertAlmostEqual(first["interval_error"], .6)
        self.assertAlmostEqual(first["end_delay"], .9)
        self.assertNotIn("gap", last)

    def test_early_cut(self):
        first, _ = audit(song(0, 0, 1)[:-1] + song(35, 0, 1))
        self.assertFalse(first["contiguous"])
        self.assertFalse(first["terminal"])

    def test_restart(self):
        first, _ = audit(song(0, .2, 1) + song(40, .6, 2))
        self.assertNotIn("end_delay", first)
