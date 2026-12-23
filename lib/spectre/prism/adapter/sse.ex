defmodule Spectre.Prism.Adapter.SSE do
  @moduledoc false

  alias Spectre.Inference.ProviderEvent

  @separators ["\n\n", "\r\n\r\n", "\r\n\n", "\n\r\n"]
  @counters [
    {"prompt_tokens", :input_tokens},
    {"completion_tokens", :output_tokens},
    {"total_tokens", :total_tokens}
  ]

  def new(opts) do
    bounds = Keyword.get(opts, :spectre_bounds, [])
    chunk = Keyword.get(bounds, :max_transport_chunk_bytes, 256_000)
    residual = Keyword.get(bounds, :max_parser_residual_bytes, 256_000)
    output = Keyword.get(opts, :max_output_bytes, 1_000_000)

    if Enum.all?([chunk, residual, output], &(is_integer(&1) and &1 > 0)) do
      {:ok,
       %{
         chunk: chunk,
         residual: residual,
         remaining: output,
         buffer: "",
         text: [],
         usage: %{},
         finished: false
       }}
    else
      {:error, :invalid_stream_bounds}
    end
  end

  def feed(state, chunk) when byte_size(chunk) <= state.chunk,
    do: frames(state.buffer <> chunk, state, {[], false})

  def feed(_, _), do: {:error, :provider_stream_overflow}

  defp frames(bytes, state, events) do
    case :binary.split(bytes, @separators) do
      [tail] when byte_size(tail) <= state.residual ->
        {batch, state} = flush(state, events)
        {:ok, batch, %{state | buffer: :binary.copy(tail)}}

      [_] ->
        {:error, :provider_stream_overflow}

      [frame, rest] ->
        consume(data(frame), rest, state, events)
    end
  end

  defp data(frame) do
    frame
    |> :binary.split(["\r\n", "\n"], [:global])
    |> Enum.flat_map(fn
      "data: " <> value -> [value]
      "data:" <> value -> [value]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp consume("", rest, state, events), do: frames(rest, state, events)

  defp consume("[DONE]", rest, %{finished: true} = state, events) do
    if String.trim(rest) == "" do
      {batch, state} = flush(state, events)
      text = state.text |> Enum.reverse() |> IO.iodata_to_binary()
      terminal = ProviderEvent.completed(%{text: text, usage: state.usage})
      {:ok, batch ++ [terminal], %{state | buffer: "", text: []}}
    else
      {:error, :invalid_provider_terminal_order}
    end
  end

  defp consume("[DONE]", _, _, _), do: {:error, :incomplete_provider_stream}

  defp consume(json, rest, state, events) do
    with {:ok, %{"choices" => choices} = packet} <- Jason.decode(json),
         {:ok, state, events} <- choice(choices, state, events),
         {:ok, state, events} <- usage(packet["usage"], state, events) do
      frames(rest, state, events)
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_provider_stream}
    end
  end

  defp choice([], state, events), do: {:ok, state, events}

  defp choice([%{"delta" => delta} = choice], %{finished: false} = state, events)
       when is_map(delta) do
    cond do
      Map.get(choice, "index", 0) != 0 ->
        {:error, :unsupported_stream_choice}

      delta["tool_calls"] != nil or delta["function_call"] != nil ->
        {:error, :unsupported_stream_tool}

      choice["finish_reason"] not in [nil, "stop"] ->
        {:error, :incomplete_provider_stream}

      true ->
        append(delta["content"], %{state | finished: choice["finish_reason"] == "stop"}, events)
    end
  end

  defp choice(_, _, _), do: {:error, :invalid_provider_stream}

  defp append(text, state, events) when text in [nil, ""], do: {:ok, state, events}

  defp append(text, state, {fragments, reported?})
       when is_binary(text) and byte_size(text) <= state.remaining do
    {:ok, %{state | remaining: state.remaining - byte_size(text)},
     {[text | fragments], reported?}}
  end

  defp append(text, _, _) when is_binary(text), do: {:error, :provider_stream_overflow}
  defp append(_, _, _), do: {:error, :invalid_provider_stream}

  # Join fragments once per read. Attach cumulative counters to the delta
  # so the Server checks its budget before releasing any text from this batch.
  defp flush(state, {fragments, reported?}) do
    opts = if reported?, do: [usage: state.usage, usage_quality: :provider], else: []
    usage = if reported?, do: [ProviderEvent.new(:usage, opts)], else: []

    case fragments do
      [] ->
        {usage, state}

      _ ->
        text = fragments |> Enum.reverse() |> IO.iodata_to_binary()
        {[ProviderEvent.delta(text, opts) | usage], %{state | text: [text | state.text]}}
    end
  end

  defp usage(nil, state, events), do: {:ok, state, events}

  defp usage(raw, state, {fragments, _}) when is_map(raw) do
    values =
      for {source, key} <- @counters, Map.has_key?(raw, source), into: %{}, do: {key, raw[source]}

    if Enum.all?(values, fn {_, value} -> is_integer(value) and value >= 0 end) do
      counters = Map.merge(state.usage, values, fn _, old, new -> max(old, new) end)
      {:ok, %{state | usage: counters}, {fragments, true}}
    else
      {:error, :invalid_provider_usage}
    end
  end

  defp usage(_, _, _), do: {:error, :invalid_provider_usage}
end
