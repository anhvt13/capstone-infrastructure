"""Renders the template with terraform and checks the step graph. No AWS access."""

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest

import fakes

RUNBOOK_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def render():
    variables = dict(
        runbook_role_arn="arn:aws:iam::123456789012:role/capstone-dr-promotion-runbook",
        topic_arn="arn:aws:sns:ap-northeast-1:123456789012:Automation-capstone-dr-alerts",
        approver_arns=["arn:aws:iam::123456789012:role/architecting-role"],
        approval_timeout_seconds=14400,
        config=fakes.CONFIG,
    )
    # jsonencode writes valid HCL for these values.
    args = ", ".join("%s = %s" % (k, json.dumps(v)) for k, v in variables.items())
    args += ', assess_script = file("%s/assess.py"), wait_script = file("%s/wait_for_writer.py")' % (
        RUNBOOK_DIR,
        RUNBOOK_DIR,
    )
    template = "%s/promote-database.yaml.tftpl" % RUNBOOK_DIR
    text = 'templatefile("%s", { %s })' % (template, args)
    with tempfile.TemporaryDirectory() as empty:
        def console(expression):
            out = subprocess.run(
                ["terraform", "console"], input=expression + "\n", cwd=empty, capture_output=True, text=True, check=True
            ).stdout
            return json.loads(json.loads(out))

        return console("jsonencode(yamldecode(%s))" % text), console("jsonencode(%s)" % text)


def next_steps(steps, index):
    step = steps[index]
    out = []
    if step["action"] == "aws:branch":
        out = [c["NextStep"] for c in step["inputs"]["Choices"]] + [step["inputs"]["Default"]]
    elif not step.get("isEnd"):
        out = [step["nextStep"]]
    if step.get("onFailure", "").startswith("step:"):
        out.append(step["onFailure"][5:])
    return out


@unittest.skipUnless(shutil.which("terraform"), "terraform is not installed")
class Runbook(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.doc, cls.text = render()
        cls.steps = cls.doc["mainSteps"]
        cls.by_name = dict((s["name"], s) for s in cls.steps)
        cls.graph = dict((s["name"], next_steps(cls.steps, i)) for i, s in enumerate(cls.steps))

    def reachable(self, start, without=()):
        seen, todo = set(), [start]
        while todo:
            name = todo.pop()
            if name not in seen and name not in without:
                seen.add(name)
                todo += self.graph[name]
        return seen

    def test_every_reference_exists_and_every_step_is_reachable(self):
        for name, targets in self.graph.items():
            for target in targets:
                self.assertIn(target, self.by_name, name)
        self.assertEqual(self.reachable("assess"), set(self.by_name))

    def test_every_step_has_an_explicit_next_step_or_end(self):
        for step in self.steps:
            if step["action"] != "aws:branch":
                self.assertTrue(step.get("isEnd") or step.get("nextStep"), step["name"])

    def test_no_path_reaches_failover_without_approval_and_recheck(self):
        for required in ("requestApproval", "recheck", "decideAgain"):
            self.assertNotIn("failover", self.reachable("assess", without=(required,)), required)

    def test_the_report_is_sent_before_approval_is_asked(self):
        self.assertNotIn("requestApproval", self.reachable("assess", without=("sendEvidence",)))
        self.assertIn("{{ assess.Summary }}", self.by_name["sendEvidence"]["inputs"]["Message"])
        self.assertEqual(self.by_name["requestApproval"]["inputs"]["Message"], "{{ assess.ApprovalMessage }}")

    def test_a_refused_approval_never_continues(self):
        step = self.by_name["requestApproval"]
        self.assertEqual(step["onFailure"], "step:notifyNotApproved")
        self.assertNotIn("failover", self.reachable("notifyNotApproved"))

    def test_failover_call(self):
        step = self.by_name["failover"]
        self.assertEqual(step["maxAttempts"], 1)
        self.assertIs(step["inputs"]["AllowDataLoss"], True)
        self.assertEqual(step["inputs"]["TargetDbClusterIdentifier"], fakes.TOKYO_ARN)

    def test_recheck_keeps_the_approved_mode(self):
        payload = self.by_name["recheck"]["inputs"]["InputPayload"]
        self.assertEqual(payload["Mode"], "{{ assess.EffectiveMode }}")

    def test_every_output_reference_exists(self):
        for step, output in re.findall(r"\{\{ (\w+)\.(\w+) \}\}", self.text):
            names = [o["Name"] for o in self.by_name[step].get("outputs", [])]
            self.assertIn(output, names, step)

    def test_scripts_are_embedded_unchanged(self):
        for step, name in (("assess", "assess.py"), ("recheck", "assess.py"), ("waitForWriter", "wait_for_writer.py")):
            with open(os.path.join(RUNBOOK_DIR, name)) as f:
                source = f.read()
            self.assertNotIn("{{", source, name)
            self.assertEqual(self.by_name[step]["inputs"]["Script"].rstrip("\n"), source.rstrip("\n"), step)

    def test_no_yaml_anchors_or_aliases(self):
        # SSM answers "YAML not well-formed" to them, although terraform's yamldecode accepts them.
        found = [line for line in self.text.splitlines() if re.search(r"^\s*(-|[\w.]+:)\s+[&*][A-Za-z_]", line)]
        self.assertEqual(found, [])

    def test_both_script_steps_declare_the_same_outputs(self):
        self.assertEqual(self.by_name["assess"]["outputs"], self.by_name["recheck"]["outputs"])

    def test_size_limit(self):
        self.assertLess(len(self.text.encode()), 64 * 1024)


if __name__ == "__main__":
    unittest.main()
