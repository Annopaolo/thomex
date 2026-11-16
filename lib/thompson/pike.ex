defmodule Thompson.Pike do
  @moduledoc false
  # Thompson's parallel NFA simulation, extended so that every thread carries
  # its own capture positions (Pike's VM). The thread list is kept in priority
  # order, which yields the same leftmost-first submatches a backtracking
  # engine would report, in O(text * program) time.

  alias Thompson.Program

  @doc """
  Searches `bin` from byte `offset`. Returns `nil`, or a tuple of `nslots`
  byte positions ({start0, end0, start1, end1, ...}, `nil` when unset).
  Captures whose slots are >= `nslots` are not tracked.
  """
  def run(re, bin, offset, nslots) do
    %{insts: insts, ascii: ascii, bounds: bounds, kinds: kinds, anchored: anchored} = re
    ctx = {insts, ascii, bounds, kinds, nslots, anchored}

    rest = binary_part(bin, offset, byte_size(bin) - offset)
    prev = Program.prev_kind(bin, offset)
    {cls, width} = peek(rest, ascii, bounds)
    caps0 = :erlang.make_tuple(nslots, nil)

    {_, acc} = add(0, caps0, offset, prev, next_kind(cls, kinds), ctx, %{}, [])
    loop(:lists.reverse(acc), rest, offset, cls, width, nil, caps0, ctx)
  end

  # `clist` holds the threads alive at byte `pos`, highest priority first.
  # `cls`/`width` describe the character at `pos` (`:eof` at end of text).
  defp loop(clist, _rest, _pos, :eof, _width, matched, _caps0, _ctx), do: final(clist, matched)

  defp loop(clist, rest, pos, cls, width, matched, caps0, ctx) do
    {_insts, ascii, bounds, kinds, _nslots, anchored} = ctx
    npos = pos + width
    nrest = binary_part(rest, width, byte_size(rest) - width)
    {ncls, nwidth} = peek(nrest, ascii, bounds)
    prev = elem(kinds, cls)
    next = next_kind(ncls, kinds)

    {visited, acc, matched} = step(clist, cls, npos, prev, next, ctx, %{}, [], matched)

    # Unanchored search: as long as nothing has matched, a new thread may
    # start at every position, at the lowest priority.
    acc =
      if matched == nil and not anchored do
        {_, acc} = add(0, caps0, npos, prev, next, ctx, visited, acc)
        acc
      else
        acc
      end

    case acc do
      [] when matched != nil or anchored -> matched
      _ -> loop(:lists.reverse(acc), nrest, npos, ncls, nwidth, matched, caps0, ctx)
    end
  end

  # Advances every thread over the character of class `cls`.
  # A matching thread cuts off all lower-priority threads.
  defp step([{:match, caps} | _], _cls, _npos, _prev, _next, _ctx, visited, acc, _matched),
    do: {visited, acc, caps}

  defp step([{mask, target, caps} | t], cls, npos, prev, next, ctx, visited, acc, matched) do
    if elem(mask, cls) do
      {visited, acc} = add(target, caps, npos, prev, next, ctx, visited, acc)
      step(t, cls, npos, prev, next, ctx, visited, acc, matched)
    else
      step(t, cls, npos, prev, next, ctx, visited, acc, matched)
    end
  end

  defp step([], _cls, _npos, _prev, _next, _ctx, visited, acc, matched), do: {visited, acc, matched}

  defp final([{:match, caps} | _], _matched), do: caps
  defp final([_ | t], matched), do: final(t, matched)
  defp final([], matched), do: matched

  # The article's addstate(): follows unlabeled arrows from `pc` and appends
  # the character/match states it reaches to `acc` (kept reversed). `visited`
  # plays the role of `lastlist`: each state is added at most once per step.
  defp add(pc, caps, pos, prev, next, ctx, visited, acc) do
    case visited do
      %{^pc => _} ->
        {visited, acc}

      _ ->
        visited = Map.put(visited, pc, true)

        case elem(elem(ctx, 0), pc) do
          {:char, mask, target} ->
            {visited, [{mask, target, caps} | acc]}

          {:split, a, b} ->
            {visited, acc} = add(a, caps, pos, prev, next, ctx, visited, acc)
            add(b, caps, pos, prev, next, ctx, visited, acc)

          {:save, slot, target} ->
            if slot < elem(ctx, 4) do
              add(target, put_elem(caps, slot, pos), pos, prev, next, ctx, visited, acc)
            else
              add(target, caps, pos, prev, next, ctx, visited, acc)
            end

          {:assert, kind, target} ->
            if Program.assert?(kind, prev, next) do
              add(target, caps, pos, prev, next, ctx, visited, acc)
            else
              {visited, acc}
            end

          :match ->
            {visited, [{:match, caps} | acc]}
        end
    end
  end

  # Class and byte width of the first character of `bin`. Bytes that are not
  # valid UTF-8 are treated as U+FFFD, one byte at a time.
  defp peek(<<c, _::binary>>, ascii, _bounds) when c < 128, do: {elem(ascii, c), 1}
  defp peek(<<c::utf8, _::binary>>, _ascii, bounds), do: {Program.class_of(c, bounds), Program.width(c)}
  defp peek(<<_, _::binary>>, _ascii, bounds), do: {Program.class_of(0xFFFD, bounds), 1}
  defp peek(<<>>, _ascii, _bounds), do: {:eof, 0}

  defp next_kind(:eof, _kinds), do: :eot
  defp next_kind(cls, kinds), do: elem(kinds, cls)
end
