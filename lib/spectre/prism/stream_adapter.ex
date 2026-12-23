defmodule Spectre.Prism.StreamAdapter do
  @moduledoc """
  Pull-based text streaming for OpenAI-compatible Chat Completions endpoints.

  Set `stream_adapter: Spectre.Prism.StreamAdapter` on the Server and request
  `stream: true` in `generate/3`. Configure a chat-compatible OpenAI model.
  The selected model supplies its name and optional `:base_url`. For a custom
  endpoint, pass `stream_adapter_opts: [base_url: url, api_key_env: "MY_KEY"]`.
  Credentials are read when opening the request. Only the default endpoint
  implicitly selects `OPENAI_API_KEY`. Local loopback servers may use HTTP
  without credentials. Redirects are disabled.

  The adapter requests usage, emits cumulative token counters when reported
  and waits for the terminal SSE marker. It does not provide authoritative cost,
  tool calls, structured output, automatic retries or stream resumption.
  """
  @behaviour Spectre.Inference.StreamAdapter

  alias Spectre.Inference.ProviderEvent
  alias Spectre.Prism.Adapter.{HTTP, Prompt, SSE, StreamTransport}
  alias Spectre.Prism.Adapters.OpenAI

  @default_url "https://api.openai.com/v1"

  @impl true
  def capabilities(_, _), do: MapSet.new([:stream, :pull_transport])

  @impl true
  def open(descriptor, opts) do
    with {:ok, model, base} <- binding(opts[:model], opts[:base_url]),
         :ok <- validate_endpoint(base),
         {:ok, headers} <- headers(base, opts),
         {:ok, body} <- body(descriptor, model),
         {:ok, parser} <- SSE.new(opts),
         {:ok, handle} <- StreamTransport.open(base <> "/chat/completions", headers, body, opts) do
      {:ok, Map.put(handle, :parser, parser), %{}}
    end
  rescue
    _ -> {:error, :invalid_stream_configuration}
  end

  defp binding({module, function, config}, url)
       when function in [:complete, :complete_plan] and is_list(config) do
    base = url || config[:base_url] || if(module == OpenAI, do: @default_url)
    binding(config[:model], base)
  end

  defp binding(model, base) when is_binary(model) and model != "" and is_binary(base),
    do: {:ok, model, String.trim_trailing(base, "/")}

  defp binding(_, _), do: {:error, :invalid_stream_model}

  defp validate_endpoint(base) do
    with :ok <- HTTP.validate_url(base) do
      case URI.parse(base) do
        %URI{scheme: "https", query: nil} ->
          :ok

        %URI{scheme: "http", host: host, query: nil}
        when host in ["localhost", "127.0.0.1", "::1"] ->
          :ok

        _ ->
          {:error, :invalid_stream_endpoint}
      end
    end
  end

  defp headers(base, opts) do
    default = if base == @default_url, do: "OPENAI_API_KEY"
    accept = [{"accept", "text/event-stream"}]

    case Keyword.get(opts, :api_key_env, default) do
      nil ->
        {:ok, accept}

      name when is_binary(name) ->
        key = System.get_env(name)

        if is_binary(key) and key != "" and not String.contains?(key, ["\r", "\n"]) do
          {:ok, [{"authorization", "Bearer " <> key} | accept]}
        else
          {:error, :missing_stream_api_key}
        end

      _ ->
        {:error, :invalid_stream_api_key_env}
    end
  end

  defp body(%{plan: plan, constraints: constraints, modalities: [:text]}, model) do
    if Prompt.valid?(plan) and not constraints.structured_output? do
      messages = plan |> Prompt.parts() |> Prompt.messages()

      payload = %{
        model: model,
        messages: messages,
        stream: true,
        stream_options: %{include_usage: true}
      }

      limit = constraints.maximum_output_tokens
      payload = if limit, do: Map.put(payload, :max_completion_tokens, limit), else: payload
      {:ok, Jason.encode!(payload)}
    else
      {:error, :unsupported_stream_request}
    end
  end

  defp body(_, _), do: {:error, :unsupported_stream_request}

  @impl true
  def request_transport_item(state) do
    send(state.pid, {:next, state.id})
    {:ok, state}
  end

  @impl true
  def handle_transport({StreamTransport, id, {:data, chunk, done}}, %{id: id} = state) do
    with {:ok, events, parser} <- SSE.feed(state.parser, chunk),
         :ok <- complete_if_done(events, done) do
      {:ok, events, %{state | parser: parser}}
    else
      {:error, reason} -> {:error, reason, state}
    end
  end

  def handle_transport({StreamTransport, id, {:error, reason}}, %{id: id} = state),
    do: {:error, reason, state}

  def handle_transport({:DOWN, ref, :process, pid, _}, %{monitor: ref, pid: pid} = state),
    do: {:error, :provider_transport_error, state}

  def handle_transport(_, state), do: {:ignore, state}

  defp complete_if_done(_, false), do: :ok

  defp complete_if_done(events, true) do
    case List.last(events) do
      %ProviderEvent{kind: :completed} -> :ok
      _ -> {:error, :incomplete_provider_stream}
    end
  end

  if {:cleanup_state, 1} in Spectre.Inference.StreamAdapter.behaviour_info(:callbacks) do
    @impl true
  end

  def cleanup_state(state), do: state.pid

  @impl true
  def cancel(%{pid: pid}, reason), do: cancel(pid, reason)

  def cancel(pid, _) when is_pid(pid) do
    Process.exit(pid, :kill)
    :ok
  end

  if {:close, 2} in Spectre.Inference.StreamAdapter.behaviour_info(:callbacks) do
    @impl true
  end

  def close(handle, :completed), do: cancel(handle, :completed)

  @impl true
  def conformance_fixture(_, chunk, _, opts) do
    with {:ok, parser} <- SSE.new(opts) do
      id = make_ref()
      {:ok, {StreamTransport, id, {:data, chunk, false}}, %{id: id, parser: parser}}
    end
  end
end
