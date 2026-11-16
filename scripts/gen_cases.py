# Generates test/generated_cases.exs: expected results computed with Python's
# backtracking `re` (which has the same leftmost-first semantics as RE2 for
# the syntax subset used here).
import re, json, sys

CASES = [
 # literals, alternation, repetition
 ("abc", ["abc", "xabcx", "ab", "", "aabcabc"]),
 ("a|b|c", ["c", "xyz", "zzb"]),
 ("ab|cd|ef", ["xxefcd", "abcd", "ce"]),
 ("a*", ["", "aaa", "baaa"]),
 ("a+", ["", "aaa", "baaa"]),
 ("a?", ["", "a", "ba"]),
 ("a(bb)+a", ["abba", "abbbba", "abbba", "aa", "xxabbbbayy"]),
 ("(a|ab)(c|bcd)(d*)", ["abcd", "acd", "xabcdd"]),
 ("(a+)(a*)", ["aaaa", "a"]),
 ("(a*)(a+)", ["aaaa", "a"]),
 ("(a+?)(a*)", ["aaaa"]),
 ("(a*?)(a+?)", ["aaaa"]),
 ("a.c", ["abc", "a\nc", "aéc", "ac"]),
 ("x*", ["", "xx", "axx"]),
 ("(x)?y", ["y", "xy", "xxy"]),
 ("(a)|(b)", ["a", "b", "cb"]),
 ("(a)|b", ["b"]),
 ("(?:(a)|(b)|(c))+", ["abc", "cba", "bbx"]),
 ("(a|b)*c", ["ababc", "c", "abab"]),
 ("(ab|a)(bc|c)?", ["abc", "ab", "ac"]),
 ("(foo|foobar)(bar)?", ["foobar", "foobarbar"]),
 ("a*?b", ["aaab", "b"]),
 ("<.+>", ["<a><b>"]),
 ("<.+?>", ["<a><b>"]),
 ("<.*?>", ["<><b>"]),
 ("a??b", ["ab", "b"]),
 ("(a??)(a?)", ["a", "aa"]),
 ("", ["", "abc"]),
 ("()", ["x"]),
 ("(|a)b", ["ab", "b"]),
 # counted repetition
 ("a{3}", ["aa", "aaa", "aaaa"]),
 ("a{2,}", ["a", "aa", "aaaaa"]),
 ("a{2,3}", ["a", "aa", "aaaa"]),
 ("a{2,3}?", ["aaaa"]),
 ("(ab){2}c", ["ababc", "abc", "abababc"]),
 ("x{0}y", ["xy", "y"]),
 ("(a{1,2}){2}", ["aaa", "aaaa", "a"]),
 ("a{0,2}b", ["aaab", "b"]),
 ("(\\d{1,3})\\.(\\d{1,3})", ["ip 192.168.1.1", "1234.5", "x.1"]),
 ("a{x", ["a{x", "ax"]),
 # classes
 ("[abc]+", ["xxbcaq", "q"]),
 ("[^abc]+", ["abcxyzabc", "abc"]),
 ("[a-c0-2]+", ["zzb1c2d", "d"]),
 ("[]a]+", ["x]a]y"]),
 ("[^]a]+", ["]axy]"]),
 ("[a-]+", ["x-a-y"]),
 ("[-a]+", ["x-a-y"]),
 ("[\\]\\\\]+", ["a]\\b"]),
 ("[\\d\\s]+", ["ab 12\t3 c"]),
 ("[^\\d\\s]+", [" 12ab 3"]),
 ("\\d+", ["abc123def", "abc"]),
 ("\\D+", ["123abc456"]),
 ("\\w+", ["  foo_bar9  ", "--"]),
 ("\\W+", ["foo, bar"]),
 ("\\s+", ["a \t\nb"]),
 ("\\S+", ["  ab  "]),
 ("[\\x41-\\x43]+", ["xxABCDx"]),
 ("\\x41\\x42", ["zAB"]),
 ("a\\.b\\*c", ["a.b*c", "axb*c"]),
 ("\\t\\n\\r\\f\\v\\a", ["\t\n\r\f\v\a"]),
 ("[α-ω]+", ["abc αβγ def", "abc"]),
 ("é+", ["caféé!", "cafe"]),
 ("[^a]", ["aé", "a"]),
 (".", ["€", "\U0001F600x"]),
 ("(.)(.)", ["é€"]),
 # anchors and boundaries
 ("^abc", ["abc", "xabc", "abcabc"]),
 ("abc$", ["abc", "abcx", "xabc"]),
 ("^abc$", ["abc", "abcc", ""]),
 ("^$", ["", "a"]),
 ("^", ["abc", ""]),
 ("$", ["abc", ""]),
 ("\\Aabc", ["abc", "xabc"]),
 ("^a|b", ["xb", "xa"]),
 ("a|^b", ["xb", "ba"]),
 ("(^a|b)+", ["abb", "ba"]),
 ("(?m)^abc$", ["x\nabc\ny", "x\nabcd\ny", "abc\n", "\nabc"]),
 ("(?m)^", ["a\nb"]),
 ("(?m)$", ["a\nb", "\n"]),
 ("(?m)^b", ["a\nb", "ab"]),
 ("(?m)a$", ["a\nb", "ab\na"]),
 ("(?m)^$", ["a\n\nb", "ab"]),
 ("(?m)$\\n^", ["a\nb"]),
 ("(?m)(^\\w+$\\n?)+", ["ab\ncd\n ef"]),
 ("\\bfoo\\b", ["foo", "a foo b", "afoo", "foob", "foo.bar"]),
 ("\\Bfoo", ["foo", "afoo", " foo xfoo"]),
 ("foo\\B", ["foo", "foob"]),
 ("\\b", ["", "a", " a", "  "]),
 ("\\B", ["a", "ab", " "]),
 ("\\b\\w+\\b", ["  hello world "]),
 ("x\\b|y", ["xa y", "xay"]),
 ("\\ba+\\b|\\bb+", ["aab ab bb"]),
 ("a\\b\\B", ["a", "a b"]),
 ("(\\b|x)a", ["xa", "a", "ya"]),
 ("a$b", ["ab", "a\nb"]),
 ("a^b", ["ab"]),
 # flags
 ("(?i)abc", ["ABC", "aBc", "xAbCx", "abd"]),
 ("(?i)[a-c]+", ["xxAbCaD"]),
 ("(?i)[^a-c]+", ["AbCxyZ"]),
 ("(?i:a)b", ["Ab", "AB", "ab"]),
 ("(?i)é", ["É", "é", "e"]),
 ("(?i)Été", ["éTÉ"]),
 ("(?i)[α-ω]+", ["ΑβΓx"]),
 ("(?s)a.c", ["a\nc"]),
 ("(?s).+", ["a\nb"]),
 ("(?is)A.C", ["a\nc"]),
 ("(?i)a(?-i:b)c", ["AbC", "ABC"]),
 # named groups and nesting
 ("(?P<year>\\d{4})-(?P<month>\\d{2})", ["on 2026-11-16", "26-11"]),
 ("((a)(b(c)))(d)?", ["abc", "abcd"]),
 ("(a(b)?)+", ["aba", "abab", "a"]),
 ("(a)(b)?(c)?", ["ac", "a", "abc"]),
 ("(?:a(b)|c(d))+", ["abcd", "cdab"]),
 ("((a)|(b))*", ["ab", "ba", ""]),
 ("(a|(b))+", ["ba", "ab"]),
 ("(\\w+)@(\\w+)\\.(com|org)", ["mail bob@example.org now", "bob@example.net"]),
 ("(\\w+)\\s*=\\s*(\\d+|\"[^\"]*\")", ["x = 42;", "name=\"a b\"", "x = ;"]),
 ("^(\\w+)\\s(\\w+)$", ["john smith", "john  smith", "john smith jr"]),
 ("(a*)b(c*)", ["aabcc", "b", "xbx"]),
 ("(a*)+", ["b"]),
 ("(a|b)*?c", ["abc"]),
 ("(?:(a*)b)+", ["aabb", "bab"]),
 # no-match and scanning behaviour
 ("abcd", ["abcabcabcabd", "abcabcabcabcd"]),
 ("a[bc]d|x.z", ["aed xyz", "acd"]),
 ("needle", ["hay hay hay needle hay", "hay hay hay"]),
 ("(a|aa)+$", ["aaaaaaaaaaaaaaaaaaaaab", "aaaa"]),
 ("(x+x+)+y", ["xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", "xxxxy"]),
 ("(?:a?){25}a{25}", ["a" * 25, "a" * 24]),
 ("[ab]*a[ab]{6}", ["abababababab", "bbbbbbbb", "babbbbbb"]),
]

def b(s, i):
    return len(s[:i].encode("utf-8"))

def lit(s):
    # Elixir string literal: printable ASCII as is, everything else as \u{HEX}.
    out = []
    for ch in s:
        if ch in '"\\#':
            out.append("\\" + ch)
        elif 32 <= ord(ch) < 127:
            out.append(ch)
        else:
            out.append("\\u{%X}" % ord(ch))
    return '"' + "".join(out) + '"'

lines = ["# Generated by scripts/gen_cases.py -- do not edit.",
         "# {pattern, subject, :nomatch | [{byte_offset, byte_length}, ...]}",
         "["]
n = 0
for pat, subjects in CASES:
    rx = re.compile(pat, 0 if any(ord(c) > 127 for c in pat) else re.ASCII)
    for subj in subjects:
        m = rx.search(subj)
        if m is None:
            exp = ":nomatch"
        else:
            parts = []
            for g in range(rx.groups + 1):
                s, e = m.span(g)
                parts.append("{-1, 0}" if s < 0 else "{%d, %d}" % (b(subj, s), b(subj, e) - b(subj, s)))
            exp = "[" + ", ".join(parts) + "]"
        lines.append("  {%s, %s, %s}," % (lit(pat), lit(subj), exp))
        n += 1
lines[-1] = lines[-1].rstrip(",")
lines.append("]")
open(sys.argv[1], "w").write("\n".join(lines) + "\n")
print(n, "cases")
