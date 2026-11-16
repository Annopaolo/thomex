defmodule Thompson.Parser do
  @moduledoc false
  # Recursive-descent parser for RE2 syntax (without \p Unicode classes).
  #
  # AST:
  #   :empty
  #   {:set, charset}                      one character out of a set
  #   {:cat, [node]} | {:alt, [node]}
  #   {:star | :plus | :quest, node, greedy?}
  #   {:repeat, node, min, max | :infinity, greedy?}
  #   {:group, index, node}                capturing group
  #   {:assert, :bot | :bol | :eot | :eol | :wordb | :nwordb}

  alias Thompson.CharSet

  @max_repeat 1000

  defguardp is_hex(c) when c in ?0..?9 or c in ?a..?f or c in ?A..?F
  defguardp is_alnum(c) when c in ?0..?9 or c in ?a..?z or c in ?A..?Z

  @spec parse(binary, boolean) ::
          {:ok, term, non_neg_integer, [{binary, pos_integer}]} | {:error, {atom, charlist, charlist}}
  def parse(pattern, caseless) when is_binary(pattern) do
    if String.valid?(pattern) do
      st = %{
        flags: %{i: caseless, m: false, s: false, u: false},
        ncap: 0,
        names: [],
        src: pattern
      }

      try do
        {node, rest, st} = parse_alt(pattern, st)

        case rest do
          <<>> -> {:ok, node, st.ncap, Enum.reverse(st.names)}
          _ -> err(:unexpected_paren, "unexpected )", pattern)
        end
      catch
        {:regex_error, code, msg, arg} -> {:error, {code, msg, arg}}
      end
    else
      {:error, {:bad_utf8, ~c"invalid UTF-8", ~c""}}
    end
  end

  # -- alternation and concatenation ---------------------------------------

  defp parse_alt(bin, st) do
    {first, rest, st} = parse_cat(bin, st, [], :none)
    parse_alt_rest(rest, st, [first])
  end

  defp parse_alt_rest(<<?|, rest::binary>>, st, acc) do
    {node, rest, st} = parse_cat(rest, st, [], :none)
    parse_alt_rest(rest, st, [node | acc])
  end

  defp parse_alt_rest(rest, st, [single]), do: {single, rest, st}
  defp parse_alt_rest(rest, st, acc), do: {{:alt, Enum.reverse(acc)}, rest, st}

  # `last` says what a repetition operator would apply to:
  #   :none      nothing (start of a branch, or right after a flag group)
  #   :atom      the head of `acc`
  #   :repeated  the head of `acc`, which already carries a repetition
  defp parse_cat(<<>>, st, acc, _last), do: {cat(acc), <<>>, st}

  defp parse_cat(<<c, _::binary>> = bin, st, acc, _last) when c == ?| or c == ?),
    do: {cat(acc), bin, st}

  defp parse_cat(<<"\\Q", rest::binary>>, st, acc, last) do
    {lit, rest} =
      case :binary.split(rest, "\\E") do
        [lit, rest] -> {lit, rest}
        [lit] -> {lit, <<>>}
      end

    acc = Enum.reduce(for(<<c::utf8 <- lit>>, do: c), acc, fn c, acc -> [literal(c, st) | acc] end)
    parse_cat(rest, st, acc, if(lit == <<>>, do: last, else: :atom))
  end

  defp parse_cat(<<c, rest::binary>> = bin, st, acc, last) when c == ?* or c == ?+ or c == ?? do
    op =
      case c do
        ?* -> :star
        ?+ -> :plus
        ?? -> :quest
      end

    apply_repeat(op, rest, bin, st, acc, last)
  end

  defp parse_cat(<<?{, rest::binary>> = bin, st, acc, last) do
    case parse_counted(rest) do
      {:ok, min, max, rest2} -> apply_repeat({min, max}, rest2, bin, st, acc, last)
      # Not a valid counted repetition: `{` is an ordinary character.
      :error -> parse_cat(rest, st, [literal(?{, st) | acc], :atom)
    end
  end

  defp parse_cat(bin, st, acc, _last) do
    case parse_atom(bin, st) do
      {nil, rest, st} -> parse_cat(rest, st, acc, :none)
      {node, rest, st} -> parse_cat(rest, st, [node | acc], :atom)
    end
  end

  defp cat(acc) do
    case Enum.reverse(acc) do
      [] -> :empty
      [node] -> node
      nodes -> {:cat, nodes}
    end
  end

  # -- repetition -----------------------------------------------------------

  defp apply_repeat(op, rest, bin, st, acc, last) do
    {lazy, rest} =
      case rest do
        <<??, r::binary>> -> {true, r}
        _ -> {false, rest}
      end

    opsrc = binary_part(bin, 0, byte_size(bin) - byte_size(rest))

    case op do
      {min, max} ->
        if min > @max_repeat or (max != :infinity and (max > @max_repeat or max < min)) do
          err(:repeat_size, "bad repetition operator", opsrc)
        end

      _ ->
        :ok
    end

    case last do
      :none ->
        err(:repeat_argument, "missing argument to repetition operator", opsrc)

      :repeated ->
        err(:repeat_op, "bad repetition operator", opsrc)

      :atom ->
        # The (?U) flag swaps the meaning of `x*` and `x*?`.
        greedy = lazy == st.flags.u
        [h | t] = acc

        node =
          case op do
            {min, max} -> {:repeat, h, min, max, greedy}
            op -> {op, h, greedy}
          end

        parse_cat(rest, st, [node | t], :repeated)
    end
  end

  # Parses the part after `{` of {n}, {n,} or {n,m}.
  defp parse_counted(bin) do
    case take_int(bin, nil) do
      {nil, _} ->
        :error

      {min, <<?}, rest::binary>>} ->
        {:ok, min, min, rest}

      {min, <<?,, ?}, rest::binary>>} ->
        {:ok, min, :infinity, rest}

      {min, <<?,, rest::binary>>} ->
        case take_int(rest, nil) do
          {max, <<?}, rest::binary>>} when max != nil -> {:ok, min, max, rest}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp take_int(<<d, rest::binary>>, acc) when d in ?0..?9,
    do: take_int(rest, min((acc || 0) * 10 + (d - ?0), 100_000))

  defp take_int(rest, acc), do: {acc, rest}

  # -- atoms ----------------------------------------------------------------

  defp parse_atom(<<?(, rest::binary>>, st), do: parse_group(rest, st)
  defp parse_atom(<<?[, rest::binary>>, st), do: parse_class(rest, st)

  defp parse_atom(<<?., rest::binary>>, st) do
    set = if st.flags.s, do: CharSet.any(), else: CharSet.any_but_newline()
    {{:set, set}, rest, st}
  end

  defp parse_atom(<<?^, rest::binary>>, st),
    do: {{:assert, if(st.flags.m, do: :bol, else: :bot)}, rest, st}

  defp parse_atom(<<?$, rest::binary>>, st),
    do: {{:assert, if(st.flags.m, do: :eol, else: :eot)}, rest, st}

  defp parse_atom(<<?\\, rest::binary>>, st), do: parse_escape(rest, st)
  defp parse_atom(<<c::utf8, rest::binary>>, st), do: {literal(c, st), rest, st}

  defp literal(c, st) do
    if st.flags.i, do: {:set, CharSet.fold([{c, c}])}, else: {:set, [{c, c}]}
  end

  # -- groups ---------------------------------------------------------------

  defp parse_group(<<"?P<", rest::binary>>, st), do: named_group(rest, st)

  defp parse_group(<<"?<", c, _::binary>>, _st) when c == ?= or c == ?!,
    do: err(:bad_perl_op, "lookbehind is not supported", "(?<" <> <<c>>)

  defp parse_group(<<"?<", rest::binary>>, st), do: named_group(rest, st)
  defp parse_group(<<"?", rest::binary>>, st), do: flag_group(rest, st.flags, true, st)
  defp parse_group(rest, st), do: capture_group(rest, st, nil)

  defp named_group(rest, st) do
    case :binary.split(rest, ">") do
      [name, rest2] ->
        cond do
          name == <<>> or not Enum.all?(:binary.bin_to_list(name), &CharSet.word?/1) ->
            err(:bad_named_capture, "invalid named capture group", name)

          List.keymember?(st.names, name, 0) ->
            err(:bad_named_capture, "duplicate capture group name", name)

          true ->
            capture_group(rest2, st, name)
        end

      [_] ->
        err(:bad_named_capture, "invalid named capture group", st.src)
    end
  end

  defp capture_group(rest, st, name) do
    index = st.ncap + 1
    saved = st.flags
    names = if name, do: [{name, index} | st.names], else: st.names
    {node, rest, st} = parse_alt(rest, %{st | ncap: index, names: names})

    case rest do
      <<?), rest::binary>> -> {{:group, index, node}, rest, %{st | flags: saved}}
      _ -> err(:missing_paren, "missing )", st.src)
    end
  end

  # (?flags) and (?flags:re), flags being i, m, s, U with an optional `-`.
  defp flag_group(<<c, rest::binary>>, flags, on, st) when c == ?i or c == ?m or c == ?s or c == ?U do
    key =
      case c do
        ?i -> :i
        ?m -> :m
        ?s -> :s
        ?U -> :u
      end

    flag_group(rest, Map.put(flags, key, on), on, st)
  end

  defp flag_group(<<?-, rest::binary>>, flags, true, st), do: flag_group(rest, flags, false, st)

  # (?flags): applies to the rest of the enclosing group; produces no node.
  defp flag_group(<<?), rest::binary>>, flags, _on, st), do: {nil, rest, %{st | flags: flags}}

  defp flag_group(<<?:, rest::binary>>, flags, _on, st) do
    saved = st.flags
    {node, rest, st} = parse_alt(rest, %{st | flags: flags})

    case rest do
      <<?), rest::binary>> -> {node, rest, %{st | flags: saved}}
      _ -> err(:missing_paren, "missing )", st.src)
    end
  end

  defp flag_group(<<>>, _flags, _on, st), do: err(:missing_paren, "missing )", st.src)

  defp flag_group(<<c::utf8, _::binary>>, _flags, _on, _st),
    do: err(:bad_perl_op, "invalid or unsupported perl operator", "(?" <> <<c::utf8>>)

  # -- escapes --------------------------------------------------------------

  defp parse_escape(<<c, rest::binary>>, st) when c in [?d, ?D, ?s, ?S, ?w, ?W],
    do: {{:set, CharSet.perl(c)}, rest, st}

  defp parse_escape(<<?A, rest::binary>>, st), do: {{:assert, :bot}, rest, st}
  defp parse_escape(<<?z, rest::binary>>, st), do: {{:assert, :eot}, rest, st}
  defp parse_escape(<<?b, rest::binary>>, st), do: {{:assert, :wordb}, rest, st}
  defp parse_escape(<<?B, rest::binary>>, st), do: {{:assert, :nwordb}, rest, st}

  defp parse_escape(bin, st) do
    {c, rest} = char_escape(bin)
    {literal(c, st), rest, st}
  end

  # Escapes that denote a single character; `bin` starts after the backslash.
  defp char_escape(<<>>), do: err(:trailing_backslash, "trailing \\", "")
  defp char_escape(<<?a, rest::binary>>), do: {7, rest}
  defp char_escape(<<?f, rest::binary>>), do: {12, rest}
  defp char_escape(<<?t, rest::binary>>), do: {9, rest}
  defp char_escape(<<?n, rest::binary>>), do: {10, rest}
  defp char_escape(<<?r, rest::binary>>), do: {13, rest}
  defp char_escape(<<?v, rest::binary>>), do: {11, rest}

  defp char_escape(<<c, _::binary>>) when c == ?p or c == ?P,
    do: err(:bad_char_range, "Unicode character classes are not supported", "\\" <> <<c>>)

  defp char_escape(<<?x, ?{, rest::binary>>) do
    with [hex, rest2] <- :binary.split(rest, "}"),
         true <- hex != <<>> and byte_size(hex) <= 8,
         true <- Enum.all?(:binary.bin_to_list(hex), fn c -> is_hex(c) end),
         n when n <= 0x10FFFF <- String.to_integer(hex, 16) do
      {n, rest2}
    else
      _ -> err(:bad_escape, "invalid escape sequence", "\\x{")
    end
  end

  defp char_escape(<<?x, a, b, rest::binary>>) when is_hex(a) and is_hex(b),
    do: {String.to_integer(<<a, b>>, 16), rest}

  defp char_escape(<<?x, _::binary>>), do: err(:bad_escape, "invalid escape sequence", "\\x")

  # Octal: \0, \0d, \0dd, \dd, \ddd. A lone \1..\9 would be a backreference.
  defp char_escape(<<?0, rest::binary>>), do: octal(rest, 0, 2)

  defp char_escape(<<c, d, rest::binary>>) when c in ?1..?7 and d in ?0..?7,
    do: octal(rest, (c - ?0) * 8 + (d - ?0), 1)

  defp char_escape(<<c, _::binary>>) when c in ?1..?9,
    do: err(:bad_escape, "backreferences are not supported", "\\" <> <<c>>)

  # Any other ASCII punctuation stands for itself.
  defp char_escape(<<c, rest::binary>>) when c < 128 and not is_alnum(c), do: {c, rest}

  defp char_escape(<<c::utf8, _::binary>>),
    do: err(:bad_escape, "invalid escape sequence", "\\" <> <<c::utf8>>)

  defp octal(<<d, rest::binary>>, acc, n) when n > 0 and d in ?0..?7,
    do: octal(rest, acc * 8 + (d - ?0), n - 1)

  defp octal(rest, acc, _n), do: {acc, rest}

  # -- bracket expressions --------------------------------------------------

  defp parse_class(bin, st) do
    {negated, bin} =
      case bin do
        <<?^, r::binary>> -> {true, r}
        _ -> {false, bin}
      end

    # A `]` right after the opening bracket is a literal.
    {ranges, rest} =
      case bin do
        <<?], r::binary>> -> class_items(r, [{?], ?]}], st)
        _ -> class_items(bin, [], st)
      end

    set = CharSet.normalize(ranges)
    set = if st.flags.i, do: CharSet.fold(set), else: set
    set = if negated, do: CharSet.negate(set), else: set
    {{:set, set}, rest, st}
  end

  defp class_items(<<?], rest::binary>>, acc, _st), do: {acc, rest}
  defp class_items(<<>>, _acc, st), do: err(:missing_bracket, "missing ]", st.src)

  defp class_items(<<"[:", rest::binary>> = bin, acc, st) do
    case :binary.split(rest, ":]") do
      [name, rest2] ->
        case CharSet.posix(name) do
          {:ok, set} ->
            class_items(rest2, set ++ acc, st)

          :error ->
            if Enum.all?(:binary.bin_to_list(name), &(&1 in ?a..?z or &1 == ?^)) do
              err(:bad_char_range, "invalid character class range", "[:" <> name <> ":]")
            else
              class_range(bin, acc, st)
            end
        end

      [_] ->
        class_range(bin, acc, st)
    end
  end

  defp class_items(<<?\\, c, rest::binary>>, acc, st) when c in [?d, ?D, ?s, ?S, ?w, ?W],
    do: class_items(rest, CharSet.perl(c) ++ acc, st)

  defp class_items(bin, acc, st), do: class_range(bin, acc, st)

  # A single character or a `lo-hi` range.
  defp class_range(bin, acc, st) do
    {lo, rest} = class_char(bin, st)

    case rest do
      # `-` right before the closing bracket is a literal, handled next round.
      <<?-, ?], _::binary>> ->
        class_items(rest, [{lo, lo} | acc], st)

      <<?-, rest2::binary>> when rest2 != <<>> ->
        {hi, rest3} = class_char(rest2, st)

        if hi < lo do
          err(:bad_char_range, "invalid character class range", st.src)
        end

        class_items(rest3, [{lo, hi} | acc], st)

      _ ->
        class_items(rest, [{lo, lo} | acc], st)
    end
  end

  defp class_char(<<?\\, rest::binary>>, _st), do: char_escape(rest)
  defp class_char(<<c::utf8, rest::binary>>, _st), do: {c, rest}
  defp class_char(<<>>, st), do: err(:missing_bracket, "missing ]", st.src)

  # -- errors ---------------------------------------------------------------

  @spec err(atom, binary, binary) :: no_return()
  defp err(code, msg, arg) do
    text = if arg == "", do: msg, else: msg <> ": " <> arg
    throw({:regex_error, code, String.to_charlist(text), String.to_charlist(arg)})
  end
end
