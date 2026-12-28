import unittest

import fakes
import assess


def evaluate(world, **events):
    args = dict(Mode="failover", AlarmCheck="required", IncidentTime="", ExecutionId="me", Config=fakes.CONFIG)
    args.update(events)
    return assess.handler(args, None, client=world.client, sleep=lambda s: None, now=fakes.NOW)


class StopRules(unittest.TestCase):
    def setUp(self):
        self.w = fakes.World()

    def assert_stops(self, rule, **events):
        out = evaluate(self.w, **events)
        self.assertEqual(out["Decision"], "stop", out)
        self.assertTrue(out["StopReason"].startswith("Rule %d:" % rule), out["StopReason"])

    def test_healthy_target_proceeds(self):
        out = evaluate(self.w)
        self.assertEqual((out["Decision"], out["StopReason"], out["EffectiveMode"]), ("proceed", "none", "failover"))

    def test_approval_message_is_one_line(self):
        message = evaluate(self.w)["ApprovalMessage"]
        self.assertRegex(message, r"\A.{1,4096}\Z")
        self.assertTrue(message.startswith("[FAILOVER]"))
        self.assertIn("run me", message)

    def test_approval_message_removes_line_breaks_from_values(self):
        message = assess.build_approval_message(
            "failover", [], {"AuroraGlobalDBRPOLag": "a\nb\r\nc"}, {"aurora": "d\u2028e"}, "me"
        )
        self.assertIn("RPO lag: a b c.", message)
        self.assertEqual(message.splitlines(), [message])

    def test_rule_1_already_writer(self):
        self.w.tokyo_is_writer = True
        self.assert_stops(1)

    def test_rule_2_failover_in_progress(self):
        self.w.failover_state = dict(Status="failing-over")
        self.assert_stops(2)

    def test_rule_3_older_run(self):
        self.w.runs = [fakes.run("me"), fakes.run("old", minutes_ago=5, status="Waiting")]
        self.assert_stops(3)

    def test_rule_3_newer_run_is_ignored(self):
        self.w.runs = [fakes.run("me", minutes_ago=5), fakes.run("new")]
        self.assertEqual(evaluate(self.w)["Decision"], "proceed")

    def test_rule_3_finished_run_is_ignored(self):
        self.w.runs = [fakes.run("me"), fakes.run("old", minutes_ago=5, status="Success")]
        self.assertEqual(evaluate(self.w)["Decision"], "proceed")

    def test_rule_3_equal_start_times_let_exactly_one_continue(self):
        self.w.runs = [fakes.run("aaa"), fakes.run("bbb")]
        decisions = [evaluate(self.w, ExecutionId=i)["Decision"] for i in ("aaa", "bbb")]
        self.assertEqual(decisions, ["proceed", "stop"])

    def test_rule_3_own_run_not_listed_stops_if_another_is_active(self):
        self.w.runs = [fakes.run("other")]
        self.assert_stops(3)

    def test_rule_3_reads_every_page(self):
        self.w.page_size = 1
        self.w.runs = [fakes.run("me"), fakes.run("old", minutes_ago=5)]
        self.assert_stops(3)

    def test_rule_4_recovered(self):
        self.w.alarm_state = "OK"
        self.assert_stops(4)

    def test_rule_4_unreadable_alarm_stops(self):
        self.w.alarm_error = RuntimeError("denied")
        self.assert_stops(4)

    def test_rule_4_skipped_but_others_apply(self):
        self.w.alarm_state = "OK"
        self.assertEqual(evaluate(self.w, AlarmCheck="skip")["Decision"], "proceed")
        self.w.tokyo_is_writer = True
        self.assert_stops(1, AlarmCheck="skip")

    def test_rule_5_cluster_unreadable(self):
        self.w.global_error = RuntimeError("boom")
        self.assert_stops(5)

    def test_rule_5_tokyo_not_a_member(self):
        self.w.tokyo_member = False
        self.assert_stops(5)


class Mode(unittest.TestCase):
    def setUp(self):
        self.w = fakes.World()

    def test_drill_forces_dry_run(self):
        self.w.force_fail = "true"
        out = evaluate(self.w)
        self.assertEqual(out["EffectiveMode"], "dry_run")
        self.assertIn("DRILL", out["Summary"])
        self.assertTrue(out["Summary"].startswith("[DRY_RUN]"))

    def test_unreadable_drill_setting_proceeds(self):
        self.w.lambda_error = RuntimeError("boom")
        out = evaluate(self.w)
        self.assertEqual((out["Decision"], out["EffectiveMode"]), ("proceed", "failover"))
        self.assertIn("Drill status unknown", out["Summary"])

    def test_dry_run_is_never_raised_to_failover(self):
        self.assertEqual(evaluate(self.w, Mode="dry_run")["EffectiveMode"], "dry_run")
        self.assertEqual(evaluate(self.w, Mode="anything")["EffectiveMode"], "dry_run")


class Evidence(unittest.TestCase):
    def setUp(self):
        self.w = fakes.World()

    def test_summary_content(self):
        text = evaluate(self.w, IncidentTime="2027-01-01T10:06:00+0000")["Summary"]
        for part in (
            "CONFIRMED: ALARM since 10:10 UTC",
            "writer: capstone-cluster",
            "Tokyo: cluster available, 2 of 2 instances available",
            "RPO lag: 850 ms, last reported 10:10 UTC",
            "Singapore Aurora: available",
            "Singapore driver-service: 1 of 2 tasks running",
        ):
            self.assertIn(part, text)

    def test_singapore_unreachable_proceeds(self):
        self.w.singapore_error = TimeoutError("timed out")
        out = evaluate(self.w)
        self.assertEqual(out["Decision"], "proceed")
        self.assertIn("Singapore Aurora: no answer", out["Summary"])
        self.assertIn("Singapore bff-client: no answer", out["Summary"])

    def test_no_lag_data(self):
        self.w.lag_values = []
        self.assertIn("RPO lag: no data", evaluate(self.w)["Summary"])

    def test_unhealthy_target_is_a_warning_not_a_stop(self):
        self.w.instance_status = "modifying"
        out = evaluate(self.w)
        self.assertEqual(out["Decision"], "proceed")
        self.assertIn("Tokyo: WARNING", out["Summary"])

    def test_longest_summary_fits(self):
        self.w.force_fail = "true"
        self.w.failover_state = dict(Status="x" * 5000)
        self.w.singapore_status = "y" * 5000
        out = evaluate(self.w, AlarmCheck="skip", IncidentTime="z" * 5000)
        self.assertLessEqual(len(out["Summary"]), 4096)

    def test_normal_summary_is_not_truncated(self):
        self.assertTrue(evaluate(self.w)["Summary"].endswith("then approve."))


if __name__ == "__main__":
    unittest.main()
