import unittest

import fakes
import wait_for_writer

EVENTS = dict(
    Region="ap-northeast-1",
    GlobalClusterId="capstone-global-cluster",
    TargetClusterArn=fakes.TOKYO_ARN,
    TargetClusterId="capstone-dr-cluster",
)


class Clock:
    """Time moves only when the script sleeps. on_sleep lets a test change the world."""

    def __init__(self, on_sleep=None):
        self.t, self.on_sleep = 0, on_sleep

    def monotonic(self):
        return self.t

    def sleep(self, seconds):
        self.t += seconds
        if self.on_sleep:
            self.on_sleep(self.t)


def wait(world, clock):
    return wait_for_writer.handler(EVENTS, None, client=world.client, sleep=clock.sleep, monotonic=clock.monotonic)


class WaitForWriter(unittest.TestCase):
    def setUp(self):
        self.w = fakes.World()
        self.w.tokyo_is_writer = True

    def test_ready_at_once(self):
        clock = Clock()
        self.assertEqual(wait(self.w, clock)["Writer"], fakes.TOKYO_ARN)
        self.assertEqual(clock.t, 0)

    def test_ready_later(self):
        self.w.tokyo_is_writer = False
        clock = Clock(lambda t: setattr(self.w, "tokyo_is_writer", t >= 60))
        wait(self.w, clock)
        self.assertEqual(clock.t, 60)

    def test_never_ready_raises_within_the_step_limit(self):
        self.w.tokyo_is_writer = False
        clock = Clock()
        with self.assertRaisesRegex(RuntimeError, "not the global writer"):
            wait(self.w, clock)
        self.assertLessEqual(clock.t, 540)

    def test_writer_flag_is_not_enough(self):
        self.w.instance_status = "rebooting"
        with self.assertRaisesRegex(RuntimeError, "writer instance is rebooting"):
            wait(self.w, Clock())

    def test_cluster_not_available(self):
        self.w.cluster_status = "modifying"
        with self.assertRaisesRegex(RuntimeError, "cluster is modifying"):
            wait(self.w, Clock())

    def test_read_errors_are_retried(self):
        self.w.global_error = RuntimeError("throttled")
        clock = Clock(lambda t: setattr(self.w, "global_error", None))
        wait(self.w, clock)
        self.assertEqual(clock.t, 15)


if __name__ == "__main__":
    unittest.main()
