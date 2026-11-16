# Thompson

Regular expressions for Elixir that run in time linear in the length of the
input. Matching is done with automata, as described in Russ Cox's
[Regular Expression Matching Can Be Simple And Fast](https://swtch.com/~rsc/regexp/regexp1.html);
there is no backtracking, so patterns such as `(x+x+)+y` cannot blow up.

Pure Elixir, no dependencies, no NIFs. The API is the one of the Erlang
[`re2`](https://hex.pm/packages/re2) package.

```elixir
iex> Thompson.run("Bar-foo-Baz", "FoO", [:caseless])
{:match, ["foo"]}
iex> Thompson.replace("Baz-foo-Bar", "foo", "FoO", [])
"Baz-FoO-Bar"
iex> {:ok, re} = Thompson.compile("Foo.*Bar", [:caseless])
iex> Thompson.run("Foo-baz-bAr", re)
{:match, ["Foo-baz-bAr"]}
iex> Thompson.match("on 2026-11-16", "(?P<y>\\d+)-(\\d+)", [{:capture, [:y, 2], :index}])
{:match, [{3, 4}, {8, 2}]}
iex> Thompson.match(log_line, re, capture: :none)     # fastest: DFA only
:match
```

## API

| Function | Returns |
| --- | --- |
| `compile(regex, opts \\ [])` | `{:ok, re}` or `{:error, {code, message, argument}}` |
| `match(subject, regex, opts \\ [])`, `run/2,3` (alias) | `{:match, captured}`, `:match`, `:nomatch`, or the compile error |
| `replace(subject, regex, replacement, opts \\ [])` | binary, `:error` (no match), `{:error, :replace}` (bad replacement) or the compile error |

`subject`, `regex` and `replacement` are iodata; `regex` may also be a compiled regex.

* compile options: `:caseless`, `{:max_mem, bytes}` (default 8 MiB)
* match options: `:caseless` (uncompiled patterns only), `{:offset, bytes}`,
  `{:capture, spec}`, `{:capture, spec, :binary | :index}` with `spec` one of
  `:all`, `:all_but_first`, `:first`, `:none` or a list of group numbers / names
* replace options: `:global`; the replacement uses `\0`..`\9` and `\\`

Invalid options raise `ArgumentError` (Erlang's `badarg`). Groups that did not
participate are reported as `""` / `{-1, 0}`.

## Syntax

RE2 syntax, matched against UTF-8 code points:

* `.`  `[a-z]`  `[^a-z]`  `\d \D \s \S \w \W`  `[[:alpha:]]`  `[[:^alpha:]]`
* `x*  x+  x?  x{n}  x{n,}  x{n,m}` and their non-greedy forms `x*?` ...
* `(re)`  `(?:re)`  `(?P<name>re)`  `(?<name>re)`  `a|b`
* `^  $  \A  \z  \b  \B`
* flags `(?i)`, `(?m)`, `(?s)`, `(?U)`, negated with `-`, scoped with `(?i:re)`
* escapes `\a \f \t \n \r \v \123 \x7F \x{10FFFF}`, `\Q...\E`

As in RE2: `$` matches only at the end of the text unless `(?m)` is set, `\s`
does not include vertical tab, repetition counts are limited to 1000, and
backreferences and lookaround are rejected because they cannot be matched in
linear time.

Not supported: Unicode property classes (`\pL`, `\p{Greek}`) and `\C`.

## How it works

1. `Thompson.Parser` turns the pattern into an AST.
2. `Thompson.Compiler` lays the AST out as a Thompson NFA (the article's
   `State` graph, stored as a tuple of instructions). All of Unicode is
   partitioned into the few character classes the pattern can tell apart, so
   testing a character against an instruction is one `elem/2`.
3. Two engines run that program:
   * `Thompson.DFA` is the article's cached DFA. Each DFA state is a set of
     NFA states, built the first time the input reaches it. The per-character
     cost on the hot path is one tuple lookup and one map lookup. It answers
     yes/no only and is used for `capture: :none`. The cache lives in the
     process dictionary, keyed by compiled regex, and is discarded when it
     outgrows the `max_mem` budget.
   * `Thompson.Pike` is the article's parallel NFA simulation in which every
     thread also carries capture positions (Pike's VM, from Cox's follow-up
     article). It is used whenever submatches are requested and costs
     O(text x pattern). Only the capture slots that will be returned are tracked.

So to test many subjects against one pattern, compile once and use
`capture: :none`.

## Known differences from `re2`

* A compiled regex is a struct, not a NIF reference.
* `(?i)` uses one-to-one case mapping per code point (`É`/`é` fold; `ß`/`SS`
  and the Kelvin sign do not). Non-ASCII ranges wider than 4096 code points
  are folded for ASCII only.
* When a group that can match the empty string sits inside `*`, e.g.
  `(a*)*` against `"b"`, the group may be reported as unset where RE2
  reports an empty match.
* `max_mem` is an approximation, not a byte-exact limit.
* Captures are always located with the Pike VM; RE2 additionally uses DFAs to
  narrow down the match before running it.

## Tests

```
mix test
```

`test/generated_cases.exs` holds 266 pattern/subject pairs whose expected
results were computed by a backtracking engine (`scripts/gen_cases.py`); each
is checked against both engines.
