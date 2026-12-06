# shellcheck shell=bash
# Shared "is this a question or a wait, and what can the captain answer" rule.
# Usage: . bin/fm-bearings-question-lib.sh; splice "$FM_BEARINGS_QUESTION_JQ_DEFS"
# ahead of a jq program, then call `is_wait($row)`, `is_announcement($row)`,
# `is_review($row)`, `is_merge_ask($row)`, `default_options($row)`, `option_parse`,
# `recover_options`, `sentences`, `quote_span`, `unbalanced_quote` and
# `asking_sentence`.
#
# ONE OWNER for the board's question rules. The bearings snapshot decides which
# non-live holds still reach the board as questions, and the board payload
# decides which rows are cards versus waiting rows and what choices a card
# offers. Both read the same reason text, so the wait test and the default
# choices live here and neither program restates them.
#
# is_wait($row): a reason whose first sentence records that the captain parked,
# deferred, or paused it ("Parked by the captain on <date> ...") is a wait even
# when it also carries the question to ask later, because the captain already
# answered it with that park; a reason that says it is "not a captain
# decision" (or "not a decision for the captain") is a wait wherever it says
# so; otherwise a reason with a question mark or its
# own option list (option_parse) is a question, even when an option says
# "until" or "wait"; otherwise a hold_until or until date, a hold whose bucket is blocked
# (it waits on another task), a status blocked line with no decision key whose
# reason names what it waits on anywhere (depends on, waits or waiting on or
# for, blocked on or by, or parked, paused or held until), a reason that opens with a time gate naming a date
# ("not before 2026-12-01", "revisit after ..."), or a reason that opens with
# parks, pauses, freezes or frozen, resumes, holds until, waits for or on,
# until, or re-runs is a wait. The keyword test is anchored to the start of the
# cleaned reason.
#
# is_announcement($row): a status row (source "status") that only announces a
# page, report, or PR/MR is live or ready ("review page live: <url>", "PR ready:
# <url>") and asks nothing - no question mark, no option list, no choose,
# pick, decide, or which. Such a row is not a decision; the board folds its
# link into the card for the same work and drops the row when no card exists.
#
# is_review($row): a row that asks the captain to review a PR/MR rather than to
# decide about it - a review-ready row, a review-page row, or a reason that names
# a "review page" or asks to review or re-review the PR, MR, merge request, or
# pull request. The captain's own approval of every PR/MR such a row names
# settles it (bin/fm-bearings-board-payload.sh).
#
# is_merge_ask($row): a row whose question is whether to merge its PRs/MRs, so
# their merge or close settles it (bin/fm-bearings-board-payload.sh). It is a
# review row (is_review); an asking sentence (asking_sentence) that says merge
# (says_merge: merge after a determiner and before another noun, as in "the
# merge refusals" or "the merge request", only names something and does not
# count), or approve with a
# PR, MR, pull request, merge request, or pulls/merge_requests URL; a reason
# with no question mark that opens a sentence with merge (as is_action reads
# it); or a recorded or listed option whose label opens with merge. Any other
# question - apply, delete, or deploy after the merge - is not a merge ask,
# whatever its links say.
#
# clean_reason: reason text as the captain reads it - every `corr=<hex>`
# correlation token and a leading "captain hold <id>: " label removed, and
# every sentence addressed to firstmate (one that opens "Firstmate:" or
# "Firstmate,") dropped unless it is the whole text. A sentence that only
# mentions firstmate stays.
#
# sentences: a text split into its sentences, each without leading space. A
# sentence ends at "." or "?" before a space or the end of the text, and at "!"
# only before a space and a capital or at the end of the text, but
# never at the "." of an abbreviation - e.g., i.e., etc. or vs. (any case) -
# nor inside a quoted span (quote_span), so a shell argument such as
# -var="a. b" or a quoted 'Ship? Yes' stays in its sentence.
#
# quote_span: the regex of one quoted span - a straight or curly double-quoted
# string, a backtick code span, or a single-quoted span. A single quote opens a
# span only after a non-letter and before a non-space, and closes one only
# after a non-space and before a non-letter; inside, it may only sit between
# two letters. So an apostrophe (don't, captain's, the PRs', '90s) never opens
# or closes a span, and a span never reaches across one.
#
# unbalanced_quote: the first quote mark a text leaves open once its quote_span
# spans are taken out - a straight or curly double quote, a backtick, or a
# single quote before a letter after a non-letter ('Ship?) - else null. An
# apostrophe never counts: one between letters, after a letter (the PRs'), or
# before a digit ('90s) or a common elision ('tis, 'em, 'til, 'n') is not an
# open quote.
#
# asking_sentence: the sentence that asks - the first of sentences that ends
# in "?", without that "?", so a "?" inside a quoted span never ends it; a text
# with none is read up to its first "?" and its last sentence there taken.
#
# option_parse: a reason that lists its own options, split into {lead, options,
# tail} - lead is the text before the first option, tail the text after the
# last, and each option is {value, label}. The forms, tried in order, are
# lettered, numbered, then a slash list, so a reason that numbers its problems
# "(1) ... (2) ..." before lettered choices "(a) ... (b) ..." offers the
# lettered choices. The numbered forms are "(1) ... (2) ..." and "1) ... 2)
# ...", the lettered "(a) ... (b) ..." and
# "A) ... B) ..." (either case) and "A = ...; B = ..." (capitals only), and a
# slash list after "Options:", "Choices:" or "Decision:" ("Options: x / y /
# z."). A parenthesised mark may carry its own recommendation ("(a,
# recommended) ...", "(2; rec) ..."), or be followed by one ("(a) recommended:
# ..."), and an "A = " mark may follow one
# ("rec A = ...", "recommended B = ..."): that option's value is then the
# parse's `recommend`. Lowercase "b = " marks after a sentence end may follow
# a parenthesised one ("(a, recommended) one. b = two. c = three."). An
# option of the forms above whose text opens with or holds a "[recommended]"
# or "(recommended)" tag ("(a) [recommended] one. (b) two."), also
# "preferred", any case, is the recommendation, and its label drops the tag.
# Last,
# "Option a: ... Option b: ..." marks (any case) may carry their own
# recommendation ("Option a is my recommendation: ...", also "is the
# recommended option" or "is the preferred one"), or a parenthesised one
# before the colon ("Option a (recommended): ...", also "(preferred)" or "(my
# recommendation)", any case). Then inline lowercase
# "a=one, b=two, c=three?" marks: "a=" opens a word and each later mark
# follows ", ". Then lowercase marks that follow their options and close the
# question ("... yourself (a, recommended) or have it posted (b)?"): the first
# option opens at its clause start (after the sentence start or the last ",",
# ";" or ":" before its mark), each later one after the previous mark, and a
# "?" must follow the last mark. Markers must run 1, 2, 3 or a, b, c
# from the first, at least two; the last option ends at its sentence end; a
# reason with no such list parses to null. Values are option-<n> or
# option-<letter>. A label is the full option text, never shortened, with URLs
# and a trailing "or"/"and" removed, then put in captain terms: a leading
# "firstmate posts it" becomes "Post it for me" and a leading "I post it" or
# "I will post it" becomes "The worker posts it" or "The worker will post it".
# A label that opens with a lowercase word (hyphens allowed, as in "dry-run")
# followed by more words starts with a capital letter; a single word such as a
# tool name keeps its case.
#
# option_parse_by($kind): option_parse limited to one kind - "number",
# "letter" or "list" - so a reason holding a numbered list and a lettered one
# yields either. The kind "inline-letter" reads only bare lowercase "a) ...
# b) ..." marks, the first after a space, colon, semicolon or comma.
#
# inline_letter_options: a question that carries its options inline as bare
# "a) ... b) ... c) ...?" marks, at least two running a, b, c in order after a
# question lead, split into {question, options, recommend} - the question is
# the lead up to the options, ending in "?" unless it already ends a sentence,
# then any text after the last option; each option is {value, label} with the
# bare letter as its value ("a"), as a hold's own option lines use. A text
# with no such run, or with nothing before it, gives null.
#
# option_refs: the option marks a reason refers to by name, whether or not it
# lists them - a slash run "A/B/C" (numbers only from three, "1/2/3"), "A, B
# or C", or "option 2" / "options A-C" / "options 1 and 3". Letter and number
# runs must start at A or 1 and count up; "A/B test" is not a reference.
#
# recover_options($now; $before): on a card, adds each option its current
# texts ($now) refer to but its choices lack, taken from the first listing of
# that kind in $now, else in its earlier texts ($before, newest first). A
# taken-over label starts with its mark ("A) ..."), and one from an earlier
# text carries a hint saying so. When no text lists them, the card gains
# `malformed`, a sentence naming the options it refers to but does not list,
# and no button stands in for them.
#
# default_options($row): the choices a question card offers when no copy overlay
# authors its own, read from the cleaned reason and tried in order -
#   1. a review-ready row offers reviewed and later;
#   2. a reason that lists its own options (option_parse) offers exactly those;
#   3. an asking sentence that offers "A or B" becomes those two alternatives,
#      whatever word leads it ("Should pdm ship a module, or only document it?");
#   4. an asking sentence led by an auxiliary verb (should, do, can, is, ...)
#      with no alternatives becomes yes and no;
#   5. any other question offers no choices, so the card takes a free-text
#      answer rather than choices that do not fit it;
#   6. a reason with no question mark and no option list that asks the
#      captain to do the thing in person (is_action: a sentence that opens with
#      dismiss, merge, run, re-run, log in, sign in or re-authenticate,
#      optionally after "please" or "captain, ...") offers done and not done,
#      the not-done choice asking for the reason in the answer box;
#   7. any other reason with no question mark and no option list is a
#      yes-or-no go-ahead and becomes approve and decline.
# The done and not-done values are the captain's report, recorded as the
# answer text; neither sets a close mode, so neither reads as a release.
# The asking sentence is asking_sentence.
# The board's `build` appends the standard reconcile choice after these, and a
# payload never authors it.
# shellcheck disable=SC2016  # jq program text, not shell expansion
FM_BEARINGS_QUESTION_JQ_DEFS='
  def quote_span:
    # A single-quoted span opens after a non-letter and closes before one, and
    # takes in only apostrophes between letters (don\u0027t), so an apostrophe
    # (captain\u0027s, the PRs\u0027) never opens or closes one.
    "\"[^\"\n]*\"|\u201c[^\u201d\n]*\u201d|`[^`\n]*`"
    + "|(?<![[:alnum:]])\u0027(?=[^[:space:]\u0027])(?:[^\u0027\n]|(?<=[[:alnum:]])\u0027(?=[[:alnum:]]))*(?<![[:space:]])\u0027(?![[:alnum:]])";
  def sentences:
    # A quoted string or a backtick code span is one piece: a ".", "?" or "!"
    # inside it never ends the sentence (-var="a. b", `x. y`, \u0027Ship? Yes\u0027).
    # A "!" ends one only before a capital or the end ("prefix ! to do?").
    quote_span as $span
    | [ scan("(?:" + $span + "|[^[:space:]])(?:" + $span + "|.)*?(?:(?:[?]|(?<!\\b[eE]\\.g)(?<!\\b[iI]\\.e)(?<!\\b[eE]tc)(?<!\\b[vV]s)\\.)(?=[[:space:]]|$)|!(?=[[:space:]]+[A-Z]|[[:space:]]*$)|$)") ];
  def unbalanced_quote:
    [ gsub(quote_span; "")
      | match("[\"\u201c\u201d`]|(?<![[:alnum:]])\u0027(?=[[:alpha:]])(?!(?i:tis|twas|em|til|cause|n|round)(?![[:alnum:]]))"; "g").string ][0];
  def asking_sentence:
    ([ sentences[] | select(test("[?]$")) ][0] | if . == null then null else .[:-1] end)
    // ((split("?")[0] // "") | sentences | (last // ""));
  def clean_reason:
    tostring
    | gsub("(?<![^[:space:]])corr=[0-9a-f]+(?:[[:space:]]+|$)"; "")
    | sub("^[[:space:]]+"; "")
    | sub("^captain hold [^:]+: "; "")
    # A note to firstmate written straight after a link or path, with no
    # sentence end between ("... /887 Firstmate: please ..."), is dropped too.
    | ([ sentences[] | select(test("^Firstmate[:,]")) ]
       + [ sentences[] | select(test("^Firstmate[:,]") | not)
           | match("(?:https?://|/)[^[:space:]]+[[:space:]]+(?<f>Firstmate[:,].*)$") | .captures[0].string ]) as $to_firstmate
    | if ($to_firstmate | length) == 0 or ($to_firstmate | length) == (sentences | length) then .
      else reduce $to_firstmate[] as $x (.; split($x) | join("\u0001"))
           | gsub("[ \t]*\u0001[ \t]*"; " ") | sub("^[[:space:]]+"; "") | sub("[[:space:]]+$"; "") end;
  def choice_label:
    gsub("( (at|on|in|see|via))? ?https?://[^[:space:]]*[^[:space:].,;:!?]"; "")
    | gsub("[[:space:]]+"; " ")
    | sub("^ "; "") | sub("[[:space:]?.;,:]+$"; "")
    | sub("[.;,]?[[:space:]]+(or|and)$"; ""; "i") | sub("[[:space:]?.;,:]+$"; "");
  def cap: (.[:1] | ascii_upcase) + .[1:];
  def phrase_cap: if test("^[a-z][a-z-]* ") then cap else . end;
  def captain_terms:
    def stem: if test("(ch|sh|ss|x|z|o)es$") then .[:-2] elif test("[^aeiou]ies$") then .[:-3] + "y" elif test("s$") then .[:-1] else . end;
    def past:
      (test("[^e]ed$") and (test("^(em|im)?bed$|^shred$|^wed$|^sled$") | not))
      or test("^(agreed|freed|guaranteed|ran|reran|did|redid|undid|made|went|took|saw|got|found|gave|told|thought|brought|bought|sent|built|left|kept|wrote|rewrote|began|came|knew|held|felt|meant|spent|lost|won|sat|stood|understood|chose|broke|spoke|drove|rode|rose|fell|forgot|threw|grew|drew|flew|said|paid|laid|heard|led|fed|met|slept|caught|taught|fought|sought|dealt|struck|stuck|hung|swung|shook|woke|wore|tore|bore|swore|hid|bit|lit|slid|split|set|put|read|cut|hit|let|quit|shut|spread|cast|cost|upset|reset)$");
    def third: if test("(ch|sh|ss|x|z|o)$") then . + "es" elif test("[^aeiou]y$") then .[:-1] + "ies" else . + "s" end;
    if test("^(the )?first ?mate [a-z]+s([^a-z]|$)"; "i") then
      capture("^(the )?first ?mate (?<v>[a-z]+s)(?<rest>([^a-z].*)?)$"; "i")
      | (.v | ascii_downcase | stem | cap) + .rest + " for me"
    elif test("^I(\u0027ll| will| can| could| would| should| may| might)? [a-z]") then
      capture("^I(?<aux>(\u0027ll| will| can| could| would| should| may| might)?) (?<v>[a-z]+)(?<rest>.*)$")
      # A past-tense verb stays as it is: "I ran" is "The worker ran", not "rans".
      | if .aux == "" and (.v | past) then "The worker " + .v + .rest
        elif .aux == "" then "The worker " + (.v | third) + .rest
        else "The worker " + (.aux | sub("^\u0027ll$"; " will") | ltrimstr(" ")) + " " + .v + .rest end
    else . end;
  def option_parse_by($kind):
    . as $q
    # The last option ends at a " \u2014 " (em dash) that a link follows, as in
    # "b) post it as a draft \u2014 MR 125: https://...", then at its sentence end
    # (before a capital, a link or a path), else before a bare link no "at",
    # "on", "in", "see" or "via" leads.
    | def cut_last:
        ([match("[[:space:]]+\u2014[[:space:]].*https?://").offset][0]) as $d
        | (if $d == null then . else .[:$d] end)
        | ([match("[.!?](?=[[:space:]]+(?:[A-Z]|https?://|/))").offset][0]) as $o
        | if $o != null then .[:($o + 1)]
          else ([match("(?<w>[^[:space:]]*)(?<s>[[:space:]]+)https?://"; "g")
              | select(.captures[0].string | test("^(?:at|on|in|see|via)$"; "i") | not)
              | .offset + (.captures[0].string | length)][0]) as $u
            | if $u == null then . else .[:$u] end end;
      def run($ms):
        reduce $ms[] as $m ([];
          if (length == 0 and $m.n == 1) or (length > 0 and $m.n == (.[-1].n + 1)) then . + [$m] else . end);
      def marks($re; $kind):
        [ $q | match($re; "g")
          | (.captures | map({(.name): .string}) | add) as $c
          | {offset, length, k: $c.k, rec: ($c.r != null or $c.q != null)}
          | . + {n: (if $kind == "number" then (.k | tonumber) else (.k | ascii_downcase | explode[0] - 96) end),
                 value: ("option-" + (if $kind == "number" then .k else (.k | ascii_downcase) end))} ];
      def from_marks($ms):
        run($ms) as $r
        | if ($r | length) < 2 then null
          else
            [ range(0; $r | length) as $i
              | $r[$i] as $m
              | ($m.offset + $m.length) as $s
              | if $i + 1 < ($r | length) then {value: $m.value, text: $q[$s:$r[$i + 1].offset], end: $r[$i + 1].offset}
                else ($q[$s:] | cut_last) as $t | {value: $m.value, text: $t, end: ($s + ($t | length))} end
              # "a) post 1, 2, 3 (recommended) b) ..." marks option a as well, and
              # so does a "[recommended]" or "(recommended)" tag opening or inside it.
              | "[[:space:]]*\\((?:recommended|preferred)\\)[[:space:].;,]*$" as $after
              | "^[[:space:]]*[\\[(](?:recommended|preferred)[\\])][[:space:]:;,-]*" as $lead_tag
              | "[[:space:]]*[\\[(](?:recommended|preferred)[\\])]" as $tag
              | . + {rec: ($m.rec or (.text | test($after; "i")) or (.text | test($tag; "i"))),
                     text: (.text | sub($after; ""; "i") | sub($lead_tag; ""; "i") | gsub($tag; ""; "i"))} ] as $o
            | {lead: $q[:$r[0].offset], tail: $q[($o[-1].end):],
               options: [ $o[] | {value, label: (.text | choice_label | captain_terms | phrase_cap)} ]}
            + ([ $o[] | select(.rec) | .value ][0] | if . == null then {} else {recommend: .} end)
            | if all(.options[]; .label | length > 0) then . else null end
          end;
      # Marks that follow their options: the first option opens its clause (after
      # the sentence start or the last ",", ";" or ":" before its mark), each
      # later one opens after the previous mark and a leading "," or "or", and
      # a "?" must close the run, so a mark that only refers back is no option.
      def from_trailing($ms):
        run($ms) as $r
        | if ($r | length) < 2 then null
          else ($r[-1].offset + $r[-1].length) as $e
            | $q[:$r[0].offset] as $pre
            | ([ $pre | match("[.!?][[:space:]]+"; "g") | .offset + .length ] | max // 0) as $ss
            | (([ $pre[$ss:] | match("[,;:][[:space:]]+"; "g") | .offset + .length ] | max // 0) + $ss) as $cs
            | if ($q[$e:] | test("^[[:space:]]*[?]") | not) then null
              else
                [ range(0; $r | length) as $i
                  | {value: $r[$i].value, rec: $r[$i].rec,
                     text: (if $i == 0 then $q[$cs:$r[0].offset]
                            else $q[($r[$i - 1].offset + $r[$i - 1].length):$r[$i].offset] end)} ] as $o
                | {lead: $q[:$cs], tail: ($q[$e:] | sub("^[[:space:]]*[?]"; "")),
                   options: [ $o[] | {value, label: (.text
                     | sub("^[[:space:],;]*(?:(?:or|and|then|either)[[:space:]]+)?"; "")
                     | sub("^(?i:(?:will|would|shall|should|can|could|do) (?:you|I|we) (?:want (?:me|us) to |like (?:me|us) to )?)"; "")
                     | choice_label | captain_terms | phrase_cap)} ]}
                + ([ $o[] | select(.rec) | .value ][0] | if . == null then {} else {recommend: .} end)
                | if all(.options[]; .label | length > 0) then . else null end
              end
          end;
      def from_list:
        ([ $q | match("(?<![[:alnum:]])(?:[Oo]ptions|[Cc]hoices|[Dd]ecision)[[:space:]]*:[[:space:]]*"; "g") ][0]) as $m
        | if $m == null then null
          else $q[($m.offset + $m.length):] as $after
            | (([ $after | match("[.!?](?=[[:space:]]|$)").offset ][0]) // ($after | length)) as $e
            | [ $after[:$e] | split(" / ")[] | choice_label | captain_terms | phrase_cap ] as $items
            | if ($items | length) >= 2 and all($items[]; length > 0) then
                {lead: $q[:$m.offset], tail: $after[($e + 1):],
                 options: [ range(0; $items | length) as $i | {value: ("option-" + (($i + 1) | tostring)), label: $items[$i]} ]}
              else null end
          end;
      "(?<r>(?:,|;|:|[[:space:]]+-)[[:space:]]*(?:recommended|recommendation|rec|preferred)(?![[:alnum:]])[^()]{0,30})?" as $rec
      # "(a) recommended: ..." marks its option as "(a, recommended)" does.
      | "(?:[[:space:]]+(?<q>[Rr]ecommended|[Pp]referred)[[:space:]]*:)?" as $rec_after
      | if $kind == "number" then
        from_marks(marks("\\((?<k>[0-9]{1,2})" + $rec + "\\)" + $rec_after; "number"))
        // from_marks(marks("(?<![^[:space:]:;,])(?<k>[0-9]{1,2})\\)"; "number"))
      elif $kind == "letter" then
        from_marks(marks("(?<![[:alnum:]])\\((?<k>[A-Za-z])" + $rec + "\\)" + $rec_after; "letter"))
        // from_marks(marks("(?<![^[:space:]:;,])(?<k>[A-Za-z])\\)"; "letter"))
        // from_marks(marks("(?:(?<![[:alnum:]])(?<r>recommended|rec|preferred)[[:space:]]+)?(?<![^[:space:]:;,(])(?<k>[A-Z])[[:space:]]?=[[:space:]]"; "letter"))
        # "(a, recommended) one. b = two. c = three.": a parenthesised mark, then
        # lowercase "b = " marks each after a sentence end.
        // from_marks(marks("(?<![[:alnum:]])\\((?<k>[a-z])" + $rec + "\\)" + $rec_after; "letter")
                      + marks("(?:^|(?<=[.!?;:] ))(?<k>[a-z]) =(?= )"; "letter") | sort_by(.offset))
        # "Option a is my recommendation: one. Option b: two.": each mark is a
        # word "option", its letter and a colon, any case; "Option a
        # (recommended): one." marks its option the same way.
        // from_marks(marks("(?<![[:alnum:]])[Oo][Pp][Tt][Ii][Oo][Nn] (?<k>[A-Za-z])(?<r> (?i:is (?:my|the) (?:recommendation|recommended (?:one|option)|preferred (?:one|option))))?(?:[[:space:]]+\\((?<q>(?i:recommended|preferred|my recommendation))\\))?[[:space:]]*:(?=[[:space:]])"; "letter"))
        # "a=one, b=two, c=three?": "a=" opens a word and each later mark follows
        # ", ", so key=, at=, a URL query (?a=1&b=2) and "a=1 b=2" are no marks.
        // from_marks(marks("(?:(?<![^[:space:]])(?=a=)|(?<=, ))(?<k>[a-z])=(?=[^[:space:]=])"; "letter"))
        # "... yourself (a, recommended) or have this lane post it (b)?": each
        # option ends at its mark.
        // from_trailing(marks("(?<![[:alnum:]])\\((?<k>[a-z])" + $rec + "\\)(?=[[:space:]]*(?:[,;]|or[[:space:]]|[?]))"; "letter"))
      elif $kind == "inline-letter" then
        from_marks(marks("(?<![^[:space:]:;,])(?<k>[a-z])\\)(?=[[:space:]])"; "letter"))
      else from_list end;
  def option_parse: option_parse_by("letter") // option_parse_by("number") // option_parse_by("list");
  def inline_letter_options:
    option_parse_by("inline-letter") as $p
    | if $p == null then null
      else ($p.lead | sub("[[:space:]:;,-]+$"; "")) as $lead
      | if ($lead | length) == 0 then null
        else {question: ([($lead | if test("[.?!]$") then . else . + "?" end),
                          ($p.tail | sub("^[[:space:]]+"; ""))] | map(select(length > 0)) | join(" ")),
              options: [$p.options[] | {value: (.value | ltrimstr("option-")), label}]}
             + (if $p.recommend == null then {} else {recommend: ($p.recommend | ltrimstr("option-"))} end) end end;
  def option_mark_value: "option-" + (if test("^[0-9]") then . else ascii_downcase end);
  def option_refs:
    . as $q
    | def kind: if test("^[0-9]+$") then "number" else "letter" end;
      def n: if kind == "number" then tonumber else (explode[0] - 64) end;
      def run_ok: length >= 2 and (map(kind) | unique | length) == 1
        and ([range(1; length + 1)] == map(n));
      def spread:
        if length == 2 and (.[0] | kind) == (.[1] | kind) and (.[0] | n) < (.[1] | n) then
          (.[0] | kind) as $k | (.[0] | n) as $a | (.[1] | n) as $b
          | [ range($a; $b + 1) | if $k == "number" then tostring else ([. + 64] | implode) end ]
        else . end;
      [ ( $q | match("(?<![[:alnum:]/])(?:[A-Z]|[1-9])(?:/(?:[A-Z]|[0-9]{1,2}))+(?![[:alnum:]/])(?![[:space:]]?test)"; "g")
          | .string | split("/") | select(run_ok and ((.[0] | kind) == "letter" or length >= 3)) | .[] ),
        ( $q | match("(?<![[:alnum:]])[A-Z](?:,[[:space:]]?[A-Z])*,? or [A-Z](?![[:alnum:]])"; "g")
          | [ .string | scan("[A-Z]") ] | select(run_ok) | .[] ),
        ( $q | match("(?<![[:alnum:]])[Oo]ptions? ((?:[A-Z]|[0-9]{1,2})(?:(?:,[[:space:]]?|,? and |,? or |[[:space:]]?-[[:space:]]?| to |/)(?:[A-Z]|[0-9]{1,2}))*)(?![[:alnum:]])"; "g")
          | .captures[0].string as $s
          | [ $s | scan("[A-Z]|[0-9]{1,2}") ]
          | if ($s | test("-| to ")) then spread else . end | .[] ) ]
      | unique_by([kind, n]);
  def mark_list:
    if length == 1 then "option " + .[0]
    else "options " + (.[:-1] | join(", ")) + " and " + .[-1] end;
  # A card whose text refers to options it does not carry ("A/B/C", "A, B or
  # C", "option 2") takes each missing one from another listing of that kind:
  # first the card'"'"'s own current texts, then its earlier texts newest first, the
  # first that lists every missing one. An option taken over is labelled with
  # its mark, and one taken from an earlier text says so in its hint. When no
  # text lists them, the card keeps its choices and gains `malformed`, a
  # sentence naming the options it refers to but does not list.
  def recover_options($now; $before):
    ([ $now[] | option_refs[] ] | unique_by([(if test("^[0-9]") then 0 else 1 end), (if test("^[0-9]") then tonumber else (explode[0]) end)])) as $refs
    | [ .options[].value ] as $have
    | [ $refs[] | select((option_mark_value | IN($have[])) | not) ] as $missing
    | if ($missing | length) == 0 then .
      else
        reduce ("number", "letter") as $k (.;
          [ $missing[] | select(test("^[0-9]") == ($k == "number")) ] as $m
          | [ $m[] | option_mark_value ] as $mv
          | if ($m | length) == 0 then .
            else
              def covers: select(. != null and ([.options[].value] as $vs | all($mv[]; IN($vs[]))));
              ([ $now[] | option_parse_by($k) | covers ][0]) as $here
              | (if $here == null then ([ $before[] | option_parse_by($k) | covers ][0]) else null end) as $there
              | ($here // $there) as $src
              | if $src == null then .unlisted = ((.unlisted // []) + $m)
                else .options += [ $src.options[] | select(.value | IN($mv[]))
                                   | .label = ((.value | ltrimstr("option-") | ascii_upcase) + ") " + .label)
                                   | if $here == null then . + {hint: "from an earlier message on this question"} else . end ]
                end
            end)
        | if has("unlisted") then
            (.unlisted | mark_list) as $l
            | del(.unlisted) + {malformed: ("This question refers to " + $l + ", which it does not list; answer in your own words.")}
          else . end
      end;
  def asks: test("\\?") or (option_parse != null);
  def is_wait($d):
    (($d.reason_full // $d.reason // "") | clean_reason) as $r
    | if ($d.verb // "") == "review-ready" then false
      elif ($r | test("^[[:space:]]*((parked|deferred|paused|put on hold|on hold)[^.?!]*[^a-z]captain([^a-z]|$)|(the )?captain (has )?(parked|deferred|paused)[^a-z])"; "i")) then true
      elif ($r | test("not (a )?(captain[- ]?decision|decision for the captain|captain call)"; "i")) then true
      elif ($r | asks) then false
      elif (($d.hold_until // $d.until // "") | tostring | length) > 0
           and (($d.hold_until // $d.until) != "-") then true
      elif ($d.hold_bucket // "") == "blocked" then true
      elif ($d.source // "") == "status" and ($d.verb // "") == "blocked"
           and (($d.decision_key // "default") == "default")
           and ($r | test("(^|[^a-z])(depends? on|depending on|dependent on|waits? (on|for)|waiting (on|for)|blocked (on|by)|(parked|paused|held) until)([^a-z]|$)"; "i")) then true
      elif ($r | test("^[[:space:]]*(not before|no earlier than|on or after|revisit|check back|time[- ]gated?|after)([^a-z][^.?!]{0,40})?[0-9]{4}-[0-9]{2}-[0-9]{2}"; "i")) then true
      else ($r | test("^[[:space:]]*(parked|paused|frozen|freeze|on hold|held until|hold until|resume|resuming|waiting (for|on|until)|waits? (for|until|on)|until|re-?runs?)([^a-z]|$)"; "i")) end;
  def is_review($d):
    (($d.reason_full // $d.reason // "") | clean_reason) as $r
    | ($d.verb // "") == "review-ready"
      or ($d.source // "") == "review-page"
      or ($r | test("(^|[^a-z])(review page|re-?review (the |this |that )?(mr|pr|merge request|pull request))([^a-z]|$)"; "i"));
  def is_announcement($d):
    (($d.reason_full // $d.reason // "") | clean_reason) as $r
    | ($d.source // "") == "status"
      and ($r | asks | not)
      and ($r | test("(^|[^a-z])(choose|pick|decide|which)([^a-z]|$)"; "i") | not)
      and ($r | test("(^|[^a-z])(review|understand|lavish|report|pr|mr|pull request|merge request)( (page|board))?(( is| now| are))*[[:space:]]*(live|ready|up|posted)([^a-z]|$)"; "i"));
  def action_led($verbs):
    test("(^|[.!;:][[:space:]]+)(please[[:space:]]+)?((the[[:space:]]+)?captain[,:]?[[:space:]]+(to[[:space:]]+|must[[:space:]]+|needs?[[:space:]]+to[[:space:]]+|please[[:space:]]+)?)?(" + $verbs + ")([^a-z-]|$)"; "i");
  def is_action:
    action_led("dismiss|merge|run|re-?run|log[[:space:]]?in(to)?|sign[[:space:]]?in(to)?|re-?auth(enticate)?|re-?login");
  def says_merge:
    gsub("(?<d>(^|[^a-z])(the|a|an|this|that|these|those|its|their|our|your|each|any|no|every|which|what)[[:space:]]+)merge(?<n>[[:space:]]+(?!(now|today|first|then|too|yet|or|and|it|them|before|after|once|when|if|as|so|but|still|again|anyway|later)([^a-z]|$))[a-z])"; "\(.d)-\(.n)"; "i")
    | test("(^|[^a-z])merge([^a-z-]|$)"; "i");
  def is_merge_ask($d):
    (($d.reason_full // $d.reason // $d.question // "") | clean_reason) as $q
    | ($q | asking_sentence) as $sentence
    | is_review($d)
      or (($q | test("\\?")) and ($sentence | says_merge))
      or (($q | test("\\?")) and ($sentence
            | test("(^|[^a-z])approve([^a-z]|$).*((^|[^a-z])(pr|mr|pull request|merge request)([^a-z]|$)|/pulls?/[0-9]|/merge_requests/[0-9])"; "i")))
      or (($q | test("\\?") | not) and ($q | action_led("merge")))
      or any((($d.choices.options // []) + ((($q | option_parse) // {}).options // []))[];
             (.label // "") | tostring | test("^[[:space:]]*merge([^a-z-]|$)"; "i"));
  def default_options($d):
    (($d.reason_full // $d.reason // $d.question // "") | clean_reason) as $q
    | ($q | option_parse) as $parsed
    | ($q | asking_sentence | split(": ") | (last // "")
       | sub("^[[:space:]]+"; "")) as $sentence
    | ($sentence | (split(" ")[0] // "") | ascii_downcase | gsub("[^a-z]"; "")) as $first
    | [ $sentence | split(" or ")[] ] as $alts
    | if ($d.verb // "") == "review-ready" then
        [{value: "reviewed", label: "Reviewed, carry on"}, {value: "later", label: "Not yet, keep it on the board"}]
      elif $parsed != null then
        $parsed.options
      elif ($q | test("\\?")) and ($alts | length) == 2 and ($sentence | length) <= 160
           and all($alts[]; choice_label | length > 0) then
        [ range(0; 2) as $i
          | {value: ("option-" + (($i + 1) | tostring)),
             label: ($alts[$i] | choice_label | captain_terms | cap)} ]
      elif ($first | IN("should","shall","do","does","did","can","could","is","are","was","were","will","would","may","might","must","has","have","had","ok","okay","want","need"))
           and ($q | test("\\?")) and ($alts | length) == 1 then
        [{value: "yes", label: "Yes"}, {value: "no", label: "No"}]
      elif ($q | test("\\?")) then
        []
      elif ($q | is_action) then
        [{value: "done", label: "Done"},
         {value: "not-done", label: "Not done (say why)", hint: "Say why in the answer box"}]
      else
        [{value: "approve", label: "Approve / go ahead"}, {value: "decline", label: "Decline"}]
      end;
'
