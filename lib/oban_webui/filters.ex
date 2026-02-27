defmodule ObanWebUI.Filters do
  @moduledoc false

  @states ~w(available scheduled executing retryable completed cancelled discarded)

  def states, do: @states

  def from_params(params, default_page_size \\ 25) do
    %{
      state: parse_state(Map.get(params, "state")),
      queue: normalize_text(Map.get(params, "queue")),
      worker: normalize_text(Map.get(params, "worker")),
      search: normalize_text(Map.get(params, "search")),
      page: parse_positive_integer(Map.get(params, "page"), 1),
      page_size: parse_positive_integer(Map.get(params, "page_size"), default_page_size)
    }
  end

  def to_params(filters) do
    filters
    |> Enum.reduce(%{}, fn
      {_key, nil}, acc ->
        acc

      {_key, ""}, acc ->
        acc

      {key, value}, acc when is_atom(key) and is_integer(value) ->
        Map.put(acc, Atom.to_string(key), Integer.to_string(value))

      {key, value}, acc when is_atom(key) ->
        Map.put(acc, Atom.to_string(key), value)

      _, acc ->
        acc
    end)
  end

  defp parse_state(nil), do: "all"
  defp parse_state("all"), do: "all"

  defp parse_state(state) when state in @states, do: state
  defp parse_state(_), do: "all"

  defp parse_positive_integer(value, _fallback) when is_integer(value) and value > 0, do: value

  defp parse_positive_integer(value, fallback) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> fallback
    end
  end

  defp parse_positive_integer(_, fallback), do: fallback

  defp normalize_text(nil), do: nil

  defp normalize_text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      cleaned -> cleaned
    end
  end

  defp normalize_text(_), do: nil
end
