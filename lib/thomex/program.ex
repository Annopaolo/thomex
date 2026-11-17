defmodule Thomex.Program do
  @moduledoc false
  # Helpers shared by the two matching engines.
  #
  # The input alphabet (all of Unicode) is partitioned into a small number of
  # equivalence classes: two code points are in the same class when no
  # character instruction of the program can tell them apart. `bounds` is the
  # sorted tuple of the first code point of each class, so the class of a code
  # point is the index of the last bound that is <= the code point.

  alias Thomex.CharSet

  def class_of(cp, bounds), do: search(cp, bounds, 0, tuple_size(bounds) - 1)

  defp search(_cp, _bounds, lo, hi) when lo == hi, do: lo

  defp search(cp, bounds, lo, hi) do
    mid = div(lo + hi + 1, 2)

    if elem(bounds, mid) <= cp do
      search(cp, bounds, mid, hi)
    else
      search(cp, bounds, lo, mid - 1)
    end
  end

  # Byte width of a code point in UTF-8.
  def width(c) when c < 0x80, do: 1
  def width(c) when c < 0x800, do: 2
  def width(c) when c < 0x10000, do: 3
  def width(_), do: 4

  # Kind of the character that ends right before byte `offset`:
  # :bot (beginning of text) | :nl | :word | :other
  def prev_kind(_bin, 0), do: :bot

  def prev_kind(bin, offset) do
    c = :binary.at(bin, offset - 1)

    cond do
      c == ?\n -> :nl
      CharSet.word?(c) -> :word
      true -> :other
    end
  end

  # Zero-width assertions. `prev` is the kind of the previous character,
  # `next` the kind of the upcoming one (:eot at end of text).
  def assert?(:bot, prev, _next), do: prev == :bot
  def assert?(:bol, prev, _next), do: prev == :bot or prev == :nl
  def assert?(:eot, _prev, next), do: next == :eot
  def assert?(:eol, _prev, next), do: next == :eot or next == :nl
  def assert?(:wordb, prev, next), do: word_boundary?(prev, next)
  def assert?(:nwordb, prev, next), do: not word_boundary?(prev, next)

  # Exactly one side of the position is a word character.
  defp word_boundary?(:word, next), do: next != :word
  defp word_boundary?(_prev, next), do: next == :word
end
