# Copyright 2026 Genie Code
# SPDX-License-Identifier: Apache-2.0
#
# Builds the step summary (GitHub flavored Markdown) from the CLI's JSON
# report, read with jq -s. action/report.sh runs it with the values it mapped
# itself: $exit, $outcome, $status and $scan, the only ones used outside the
# code fence.
#
# Every value taken from the report is untrusted. Each is cut to max_text
# characters, then each character of the set listed above unsafe below is
# replaced by a visible \uXXXX escape (visible); other characters, other
# format characters among them, are kept. The whole of it sits in a code
# fence longer than any run of backticks it holds (fence), so its markdown
# is not rendered and it cannot end the fence. The lists are capped, so the
# summary stays far below the 1 MiB GitHub allows a step.
#
# Written for jq 1.6 and later: no regular expressions, an else on every if.

def max_text: 120;
def max_records: 20;
def max_changes: 5;
def max_types: 20;

def obj: if type == "object" then . else {} end;
def arr: if type == "array" then . else [] end;

def hex4: . as $n | "0123456789abcdef" as $h
  | [4096, 256, 16, 1] | map((($n / .) | floor) % 16 | $h[.:(. + 1)]) | add;

# C0 and C1 controls, DEL, soft hyphen, the Arabic letter mark, the
# Mongolian vowel separator, zero-width and directional marks, line and
# paragraph separators, bidirectional embeddings, overrides and isolates,
# invisible operators, the byte order mark and interlinear annotation marks.
def unsafe: . < 32 or (. >= 127 and . < 160) or . == 173 or . == 1564 or . == 6158
  or (. >= 8203 and . <= 8207) or (. >= 8232 and . <= 8238) or (. >= 8288 and . <= 8303)
  or . == 65279 or (. >= 65529 and . <= 65531);

def visible: explode | map(if unsafe then "\\u" + hex4 else [.] | implode end) | add // "";

def cut: if length > max_text then .[:max_text] + "..." else . end;

def text:
  if type == "string" then cut | visible
  elif type == "number" or type == "boolean" then tostring
  elif type == "null" then "(none)"
  else tojson | cut | visible
  end;

def more($list; $cap; $what):
  if ($list | length) > $cap then "  and \(($list | length) - $cap) more \($what)" else empty end;

def scan_lines:
  (.scan | obj) as $s
  | "scan \($s.id | text): \($s.status | text)"
    + (if $s.status_reason == null then "" else " (\($s.status_reason | text))" end),
    "resources: \($s.total_resources | text), drifted: \($s.drifted_count | text)",
    (if ($s.coverage | type) == "object" then
       ($s.coverage) as $c
       | "resource types: \($c.types_checked | text) of \($c.types_total | text) checked, \($c.types_failed | text) failed, \($c.types_unsupported | text) unsupported"
     else empty end),
    (($s.failed_types | arr) as $f
     | if ($f | length) > 0 then
         "failed types:",
         ($f[:max_types][] | obj | "  \(.type | text): \(.reasons | arr | .[:max_changes] | map(text) | join(", "))"),
         more($f; max_types; "failed types")
       else empty end),
    (($s.unsupported_types | obj | .types | arr) as $u
     | if ($u | length) > 0 then
         "unsupported types:",
         ($u[:max_types][] | "  \(text)"),
         more($u; max_types; "unsupported types")
       else empty end);

def record_lines:
  obj
  | "- \(.severity | text) \(.resource_type | text) \(.resource_name | text): \(.drift_type | text)",
    ((.changes | arr) as $c
     | ($c[:max_changes][] | obj | "    \(.field | text): \(.expected | text) -> \(.actual | text)"),
       (if ($c | length) > max_changes then "    and \(($c | length) - max_changes) more fields" else empty end));

def findings_lines:
  (if .findings_error == null then empty else "the detected drift records could not be read: \(.findings_error | text)" end),
  (if (.findings | type) == "object" then
     (.findings.records | arr) as $r
     | "detected drift records of the project: \(.findings.total | text); \([$r | length, max_records] | min) of the \($r | length) in the report listed here",
       ($r[:max_records][] | record_lines)
   else empty end);

def longest_backticks:
  [explode | foreach .[] as $c (0; if $c == 96 then . + 1 else 0 end; .)] | max // 0;

def fence($body):
  ([($body | longest_backticks) + 1, 3] | max) as $n
  | ([range(0; $n)] | map("`") | add) as $f
  | $f + "\n" + $body + "\n" + $f;

.[0]
| [scan_lines, findings_lines] | join("\n") as $body
| "### StateRadar drift scan\n\n"
  + "stateradar scan exited \($exit): outcome \($outcome), scan \($scan) \($status).\n\n"
  + "The values below come from the report as the server and the state gave them, cut to \(max_text) characters, with control characters and some invisible format characters shown as \\u escapes; the report file holds all of it.\n\n"
  + fence($body)
