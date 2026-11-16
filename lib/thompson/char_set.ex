defmodule Thompson.CharSet do
  @moduledoc false
  # A character set is a sorted list of non-overlapping, non-adjacent
  # inclusive code point ranges: [{lo, hi}, ...].

  @max 0x10FFFF
  # Non-ASCII ranges larger than this are not case-folded code point by code point.
  @fold_limit 4096

  def any, do: [{0, @max}]
  def any_but_newline, do: [{0, 9}, {11, @max}]
  def word, do: [{?0, ?9}, {?A, ?Z}, {?_, ?_}, {?a, ?z}]

  def word?(c), do: c in ?0..?9 or c in ?A..?Z or c in ?a..?z or c == ?_

  def perl(?d), do: [{?0, ?9}]
  def perl(?s), do: [{9, 10}, {12, 13}, {32, 32}]
  def perl(?w), do: word()
  def perl(?D), do: negate(perl(?d))
  def perl(?S), do: negate(perl(?s))
  def perl(?W), do: negate(perl(?w))

  def posix("^" <> name) do
    case posix(name) do
      {:ok, set} -> {:ok, negate(set)}
      :error -> :error
    end
  end

  def posix("alnum"), do: {:ok, [{?0, ?9}, {?A, ?Z}, {?a, ?z}]}
  def posix("alpha"), do: {:ok, [{?A, ?Z}, {?a, ?z}]}
  def posix("ascii"), do: {:ok, [{0, 127}]}
  def posix("blank"), do: {:ok, [{9, 9}, {32, 32}]}
  def posix("cntrl"), do: {:ok, [{0, 31}, {127, 127}]}
  def posix("digit"), do: {:ok, [{?0, ?9}]}
  def posix("graph"), do: {:ok, [{33, 126}]}
  def posix("lower"), do: {:ok, [{?a, ?z}]}
  def posix("print"), do: {:ok, [{32, 126}]}
  def posix("punct"), do: {:ok, [{33, 47}, {58, 64}, {91, 96}, {123, 126}]}
  def posix("space"), do: {:ok, [{9, 13}, {32, 32}]}
  def posix("upper"), do: {:ok, [{?A, ?Z}]}
  def posix("word"), do: {:ok, word()}
  def posix("xdigit"), do: {:ok, [{?0, ?9}, {?A, ?F}, {?a, ?f}]}
  def posix(_), do: :error

  def normalize(ranges), do: ranges |> Enum.sort() |> merge([])

  defp merge([{lo, hi}, {lo2, hi2} | t], acc) when lo2 <= hi + 1,
    do: merge([{lo, max(hi, hi2)} | t], acc)

  defp merge([r | t], acc), do: merge(t, [r | acc])
  defp merge([], acc), do: Enum.reverse(acc)

  def negate(set), do: neg(normalize(set), 0, [])

  defp neg([{lo, hi} | t], from, acc) do
    acc = if lo > from, do: [{from, lo - 1} | acc], else: acc
    neg(t, hi + 1, acc)
  end

  defp neg([], from, acc) do
    acc = if from <= @max, do: [{from, @max} | acc], else: acc
    Enum.reverse(acc)
  end

  def member?([{lo, hi} | t], c) do
    cond do
      c < lo -> false
      c <= hi -> true
      true -> member?(t, c)
    end
  end

  def member?([], _c), do: false

  @doc false
  # Adds the case variants of every member (simple one-to-one case mapping).
  def fold(set) do
    extra = Enum.flat_map(set, &fold_range/1)
    normalize(extra ++ set)
  end

  defp fold_range({lo, hi}) do
    ascii = overlap(lo, hi, ?a, ?z, -32) ++ overlap(lo, hi, ?A, ?Z, 32)
    nlo = max(lo, 128)

    if hi >= nlo and hi - nlo < @fold_limit do
      ascii ++ Enum.flat_map(nlo..hi, &fold_cp/1)
    else
      ascii
    end
  end

  defp overlap(lo, hi, a, z, delta) do
    l = max(lo, a)
    h = min(hi, z)
    if l <= h, do: [{l + delta, h + delta}], else: []
  end

  defp fold_cp(cp) when cp in 0xD800..0xDFFF, do: []

  defp fold_cp(cp) do
    s = <<cp::utf8>>
    for <<c::utf8>> <- [String.upcase(s), String.downcase(s)], c != cp, do: {c, c}
  end
end
