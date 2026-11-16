defmodule Thompson.Compiler do
  @moduledoc false
  # Compiles the parser's AST into a Thompson NFA, laid out as a tuple of
  # instructions indexed by program counter:
  #
  #   {:char, mask, next}    consume one character whose class is set in `mask`
  #   {:split, a, b}         unlabeled fork; `a` has priority over `b`
  #   {:save, slot, next}    record the current position in a capture slot
  #   {:assert, kind, next}  zero-width assertion
  #   :match                 accepting state
  #
  # `mask` is a tuple of booleans indexed by character class (see
  # Thompson.Program), so testing an input character against any instruction
  # is a single `elem/2`.

  alias Thompson.{CharSet, Program}

  def compile(ast, max_mem) do
    max_insts = max(div(max_mem, 64), 16)

    if size(ast) + 3 > max_insts do
      {:error, {:pattern_too_large, ~c"pattern too large - compile failed", ~c""}}
    else
      {code, pc} = emit({:group, 0, ast}, 0, %{})
      code = Map.put(code, pc, :match)
      {:ok, assemble(code, pc)}
    end
  end

  # True when every match must start at the beginning of the text.
  def anchored?({:assert, :bot}), do: true
  def anchored?({:cat, [h | _]}), do: anchored?(h)
  def anchored?({:group, _, node}), do: anchored?(node)
  def anchored?({:alt, nodes}), do: Enum.all?(nodes, &anchored?/1)
  def anchored?({:plus, node, _}), do: anchored?(node)
  def anchored?({:repeat, node, min, _, _}) when min >= 1, do: anchored?(node)
  def anchored?(_), do: false

  # -- size estimate (computed without expanding counted repetitions) ------

  defp size(:empty), do: 0
  defp size({:set, _}), do: 1
  defp size({:assert, _}), do: 1
  defp size({:cat, nodes}), do: nodes |> Enum.map(&size/1) |> Enum.sum()
  defp size({:alt, [node]}), do: size(node)
  defp size({:alt, [node | rest]}), do: 2 + size(node) + size({:alt, rest})
  defp size({:group, _, node}), do: size(node) + 2
  defp size({:star, node, _}), do: size(node) + 2
  defp size({:plus, node, _}), do: size(node) + 1
  defp size({:quest, node, _}), do: size(node) + 1
  defp size({:repeat, node, min, :infinity, _}), do: (min + 1) * size(node) + 2
  defp size({:repeat, node, min, max, _}), do: min * size(node) + (max - min) * (size(node) + 1)

  # -- code generation -----------------------------------------------------
  #
  # emit(node, pc, code) lays the node out starting at `pc` and returns
  # {code, end_pc}: the fragment's dangling arrows all point at `end_pc`, the
  # address of whatever is emitted next. This plays the role of the article's
  # fragment list + patch().

  defp emit(:empty, pc, code), do: {code, pc}
  defp emit({:set, set}, pc, code), do: {Map.put(code, pc, {:char, set, pc + 1}), pc + 1}
  defp emit({:assert, kind}, pc, code), do: {Map.put(code, pc, {:assert, kind, pc + 1}), pc + 1}

  defp emit({:cat, nodes}, pc, code) do
    Enum.reduce(nodes, {code, pc}, fn node, {code, pc} -> emit(node, pc, code) end)
  end

  defp emit({:alt, [node]}, pc, code), do: emit(node, pc, code)

  defp emit({:alt, [node | rest]}, pc, code) do
    {code, e1} = emit(node, pc + 1, code)
    {code, e2} = emit({:alt, rest}, e1 + 1, code)
    code = code |> Map.put(pc, {:split, pc + 1, e1 + 1}) |> Map.put(e1, {:jmp, e2})
    {code, e2}
  end

  defp emit({:group, index, node}, pc, code) do
    {code, e} = emit(node, pc + 1, code)

    code =
      code
      |> Map.put(pc, {:save, 2 * index, pc + 1})
      |> Map.put(e, {:save, 2 * index + 1, e + 1})

    {code, e + 1}
  end

  defp emit({:star, node, greedy}, pc, code) do
    {code, e} = emit(node, pc + 1, code)
    code = code |> Map.put(pc, split(pc + 1, e + 1, greedy)) |> Map.put(e, {:jmp, pc})
    {code, e + 1}
  end

  defp emit({:plus, node, greedy}, pc, code) do
    {code, e} = emit(node, pc, code)
    {Map.put(code, e, split(pc, e + 1, greedy)), e + 1}
  end

  defp emit({:quest, node, greedy}, pc, code) do
    {code, e} = emit(node, pc + 1, code)
    {Map.put(code, pc, split(pc + 1, e, greedy)), e}
  end

  defp emit({:repeat, node, min, max, greedy}, pc, code),
    do: emit(expand(node, min, max, greedy), pc, code)

  defp split(a, b, true), do: {:split, a, b}
  defp split(a, b, false), do: {:split, b, a}

  # x{n,} => n copies of x followed by x*;
  # x{n,m} => n copies of x followed by (x(x(...)?)?)? nested m-n deep.
  defp expand(node, min, :infinity, greedy),
    do: {:cat, List.duplicate(node, min) ++ [{:star, node, greedy}]}

  defp expand(node, min, max, greedy),
    do: {:cat, List.duplicate(node, min) ++ [optional(node, max - min, greedy)]}

  defp optional(_node, 0, _greedy), do: :empty

  defp optional(node, k, greedy),
    do: {:quest, {:cat, [node, optional(node, k - 1, greedy)]}, greedy}

  # -- assembly --------------------------------------------------------------

  defp assemble(code, match_pc) do
    insts = for pc <- 0..match_pc, do: Map.fetch!(code, pc)

    sets = for({:char, set, _} <- insts, do: set) |> Enum.uniq()
    kinds_used = for {:assert, kind, _} <- insts, do: kind
    has_line = Enum.any?(kinds_used, &(&1 in [:bol, :eol]))
    has_word = Enum.any?(kinds_used, &(&1 in [:wordb, :nwordb]))

    # Assertions must be able to tell newlines / word characters apart from
    # their neighbours, so those sets take part in the partition too.
    extra =
      if(has_line, do: [[{?\n, ?\n}]], else: []) ++ if(has_word, do: [CharSet.word()], else: [])

    bounds =
      for set <- sets ++ extra, {lo, hi} <- set, b <- [lo, hi + 1], b <= 0x10FFFF, do: b

    bounds = :lists.usort([0 | bounds])

    masks =
      Map.new(sets, fn set ->
        {set, bounds |> Enum.map(&CharSet.member?(set, &1)) |> List.to_tuple()}
      end)

    kinds =
      Enum.map(bounds, fn lo ->
        cond do
          has_line and lo == ?\n -> :nl
          has_word and CharSet.word?(lo) -> :word
          true -> :other
        end
      end)

    bounds_t = List.to_tuple(bounds)

    # Jumps are only scaffolding: every arrow is redirected to its final
    # target so the matchers never see a :jmp.
    insts =
      Enum.map(insts, fn
        {:char, set, next} -> {:char, Map.fetch!(masks, set), follow(code, next)}
        {:split, a, b} -> {:split, follow(code, a), follow(code, b)}
        {:save, slot, next} -> {:save, slot, follow(code, next)}
        {:assert, kind, next} -> {:assert, kind, follow(code, next)}
        {:jmp, target} -> {:jmp, follow(code, target)}
        :match -> :match
      end)

    %{
      insts: List.to_tuple(insts),
      match_pc: match_pc,
      bounds: bounds_t,
      nclass: tuple_size(bounds_t),
      kinds: List.to_tuple(kinds),
      ascii: List.to_tuple(for c <- 0..127, do: Program.class_of(c, bounds_t))
    }
  end

  defp follow(code, pc) do
    case code do
      %{^pc => {:jmp, target}} -> follow(code, target)
      _ -> pc
    end
  end
end
