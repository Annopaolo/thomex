defmodule ThompsonTest do
  use ExUnit.Case, async: true

  # {pattern, subject, :nomatch | [{byte_offset, byte_length}, ...]}; expected
  # values were produced by a backtracking engine (see scripts/gen_cases.py).
  @cases "generated_cases.exs" |> Code.eval_file(__DIR__) |> elem(0)

  defp slices(subject, spans) do
    Enum.map(spans, fn
      {-1, 0} -> ""
      {start, len} -> binary_part(subject, start, len)
    end)
  end

  # Deterministic pseudo-random string over {a, b}.
  defp noise(n) do
    for i <- 1..n, into: "", do: if(rem(i * i * 7 + div(i, 3), 5) < 2, do: "a", else: "b")
  end

  defp check(pattern, subject, expected) do
    {:ok, re} = Thompson.compile(pattern)

    {index, binary, first, none} =
      case expected do
        :nomatch ->
          {:nomatch, :nomatch, :nomatch, :nomatch}

        spans ->
          texts = slices(subject, spans)
          {{:match, spans}, {:match, texts}, {:match, [hd(texts)]}, :match}
      end

    # Pike VM
    assert Thompson.match(subject, re, [{:capture, :all, :index}]) == index
    assert Thompson.match(subject, re) == binary
    assert Thompson.run(subject, pattern) == binary
    assert Thompson.match(subject, re, capture: :first) == first
    # lazy DFA: cold cache, warm cache, and without a cache
    assert Thompson.match(subject, re, capture: :none) == none
    assert Thompson.match(subject, re, capture: :none) == none
    assert Thompson.match(subject, pattern, capture: :none) == none
  end

  describe "generated cases" do
    for {{pattern, subject, expected}, i} <- Enum.with_index(@cases) do
      @pattern pattern
      @subject subject
      @expected expected
      test "##{i} #{inspect(pattern)} on #{inspect(subject)}" do
        check(@pattern, @subject, @expected)
      end
    end
  end

  describe "re2 README examples" do
    test "run with caseless" do
      assert Thompson.run("Bar-foo-Baz", "FoO", [:caseless]) == {:match, ["foo"]}
    end

    test "replace" do
      assert Thompson.replace("Baz-foo-Bar", "foo", "FoO", []) == "Baz-FoO-Bar"
    end

    test "compile then run" do
      assert {:ok, re} = Thompson.compile("Foo.*Bar", [:caseless])
      assert Thompson.run("Foo-baz-bAr", re) == {:match, ["Foo-baz-bAr"]}
    end
  end

  describe "compile errors" do
    for {pattern, code} <- [
          {"(ab", :missing_paren},
          {"(?i", :missing_paren},
          {"ab)", :unexpected_paren},
          {"[a", :missing_bracket},
          {"[a-", :missing_bracket},
          {"a**", :repeat_op},
          {"a+?*", :repeat_op},
          {"a{2}{3}", :repeat_op},
          {"*a", :repeat_argument},
          {"a|+", :repeat_argument},
          {"(?i)*", :repeat_argument},
          {"a{1001}", :repeat_size},
          {"a{3,2}", :repeat_size},
          {"\\", :trailing_backslash},
          {"\\q", :bad_escape},
          {"\\1", :bad_escape},
          {"\\x{110000}", :bad_escape},
          {"(?=a)", :bad_perl_op},
          {"(?<=a)b", :bad_perl_op},
          {"\\pL", :bad_char_range},
          {"[z-a]", :bad_char_range},
          {"[[:foo:]]", :bad_char_range},
          {"(?P<n>a)(?P<n>b)", :bad_named_capture},
          {"(?P<a-b>x)", :bad_named_capture},
          {<<?a, 0xFF>>, :bad_utf8},
          {"(a{1000}){1000}", :pattern_too_large}
        ] do
      @pattern pattern
      @code code
      test "#{inspect(pattern)} is rejected with #{code}" do
        assert {:error, {@code, message, argument}} = Thompson.compile(@pattern)
        assert is_list(message) and is_list(argument)
        # The same error is returned when the pattern is used directly.
        assert {:error, {@code, _, _}} = Thompson.match("abc", @pattern)
        assert {:error, {@code, _, _}} = Thompson.replace("abc", @pattern, "x")
      end
    end

    test "max_mem limits the program size" do
      assert {:ok, _} = Thompson.compile("a{100}")
      assert {:error, {:pattern_too_large, _, _}} = Thompson.compile("a{100}", max_mem: 1024)
    end

    test "invalid options raise" do
      assert_raise ArgumentError, fn -> Thompson.compile("a", [:bogus]) end
      assert_raise ArgumentError, fn -> Thompson.match("a", "a", [:bogus]) end
      assert_raise ArgumentError, fn -> Thompson.match("a", "a", capture: :bogus) end
      assert_raise ArgumentError, fn -> Thompson.match("a", "a", [{:capture, :all, :list}]) end
      assert_raise ArgumentError, fn -> Thompson.replace("a", "a", "b", [:bogus]) end
    end
  end

  describe "RE2 syntax" do
    test "$ matches only at the very end unless (?m) is set" do
      assert Thompson.match("a\n", "a$") == :nomatch
      assert Thompson.match("a\n", "a$", capture: :none) == :nomatch
      assert Thompson.match("a\n", "(?m)a$") == {:match, ["a"]}
      assert Thompson.match("ab", "b\\z") == {:match, ["b"]}
      assert Thompson.match("ab\n", "b\\z") == :nomatch
    end

    test "escapes" do
      assert Thompson.match("zAB", "\\x41\\x{42}") == {:match, ["AB"]}
      assert Thompson.match("zAB", "\\101\\102") == {:match, ["AB"]}
      assert Thompson.match("€", "\\x{20AC}") == {:match, ["€"]}
      assert Thompson.match(<<1, 0, 2>>, "\\0") == {:match, [<<0>>]}
      assert Thompson.match("\v", "\\s") == :nomatch
      assert Thompson.match("\v", "[[:space:]]") == {:match, ["\v"]}
    end

    test "a brace that does not form a repetition is literal" do
      assert Thompson.match("a{,2}", "a{,2}") == {:match, ["a{,2}"]}
      assert Thompson.match("x{}", "x{}") == {:match, ["x{}"]}
      assert Thompson.match("{1}", "{1}", capture: :none) == {:error, {:repeat_argument, ~c"missing argument to repetition operator: {1}", ~c"{1}"}}
    end

    test "POSIX classes" do
      assert Thompson.match("ab12 cd", "[[:alpha:]]+") == {:match, ["ab"]}
      assert Thompson.match("ab12 cd", "[[:^alpha:]]+") == {:match, ["12 "]}
      assert Thompson.match("ab12 cd", "[[:digit:][:space:]]+") == {:match, ["12 "]}
      assert Thompson.match("ab_12-", "[^[:word:]]") == {:match, ["-"]}
    end

    test "\\Q...\\E quotes literal text" do
      assert Thompson.match("a.b*c", "\\Qa.b*\\Ec") == {:match, ["a.b*c"]}
      assert Thompson.match("axb*c", "\\Qa.b*\\Ec") == :nomatch
      assert Thompson.match("a.bbb", "\\Qa.b\\E+") == {:match, ["a.bbb"]}
      assert Thompson.match("x(y", "\\Q(") == {:match, ["("]}
    end

    test "(?U) swaps greedy and non-greedy" do
      assert Thompson.match("aaa", "(?U)a+") == {:match, ["a"]}
      assert Thompson.match("aaa", "(?U)a+?") == {:match, ["aaa"]}
      assert Thompson.match("aaa", "(?U:a+)a") == {:match, ["aa"]}
    end

    test "flags apply up to the end of the enclosing group" do
      assert Thompson.match("C", "a(?i)b|c") == {:match, ["C"]}
      assert Thompson.match("A", "a(?i)b|c") == :nomatch
      assert Thompson.match("aBC", "a((?i)b)c") == :nomatch
      assert Thompson.match("aBc", "a((?i)b)c") == {:match, ["aBc", "B"]}
    end

    test "\\B matches in an empty subject" do
      assert Thompson.match("", "\\B") == {:match, [""]}
      assert Thompson.match("", "\\B", capture: :none) == :match
      assert Thompson.match("", "\\b") == :nomatch
    end

    test "a group in a loop reports its last non-empty iteration, as RE2 does" do
      assert Thompson.match("aa", "(a*)+", [{:capture, :all, :index}]) == {:match, [{0, 2}, {0, 2}]}
    end
  end

  describe "capture options" do
    @date "(?P<year>\\d{4})-(?<month>\\d{2})-(\\d{2})"
    @subject "on 2026-11-16"

    test "value specs" do
      {:ok, re} = Thompson.compile(@date)
      assert Thompson.match(@subject, re) == {:match, ["2026-11-16", "2026", "11", "16"]}
      assert Thompson.match(@subject, re, capture: :all) == {:match, ["2026-11-16", "2026", "11", "16"]}
      assert Thompson.match(@subject, re, capture: :all_but_first) == {:match, ["2026", "11", "16"]}
      assert Thompson.match(@subject, re, capture: :first) == {:match, ["2026-11-16"]}
      assert Thompson.match(@subject, re, capture: :none) == :match
      assert Thompson.match("nothing", re, capture: :none) == :nomatch
      assert Thompson.match("nothing", re, capture: :first) == :nomatch
    end

    test "value lists mix indexes and names" do
      spec = [:year, "month", ~c"year", 3, 0, 9, :nope]

      assert Thompson.match(@subject, @date, capture: spec) ==
               {:match, ["2026", "11", "2026", "16", "2026-11-16", "", ""]}

      assert Thompson.match(@subject, @date, [{:capture, [2, :year, 7], :index}]) ==
               {:match, [{8, 2}, {3, 4}, {-1, 0}]}

      assert Thompson.match(@subject, @date, capture: []) == {:match, []}
    end

    test "index type" do
      assert Thompson.match(@subject, @date, [{:capture, :all, :index}]) ==
               {:match, [{3, 10}, {3, 4}, {8, 2}, {11, 2}]}

      assert Thompson.match(@subject, @date, [{:capture, :first, :index}]) == {:match, [{3, 10}]}
      assert Thompson.match(@subject, @date, [{:capture, :all, :binary}]) == Thompson.match(@subject, @date)
      # offsets are bytes, not characters
      assert Thompson.match("héllo", "l+", [{:capture, :all, :index}]) == {:match, [{3, 2}]}
    end

    test "groups that did not participate" do
      assert Thompson.match("b", "(a)|b") == {:match, ["b", ""]}
      assert Thompson.match("b", "(a)|b", [{:capture, :all, :index}]) == {:match, [{0, 1}, {-1, 0}]}
      assert Thompson.match("ac", "(a)(b)?(c)") == {:match, ["ac", "a", "", "c"]}
      assert Thompson.match("x", "x", capture: :all_but_first) == {:match, []}
    end
  end

  describe "offset" do
    test "search starts at the byte offset" do
      assert Thompson.match("abcabc", "abc", [{:offset, 1}, {:capture, :all, :index}]) == {:match, [{3, 3}]}
      assert Thompson.match("abcabc", "abc", offset: 4) == :nomatch
      assert Thompson.match("abcabc", "abc", offset: 4, capture: :none) == :nomatch
      assert Thompson.match("abcabc", "abc", offset: 3, capture: :none) == :match
    end

    test "offset at or past the end" do
      assert Thompson.match("abc", "", [{:offset, 3}, {:capture, :all, :index}]) == {:match, [{3, 0}]}
      assert Thompson.match("abc", "$", offset: 3, capture: :none) == :match
      assert Thompson.match("abc", "", offset: 4) == :nomatch
      assert Thompson.match("abc", "", offset: 4, capture: :none) == :nomatch
    end

    test "assertions look at the text before the offset" do
      assert Thompson.match("abcabc", "^abc", offset: 3) == :nomatch
      assert Thompson.match("abcabc", "^abc", offset: 3, capture: :none) == :nomatch
      assert Thompson.match("xfoo", "\\bfoo", offset: 1) == :nomatch
      assert Thompson.match("xfoo", "\\Bfoo", offset: 1) == {:match, ["foo"]}
      assert Thompson.match("a\nb", "(?m)^b", [{:offset, 2}, {:capture, :all, :index}]) == {:match, [{2, 1}]}
      assert Thompson.match("ab", "(?m)^b", offset: 1) == :nomatch
    end

    test "both engines agree at every offset" do
      subject = "foo a\nb\nfoo_ ba\n\nfoo"

      patterns =
        ["\\bfoo\\b", "(?m)^b$", "a$", "^foo", "\\B", "\\b", "(?m)^$", "o\\b ", "(?m)$\\n^f", "foo\\z", "\\Afoo|b\\b"]

      for pattern <- patterns, offset <- 0..byte_size(subject) do
        {:ok, re} = Thompson.compile(pattern)
        pike = Thompson.match(subject, re, offset: offset, capture: :first)
        dfa = Thompson.match(subject, re, offset: offset, capture: :none)
        assert {pattern, offset, dfa == :match} == {pattern, offset, pike != :nomatch}
      end
    end
  end

  describe "input handling" do
    test "subject and pattern may be iodata" do
      assert Thompson.match(["foo", ?b, ~c"ar"], ["o+", "b"]) == {:match, ["oob"]}
      assert Thompson.replace(["a", "b"], ~c"b", ["<", "\\0", ">"]) == "a<b>"
    end

    test "invalid UTF-8 bytes in the subject behave like U+FFFD, one byte each" do
      subject = <<?a, 0xFF, ?b>>
      assert Thompson.match(subject, "a.b", [{:capture, :all, :index}]) == {:match, [{0, 3}]}
      assert Thompson.match(subject, "a.b", capture: :none) == :match
      assert Thompson.match(subject, "a\\x{FFFD}b") == {:match, [subject]}
      assert Thompson.match(subject, "ab") == :nomatch
      assert Thompson.match(<<0xE2, 0x82>>, "^..$", capture: :none) == :match
    end

    test "non-binary arguments raise" do
      assert_raise ArgumentError, fn -> Thompson.match(:atom, "a") end
      assert_raise ArgumentError, fn -> Thompson.compile(42) end
    end
  end

  describe "replace" do
    test "first match only by default" do
      assert Thompson.replace("abc", "b", "X") == "aXc"
      assert Thompson.replace("abcabc", "b", "X") == "aXcabc"
      assert Thompson.replace("abcabc", "b", "") == "acabc"
    end

    test "global" do
      assert Thompson.replace("abcabc", "b", "X", [:global]) == "aXcaXc"
      assert Thompson.replace("a1b22c333", "\\d+", "#", [:global]) == "a#b#c#"
      assert Thompson.replace("aaa", "a", "aa", [:global]) == "aaaaaa"
    end

    test "returns :error when nothing matches" do
      assert Thompson.replace("abc", "x", "y") == :error
      assert Thompson.replace("abc", "x", "y", [:global]) == :error
      assert Thompson.replace("", "x", "y") == :error
    end

    test "group references" do
      assert Thompson.replace("john smith", "(\\w+) (\\w+)", "\\2, \\1") == "smith, john"
      assert Thompson.replace("abc", "b", "[\\0]") == "a[b]c"
      assert Thompson.replace("a-b c-d", "(\\w)-(\\w)", "\\2\\1", [:global]) == "ba dc"
      assert Thompson.replace("b", "(a)|b", "[\\1]") == "[]"
      assert Thompson.replace("a", "a", "\\\\") == "\\"
      assert Thompson.replace("a", "a", "1\\\\0") == "1\\0"
    end

    test "malformed replacement strings" do
      assert Thompson.replace("a", "a", "\\2") == {:error, :replace}
      assert Thompson.replace("a", "(a)", "\\2") == {:error, :replace}
      assert Thompson.replace("a", "a", "\\x") == {:error, :replace}
      assert Thompson.replace("a", "a", "x\\") == {:error, :replace}
    end

    test "empty matches, as RE2::GlobalReplace" do
      assert Thompson.replace("abc", "x*", "-", [:global]) == "-a-b-c-"
      assert Thompson.replace("baaac", "a*", "-", [:global]) == "-b-c-"
      assert Thompson.replace("héllo", "", "-", [:global]) == "-h-é-l-l-o-"
      assert Thompson.replace("", "", "-", [:global]) == "-"
      assert Thompson.replace("abc", "", "-") == "-abc"
      assert Thompson.replace("abc", "$", "!") == "abc!"
      assert Thompson.replace("a\nb", "(?m)^", "> ", [:global]) == "> a\n> b"
    end

    test "with a compiled regex" do
      {:ok, re} = Thompson.compile("o+", [:caseless])
      assert Thompson.replace("fOo bOOm", re, "0") == "f0 bOOm"
      assert Thompson.replace("fOo bOOm", re, "0", [:global]) == "f0 b0m"
    end
  end

  describe "no backtracking" do
    # These patterns take exponential time in a backtracking matcher.
    test "a?^n a^n" do
      n = 200
      {:ok, re} = Thompson.compile("(?:a?){#{n}}a{#{n}}")
      subject = String.duplicate("a", n)
      assert Thompson.match(subject, re, capture: :first) == {:match, [subject]}
      assert Thompson.match(subject, re, capture: :none) == :match
      assert Thompson.match(String.duplicate("a", n - 1), re) == :nomatch
      assert Thompson.match(String.duplicate("a", n - 1), re, capture: :none) == :nomatch
    end

    test "nested quantifiers on a long subject" do
      subject = String.duplicate("x", 50_000)

      for pattern <- ["(x+x+)+y", "(x*)*y", "(x|xx)+$y", "^(([a-z])+.)+[A-Z]([a-z])+$"] do
        {:ok, re} = Thompson.compile(pattern)
        assert Thompson.match(subject, re, capture: :none) == :nomatch
        assert Thompson.match(subject, re) == :nomatch
      end

      assert Thompson.match(subject <> "y", "(x+x+)+y", [{:capture, :first, :index}]) ==
               {:match, [{0, 50_001}]}
    end
  end

  describe "DFA cache" do
    test "a tiny memory budget forces cache flushes without changing results" do
      # (a|b)*a(a|b){8} needs 2^9 DFA states; the small budget keeps far fewer.
      pattern = "[ab]*a[ab]{8}c"
      {:ok, small} = Thompson.compile(pattern, max_mem: 2048)
      {:ok, big} = Thompson.compile(pattern)
      text = noise(3000)

      for len <- [0, 5, 9, 10, 500, 3000], tail <- ["", "c", "ac", "abbbbbbbbc", "bbbbbbbbbc"] do
        subject = binary_part(text, 0, len) <> tail
        expected = if Thompson.match(subject, big, capture: :first) == :nomatch, do: :nomatch, else: :match
        assert {len, tail, Thompson.match(subject, small, capture: :none)} == {len, tail, expected}
        assert {len, tail, Thompson.match(subject, big, capture: :none)} == {len, tail, expected}
      end
    end

    test "the cache is reused across calls and separate per regex" do
      {:ok, re1} = Thompson.compile("ab+c")
      {:ok, re2} = Thompson.compile("ab+d")

      for _ <- 1..3 do
        assert Thompson.match("xxabbbc", re1, capture: :none) == :match
        assert Thompson.match("xxabbbc", re2, capture: :none) == :nomatch
        assert Thompson.match("xxabbbd", re1, capture: :none) == :nomatch
        assert Thompson.match("xxabbbd", re2, capture: :none) == :match
      end
    end

    test "many compiled regexes in one process" do
      for i <- 1..40 do
        {:ok, re} = Thompson.compile("a{#{i}}b")
        assert Thompson.match(String.duplicate("a", i) <> "b", re, capture: :none) == :match
        assert Thompson.match(String.duplicate("a", i), re, capture: :none) == :nomatch
      end
    end

    test "a compiled regex can be used from another process" do
      {:ok, re} = Thompson.compile("(\\d+)-(\\d+)")
      task = Task.async(fn -> {Thompson.match("10-20", re), Thompson.match("10-20", re, capture: :none)} end)
      assert Task.await(task) == {{:match, ["10-20", "10", "20"]}, :match}
    end
  end
end
