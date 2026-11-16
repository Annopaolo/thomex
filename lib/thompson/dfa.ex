defmodule Thompson.DFA do
  @moduledoc false
  # The cached ("lazy") DFA from the article: each DFA state is a set of NFA
  # states, and states/transitions are built the first time the input needs
  # them. Used when only a yes/no answer is required, so the scan can stop at
  # the first accepting state and thread priorities do not matter.
  #
  # Per input character the hot path costs one tuple lookup (character ->
  # class) and one map lookup (state * nclass + class -> next state).
  #
  # Zero-width assertions:
  #   * ^ and \A depend only on the previous character, which is known when a
  #     state is built, so they are resolved at construction time.
  #   * $, \z, \b and \B depend on the next character. They stay in the state
  #     as "pending" and are resolved when the transition for a concrete next
  #     character (or end of text) is computed. States with pending assertions
  #     also remember the kind of the previous character.
  #
  # The cache of a compiled regex is kept in the process dictionary so that
  # repeated calls reuse the automaton, as the C implementation does. It is
  # thrown away when it outgrows the regex's memory budget.

  alias Thompson.Program

  @cache_key :"$thompson_dfa_cache"
  @max_cached_regexes 16

  @spec matches?(map, binary, non_neg_integer) :: boolean
  def matches?(re, bin, offset) do
    %{insts: insts, kinds: kinds, match_pc: match_pc, bounds: bounds, max_trans: max_trans} = re
    ctx = {insts, kinds, match_pc, bounds, max_trans, re.anchored}
    prev = Program.prev_kind(bin, offset)

    {v, terms} = closure(0, prev, :unknown, insts, %{}, [])

    case state_key(v, terms, prev, match_pc, re.anchored) do
      :match ->
        true

      :dead ->
        false

      key ->
        {trans, st} = load(re.ref)
        {id, st} = intern(key, st)
        rest = binary_part(bin, offset, byte_size(bin) - offset)
        {result, trans, st} = scan(rest, id, trans, re.ascii, re.nclass, ctx, st)
        store(re.ref, {trans, st})
        result
    end
  end

  # -- the scan loop ---------------------------------------------------------

  defp scan(<<c, rest::binary>>, id, trans, ascii, nc, ctx, st) when c < 128 do
    key = id * nc + elem(ascii, c)

    case trans do
      %{^key => next} when is_integer(next) -> scan(rest, next, trans, ascii, nc, ctx, st)
      _ -> slow(rest, id, elem(ascii, c), trans, ascii, nc, ctx, st)
    end
  end

  defp scan(<<c::utf8, rest::binary>>, id, trans, ascii, nc, ctx, st),
    do: slow(rest, id, Program.class_of(c, elem(ctx, 3)), trans, ascii, nc, ctx, st)

  # Invalid UTF-8: consume one byte as U+FFFD.
  defp scan(<<_, rest::binary>>, id, trans, ascii, nc, ctx, st),
    do: slow(rest, id, Program.class_of(0xFFFD, elem(ctx, 3)), trans, ascii, nc, ctx, st)

  defp scan(<<>>, id, trans, _ascii, _nc, ctx, {_ids, states, _n} = st) do
    {insts, _kinds, match_pc, _bounds, _max, _anchored} = ctx
    {pcs, prev} = Map.fetch!(states, id)

    {v, _terms} =
      Enum.reduce(pcs, {%{}, []}, fn pc, {v, t} -> closure(pc, prev, :eot, insts, v, t) end)

    {is_map_key(v, match_pc), trans, st}
  end

  # Non-ASCII characters, final verdicts and cache misses.
  defp slow(rest, id, cls, trans, ascii, nc, ctx, st) do
    key = id * nc + cls

    case trans do
      %{^key => next} when is_integer(next) ->
        scan(rest, next, trans, ascii, nc, ctx, st)

      %{^key => verdict} ->
        {verdict == :match, trans, st}

      _ ->
        {id, trans, st} = maybe_flush(id, trans, st, elem(ctx, 4))
        key = id * nc + cls
        {_ids, states, _n} = st

        case transition(Map.fetch!(states, id), cls, ctx) do
          verdict when is_atom(verdict) ->
            {verdict == :match, Map.put(trans, key, verdict), st}

          state ->
            {next, st} = intern(state, st)
            scan(rest, next, Map.put(trans, key, next), ascii, nc, ctx, st)
        end
    end
  end

  # -- building states -------------------------------------------------------

  # The DFA transition out of state {pcs, prev} on a character of class `cls`:
  # :match, :dead or the next state.
  defp transition({pcs, prev}, cls, {insts, kinds, match_pc, _bounds, _max, anchored}) do
    kind = elem(kinds, cls)

    # 1. Now that the next character is known, resolve pending assertions.
    {v, terms} =
      Enum.reduce(pcs, {%{}, []}, fn pc, {v, t} -> closure(pc, prev, kind, insts, v, t) end)

    if is_map_key(v, match_pc) do
      # A match ends right before this character.
      :match
    else
      # 2. The article's step(): advance over the character.
      {v, terms} =
        Enum.reduce(terms, {%{}, []}, fn pc, {v, t} ->
          {:char, mask, target} = elem(insts, pc)
          if elem(mask, cls), do: closure(target, kind, :unknown, insts, v, t), else: {v, t}
        end)

      # 3. Unanchored search: a match may also start after this character.
      {v, terms} = closure(0, kind, :unknown, insts, v, terms)
      state_key(v, terms, kind, match_pc, anchored)
    end
  end

  # An empty set of NFA states is a dead end only if no match can start later
  # in the text, i.e. when the pattern is anchored at the beginning. Otherwise
  # (think of `(?m)^b` after reading "a") it is an ordinary state.
  defp state_key(visited, terms, prev, match_pc, anchored) do
    cond do
      is_map_key(visited, match_pc) -> :match
      terms == [] and anchored -> :dead
      is_map_key(visited, :pending) -> {:lists.sort(terms), prev}
      true -> {:lists.sort(terms), :other}
    end
  end

  # Follows unlabeled arrows from `pc`. `visited` collects every NFA state
  # reached (so reaching :match shows up as its pc), `terms` the states where
  # the walk stops: character instructions and pending assertions.
  defp closure(pc, prev, next, insts, visited, terms) do
    case visited do
      %{^pc => _} ->
        {visited, terms}

      _ ->
        visited = Map.put(visited, pc, true)

        case elem(insts, pc) do
          {:char, _mask, _target} ->
            {visited, [pc | terms]}

          {:split, a, b} ->
            {visited, terms} = closure(a, prev, next, insts, visited, terms)
            closure(b, prev, next, insts, visited, terms)

          {:save, _slot, target} ->
            closure(target, prev, next, insts, visited, terms)

          {:assert, kind, target} ->
            cond do
              next == :unknown and kind != :bot and kind != :bol ->
                {Map.put(visited, :pending, true), [pc | terms]}

              Program.assert?(kind, prev, next) ->
                closure(target, prev, next, insts, visited, terms)

              true ->
                {visited, terms}
            end

          :match ->
            {visited, terms}
        end
    end
  end

  # -- the state cache -------------------------------------------------------
  #
  # st = {ids, states, count}: state key -> id, id -> state key.
  # trans: id * nclass + class -> next id | :match | :dead.

  defp intern(key, {ids, states, n} = st) do
    case ids do
      %{^key => id} -> {id, st}
      _ -> {n, {Map.put(ids, key, n), Map.put(states, n, key), n + 1}}
    end
  end

  # When the cache is full, start over, keeping only the current state.
  defp maybe_flush(id, trans, {_ids, states, _n} = st, max_trans) do
    if map_size(trans) >= max_trans do
      key = Map.fetch!(states, id)
      {0, %{}, {%{key => 0}, %{0 => key}, 1}}
    else
      {id, trans, st}
    end
  end

  defp load(ref) do
    case Process.get(@cache_key) do
      %{^ref => cache} -> cache
      _ -> {%{}, {%{}, %{}, 0}}
    end
  end

  # One-shot regexes (compiled implicitly by match/3) have no ref and are not cached.
  defp store(nil, _cache), do: :ok

  defp store(ref, cache) do
    all = Process.get(@cache_key) || %{}

    all =
      if map_size(all) >= @max_cached_regexes and not is_map_key(all, ref), do: %{}, else: all

    Process.put(@cache_key, Map.put(all, ref, cache))
    :ok
  end
end
