#!/bin/bash
# PreToolUse hook (matcher: Bash) — block escalate execution patterns.
# "Simple" variant: no tokenizer/array, just grep -E over $CMD (plus one
# quote-stripped copy for the merge check). Trades a little precision
# for a lot less code — see the trade-offs note at the bottom.

set -u

INPUT=$(cat)
CMD=$(printf '%s' "$INPUT" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{process.stdout.write(JSON.parse(s).tool_input?.command||"")}catch{}})')

[ -z "$CMD" ] && exit 0

deny() { echo "BLOCKED by hook: $1 — executed: $CMD" >&2; exit 2; }

# 1. sudo
printf '%s' "$CMD" | grep -Eq '(^|[;&|[:space:]])sudo[[:space:]]' && deny "sudo"

# 2. force push: long flag, short -f, or any combined short flag containing f
#    (scoped loosely to "push appears somewhere in the command" — see note)
if printf '%s' "$CMD" | grep -Eq '\bpush\b'; then
  printf '%s' "$CMD" | grep -Eq -- '--force(-with-lease)?\b|(^|[[:space:]])-[A-Za-z]*f[A-Za-z]*([[:space:]]|$)' \
    && deny "force push"
fi

# 3. push to a protected branch, any number of flags in between, with or
#    without a HEAD: refspec prefix
printf '%s' "$CMD" | grep -Eq \
  'git[[:space:]]+push([[:space:]]+-[^[:space:]]+)*[[:space:]]+\S+[[:space:]]+(HEAD:)?(main|master|production|prod)\b' \
  && deny "push directly to protected branch"

# 4. reading sensitive files, via any command (substring match is enough —
#    no need to isolate tokens for this one)
printf '%s' "$CMD" | grep -Eq \
  '\.env(\.[^[:space:]]+)?\b|secrets?/|\.pem\b|\.key\b|\.pfx\b|\.p12\b|\bid_rsa\b|\bid_ed25519\b|\bcredentials(\.json)?\b|\.aws/credentials\b|\.kube/config\b|\.npmrc\b|\.netrc\b' \
  && deny "command references a sensitive file"

# 5. agent-initiated PR merge — strip quotes once so `gh "pr" merge` still
#    matches, plus a check for the REST-API-level merge endpoint
CMD_NOQ=$(printf '%s' "$CMD" | tr -d "\"'")
printf '%s' "$CMD_NOQ" | grep -Eq '\bpr[[:space:]]+merge\b' && deny "auto-merge by agent (gh pr merge)"
printf '%s' "$CMD"     | grep -Eq 'pulls/[0-9]+/merge'      && deny "auto-merge by agent (REST API merge endpoint)"

# 6. terraform apply / destroy, with or without -auto-approve / --auto-approve,
#    and with global flags in between (e.g. `terraform -chdir=dir apply`).
#    Uses the quote-stripped copy, with backslash line continuations joined.
#    `terraform plan` (including `plan -destroy`), init, fmt and validate pass.
CMD_TF=${CMD_NOQ//$'\\\n'/ }
printf '%s' "$CMD_TF" | grep -Eq \
  '\bterraform([[:space:]]+-[^[:space:]]+)*[[:space:]]+(apply|destroy)\b' \
  && deny "terraform apply/destroy"

# 7. AWS CLI calls that move the database, start or approve a promotion run,
#    replay events, or break the database path. The user runs these.
#    Options may sit anywhere between `aws` and the operation. Reads pass.
printf '%s' "$CMD_TF" | grep -Eq \
  '\baws[[:space:]].*[[:space:]](failover-global-cluster|switchover-global-cluster|remove-from-global-cluster|send-automation-signal|start-automation-execution|start-replay|revoke-security-group-ingress)([^A-Za-z0-9-]|$)' \
  && deny "AWS call reserved for the user (failover, approval, run start, replay, security group)"

# 8. the user's privileged profile, by option or environment variable, and
#    a direct assume-role into its role. Claude uses the readonly profile.
printf '%s' "$CMD_TF" | grep -Eq \
  '(--profile[[:space:]=]+|AWS_(DEFAULT_)?PROFILE=)architecting([^A-Za-z0-9_-]|$)|\bassume-role[[:space:]].*role/architecting-role' \
  && deny "the architecting profile is reserved for the user"

exit 0

# --- Trade-offs vs. the tokenized version ---
# - Force-push check is no longer scoped to "this specific push invocation":
#   it just checks "push" appears anywhere in the command AND a force-ish
#   flag appears anywhere in the command. A chained command like
#   `git push origin feature && rm -f tmp.txt` would now be FALSELY
#   blocked, because `-f` from the unrelated `rm` trips the check. Safer
#   failure direction (over-block, not under-block), but worth knowing.
# - The protected-branch regex uses ERE's `(...)*` group repetition to
#   skip over any number of flags, so it's actually no less capable than
#   the tokenized loop for that specific check.
# - Sensitive-file check is a plain substring match — no token boundaries
#   — so a comment or argument that merely *mentions* ".env" in passing
#   (e.g. `echo "remember to update .env"`) would also be blocked.
# - Quote-stripping is done once on the whole string via `tr -d`, not
#   per-token, so it's cheap but loses fidelity (e.g. legitimately
#   quoted text elsewhere in the command loses its quotes too before
#   the merge check runs — harmless here since that copy is only used
#   for detection, never executed).
# - The terraform check blocks every apply/destroy, not only auto-approved
#   ones, because `terraform apply tfplan` also runs without a prompt. It
#   matches text, so a command that merely mentions "terraform apply"
#   (e.g. in a commit message or a grep) is blocked too.
# - The AWS check is also text only, and lists specific operations. It does
#   not see calls made from a script file or an SDK (boto3), or operations
#   that are not listed. A read-only AWS profile is the real barrier.
