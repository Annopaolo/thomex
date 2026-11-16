defmodule Thompson do
  @moduledoc """
  Regular expression matching in time linear in the size of the input, using
  the automata-based approach described by Russ Cox in
  ["Regular Expression Matching Can Be Simple And Fast"](https://swtch.com/~rsc/regexp/regexp1.html).
  There is no backtracking, so no pattern can take exponential time.

  The API mirrors the Erlang [`re2`](https://hex.pm/packages/re2) package
  (which in turn follows OTP's `:re`):

      iex> Thompson.run("Bar-foo-Baz", "FoO", [:caseless])
      {:match, ["foo"]}
      iex> Thompson.replace("Baz-foo-Bar", "foo", "FoO", [])
      "Baz-FoO-Bar"
      iex> {:ok, re} = Thompson.compile("Foo.*Bar", [:caseless])
      iex> Thompson.run("Foo-baz-bAr", re)
      {:match, ["Foo-baz-bAr"]}

  Two engines share one compiled program:

    * a lazily built, cached DFA answers yes/no questions (`capture: :none`);
    * a Pike VM (Thompson's NFA simulation with capture positions attached
      to each thread) is used whenever submatches are requested.

  Patterns use RE2 syntax and RE2 semantics (leftmost match, Perl-like
  preference between alternatives). Subjects are treated as UTF-8; offsets
  and `:index` captures are in bytes. See the README for the supported
  syntax and known differences.
  """

  alias Thompson.{Compiler, DFA, Parser, Pike, Program}

  @enforce_keys [:source, :insts]
  defstruct [
    :source,
    :insts,
    :match_pc,
    :ascii,
    :bounds,
    :nclass,
    :kinds,
    :ncap,
    :names,
    :anchored,
    :max_trans,
    :ref
  ]

  @opaque t :: %__MODULE__{}

  @type compile_option :: :caseless | {:max_mem, non_neg_integer}
  @type value_id :: non_neg_integer | atom | String.t() | charlist
  @type value_spec :: :all | :all_but_first | :first | :none | [value_id]
  @type value_type :: :binary | :index
  @type match_option ::
          :caseless
          | {:offset, non_neg_integer}
          | {:capture, value_spec}
          | {:capture, value_spec, value_type}
  @type replace_option :: :global
  @type compile_error :: {:error, {atom, charlist, charlist}}
  @type captured :: binary | {integer, non_neg_integer}

  # RE2's default memory budget (8 MiB).
  @default_max_mem 8 * 1024 * 1024

  # ---------------------------------------------------------------------------
  # compile
  # ---------------------------------------------------------------------------

  @doc """
  Compiles a regular expression.

  Options:

    * `:caseless` - case-insensitive matching (same as a leading `(?i)`)
    * `{:max_mem, bytes}` - approximate memory budget, default 8 MiB. It bounds
      the size of the compiled program and of the DFA cache; a pattern that
      does not fit is rejected with `:pattern_too_large`.

  Returns `{:ok, regex}` or `{:error, {code, message, argument}}`, where
  `message` and `argument` are charlists, as in `re2`.
  """
  @spec compile(iodata, [compile_option]) :: {:ok, t} | compile_error
  def compile(regex, options \\ []) when is_list(options) do
    {caseless, max_mem} = compile_options(options)
    do_compile(to_binary(regex), caseless, max_mem, make_ref())
  end

  defp do_compile(source, caseless, max_mem, ref) do
    with {:ok, ast, ncap, names} <- Parser.parse(source, caseless),
         {:ok, prog} <- Compiler.compile(ast, max_mem) do
      {:ok,
       %__MODULE__{
         source: source,
         insts: prog.insts,
         match_pc: prog.match_pc,
         ascii: prog.ascii,
         bounds: prog.bounds,
         nclass: prog.nclass,
         kinds: prog.kinds,
         ncap: ncap,
         names: Map.new(names),
         anchored: Compiler.anchored?(ast),
         max_trans: max(div(max_mem, 32), 64),
         ref: ref
       }}
    end
  end

  defp compile_options(options) do
    Enum.reduce(options, {false, @default_max_mem}, fn
      :caseless, {_, max_mem} ->
        {true, max_mem}

      {:max_mem, max_mem}, {caseless, _} when is_integer(max_mem) and max_mem >= 0 ->
        {caseless, max_mem}

      other, _ ->
        raise ArgumentError, "invalid compile option: #{inspect(other)}"
    end)
  end

  # ---------------------------------------------------------------------------
  # match / run
  # ---------------------------------------------------------------------------

  @doc """
  Matches `subject` against `regex`, a compiled regex or a pattern.

  Options:

    * `:caseless` - only meaningful when `regex` is an uncompiled pattern
    * `{:offset, bytes}` - start searching at this byte offset. Assertions
      such as `^` and `\\b` still see the text before the offset.
    * `{:capture, value_spec}` / `{:capture, value_spec, type}` - what to
      return. `value_spec` is `:all` (default), `:all_but_first`, `:first`,
      `:none`, or a list of group indexes and names (atoms, binaries or
      charlists). `type` is `:binary` (default) or `:index`, which returns
      `{byte_offset, byte_length}` pairs.

  Returns `{:match, captured}`, `:match` (with `capture: :none`), `:nomatch`,
  or the compile error if `regex` is an invalid pattern. Groups that did not
  take part in the match yield `""` (or `{-1, 0}` with `:index`).

  With `capture: :none` the cached DFA is used, which is the fastest way to
  test whether a subject matches.
  """
  @spec match(iodata, t | iodata, [match_option]) ::
          {:match, [captured]} | :match | :nomatch | compile_error
  def match(subject, regex, options \\ []) when is_list(options) do
    subject = to_binary(subject)
    opts = match_options(options)

    case regex(regex, opts.caseless) do
      {:ok, re} -> do_match(subject, re, opts)
      {:error, _} = error -> error
    end
  end

  @doc "Same as `match/3`."
  @spec run(iodata, t | iodata, [match_option]) ::
          {:match, [captured]} | :match | :nomatch | compile_error
  def run(subject, regex, options \\ []), do: match(subject, regex, options)

  defp do_match(subject, _re, %{offset: offset}) when offset > byte_size(subject), do: :nomatch

  defp do_match(subject, re, %{capture: :none, offset: offset}) do
    if DFA.matches?(re, subject, offset), do: :match, else: :nomatch
  end

  defp do_match(subject, re, %{capture: spec, type: type, offset: offset}) do
    groups =
      case spec do
        :all -> Enum.to_list(0..re.ncap)
        :all_but_first -> Enum.to_list(0..re.ncap) |> tl()
        :first -> [0]
        ids -> Enum.map(ids, &group_index(&1, re))
      end

    # Only the capture slots that will be reported are tracked.
    last = Enum.reduce(groups, 0, fn g, acc -> if is_integer(g), do: max(g, acc), else: acc end)

    case Pike.run(re, subject, offset, 2 * (last + 1)) do
      nil -> :nomatch
      caps -> {:match, Enum.map(groups, &extract(&1, caps, subject, type))}
    end
  end

  # Resolves a value id to a group index, or nil if there is no such group.
  defp group_index(id, re) when is_integer(id), do: if(id >= 0 and id <= re.ncap, do: id, else: nil)
  defp group_index(id, re) when is_binary(id), do: Map.get(re.names, id)
  defp group_index(id, re) when is_atom(id), do: Map.get(re.names, Atom.to_string(id))
  defp group_index(id, re) when is_list(id), do: Map.get(re.names, List.to_string(id))

  defp extract(nil, _caps, _subject, type), do: unset(type)

  defp extract(group, caps, subject, type) do
    case elem(caps, 2 * group) do
      nil -> unset(type)
      start when type == :index -> {start, elem(caps, 2 * group + 1) - start}
      start -> binary_part(subject, start, elem(caps, 2 * group + 1) - start)
    end
  end

  defp unset(:index), do: {-1, 0}
  defp unset(:binary), do: <<>>

  defp match_options(options) do
    Enum.reduce(options, %{caseless: false, offset: 0, capture: :all, type: :binary}, fn
      :caseless, opts ->
        %{opts | caseless: true}

      {:offset, offset}, opts when is_integer(offset) and offset >= 0 ->
        %{opts | offset: offset}

      {:capture, spec}, opts ->
        %{opts | capture: value_spec(spec)}

      {:capture, spec, type}, opts when type == :binary or type == :index ->
        %{opts | capture: value_spec(spec), type: type}

      other, _ ->
        raise ArgumentError, "invalid match option: #{inspect(other)}"
    end)
  end

  defp value_spec(spec) when spec in [:all, :all_but_first, :first, :none], do: spec

  defp value_spec(ids) when is_list(ids) do
    valid? = fn id -> (is_integer(id) and id >= 0) or is_atom(id) or is_binary(id) or is_list(id) end

    if Enum.all?(ids, valid?) do
      ids
    else
      raise ArgumentError, "invalid capture value list: #{inspect(ids)}"
    end
  end

  defp value_spec(other), do: raise(ArgumentError, "invalid capture value spec: #{inspect(other)}")

  # ---------------------------------------------------------------------------
  # replace
  # ---------------------------------------------------------------------------

  @doc ~S"""
  Replaces the first match of `regex` in `subject` (every non-overlapping
  match with the `:global` option) by `replacement`.

  The replacement uses RE2's rewrite syntax: a backslash followed by a digit
  inserts the whole match (`0`) or the group with that number (`1` to `9`),
  and two backslashes insert a literal backslash:

      Thompson.replace("john smith", "(\\w+) (\\w+)", "\\2, \\1")
      #=> "smith, john"

  Returns the new binary; `:error` when nothing matched; `{:error, :replace}`
  when the replacement string is malformed or refers to a group the regex
  does not have; or the compile error if `regex` is an invalid pattern.
  """
  @spec replace(iodata, t | iodata, iodata, [replace_option]) ::
          binary | :error | {:error, :replace} | compile_error
  def replace(subject, regex, replacement, options \\ []) when is_list(options) do
    subject = to_binary(subject)

    global =
      Enum.reduce(options, false, fn
        :global, _ -> true
        other, _ -> raise ArgumentError, "invalid replace option: #{inspect(other)}"
      end)

    with {:ok, re} <- regex(regex, false),
         {:ok, template, last} <- rewrite(to_binary(replacement), <<>>, [], 0),
         true <- last <= re.ncap || {:error, :replace} do
      replace_loop(subject, re, template, 2 * (last + 1), global, 0, -1, [], 0)
    end
  end

  # Mirrors RE2::GlobalReplace: an empty match is not allowed immediately
  # after the previous match; one character is copied instead.
  defp replace_loop(subject, re, template, nslots, global, pos, last_end, acc, count) do
    size = byte_size(subject)

    case if(pos <= size, do: Pike.run(re, subject, pos, nslots)) do
      nil ->
        finish_replace(subject, pos, acc, count)

      caps ->
        start = elem(caps, 0)
        stop = elem(caps, 1)

        if start == stop and start == last_end do
          width = char_width(subject, pos)
          skipped = binary_part(subject, pos, min(width, size - pos))
          replace_loop(subject, re, template, nslots, global, pos + width, last_end, [acc, skipped], count)
        else
          acc = [acc, binary_part(subject, pos, start - pos), expand(template, caps, subject)]

          if global do
            replace_loop(subject, re, template, nslots, true, stop, stop, acc, count + 1)
          else
            finish_replace(subject, stop, acc, count + 1)
          end
        end
    end
  end

  defp finish_replace(_subject, _pos, _acc, 0), do: :error

  defp finish_replace(subject, pos, acc, _count) do
    size = byte_size(subject)
    tail = if pos < size, do: binary_part(subject, pos, size - pos), else: <<>>
    IO.iodata_to_binary([acc, tail])
  end

  defp char_width(subject, pos) do
    case binary_part(subject, pos, byte_size(subject) - pos) do
      <<c::utf8, _::binary>> -> Program.width(c)
      _ -> 1
    end
  end

  # Parses a replacement string into a list of literals and group numbers.
  defp rewrite(<<?\\, d, rest::binary>>, lit, acc, last) when d in ?0..?9,
    do: rewrite(rest, <<>>, [d - ?0, lit | acc], max(last, d - ?0))

  defp rewrite(<<?\\, ?\\, rest::binary>>, lit, acc, last),
    do: rewrite(rest, <<lit::binary, ?\\>>, acc, last)

  defp rewrite(<<?\\, _::binary>>, _lit, _acc, _last), do: {:error, :replace}
  defp rewrite(<<c, rest::binary>>, lit, acc, last), do: rewrite(rest, <<lit::binary, c>>, acc, last)
  defp rewrite(<<>>, lit, acc, last), do: {:ok, Enum.reverse([lit | acc]), last}

  defp expand(template, caps, subject) do
    Enum.map(template, fn
      literal when is_binary(literal) -> literal
      group -> extract(group, caps, subject, :binary)
    end)
  end

  # ---------------------------------------------------------------------------
  # helpers
  # ---------------------------------------------------------------------------

  defp regex(%__MODULE__{} = re, _caseless), do: {:ok, re}
  # Patterns compiled on the fly get no ref, so their DFA is not cached.
  defp regex(pattern, caseless), do: do_compile(to_binary(pattern), caseless, @default_max_mem, nil)

  defp to_binary(data) when is_binary(data), do: data

  defp to_binary(data) when is_list(data) do
    IO.iodata_to_binary(data)
  rescue
    ArgumentError ->
      # Not iodata: accept an Erlang string with code points above 255.
      case :unicode.characters_to_binary(data) do
        binary when is_binary(binary) -> binary
        _ -> raise ArgumentError, "expected iodata, got: #{inspect(data)}"
      end
  end

  defp to_binary(other), do: raise(ArgumentError, "expected iodata, got: #{inspect(other)}")
end
