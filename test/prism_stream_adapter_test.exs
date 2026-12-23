defmodule Spectre.Prism.StreamAdapterTest do
  use ExUnit.Case, async: true

  alias Spectre.Inference.ProviderEvent
  alias Spectre.Prism.Adapter.SSE
  alias Spectre.Prism.StreamAdapter
  alias Spectre.Server

  defmodule App do
    use Spectre.Server, prompt_root: "test/fixtures/prompts"

    def init(test, ctx), do: {:ok, put_private(ctx, :test, test)}
    def handle_flow(_, _, ctx), do: generate(ctx, :answer, stream: true, preview: :auto)

    def handle_result(_, result, ctx) do
      send(get_private(ctx, :test), {:result, result})
      respond(ctx, "done")
    end
  end

  defmodule Agent do
    use Spectre.Agent, server: App
    router(strategies: [:regex], semantic_cache?: false)
    model(Spectre.Prism.Adapters.OpenAI, model: "fallback")
    use Spectre.Prism

    prism do
      level(:fast,
        model: {Spectre.Prism.Adapters.OpenAI, :complete_plan, model: "test-chat"},
        supports: [:text, :stream]
      )

      default(:fast)
    end

    flow :probe do
      on(:go, regex: ~r/./)
    end
  end

  @delta "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Caffè\"}}]}\r\n\r\n"
  @stop "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
  @usage "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2,\"total_tokens\":6}}\n\n"
  @done "data: [DONE]\n\n"

  test "all TCP split points, including UTF-8 fragments, preserve text and trailing usage" do
    stream = ": keepalive\n\n" <> @delta <> @stop <> @usage <> @done

    for offset <- 0..byte_size(stream) do
      <<head::binary-size(^offset), tail::binary>> = stream
      {:ok, state} = SSE.new([])
      assert {:ok, first, state} = SSE.feed(state, head)
      assert {:ok, last, _} = SSE.feed(state, tail)

      assert [
               %ProviderEvent{kind: :delta, payload: "Caffè"},
               %ProviderEvent{kind: :usage, usage: %{total_tokens: 6}},
               %ProviderEvent{
                 kind: :completed,
                 payload: %{text: "Caffè", usage: %{total_tokens: 6}}
               }
             ] = first ++ last
    end
  end

  test "hundreds of frames in one read become one delta and one cumulative usage event" do
    frames =
      for i <- 1..500 do
        packet = %{choices: [%{delta: %{content: "#{i} "}}], usage: %{completion_tokens: i}}
        "data: " <> Jason.encode!(packet) <> "\n\n"
      end

    text = Enum.map_join(1..500, &"#{&1} ")
    {:ok, state} = SSE.new([])
    assert {:ok, events, state} = SSE.feed(state, IO.iodata_to_binary(frames))

    assert [
             %{kind: :delta, payload: ^text, usage: %{output_tokens: 500}},
             %{kind: :usage, usage: %{output_tokens: 500}}
           ] = events

    assert {:ok, last, _} = SSE.feed(state, @stop <> @usage <> @done)
    assert %{kind: :completed, payload: %{text: ^text}} = List.last(last)
  end

  test "coalescing respects the output limit and keeps completion last" do
    {:ok, state} = SSE.new(max_output_bytes: byte_size("Caffè") * 2)
    assert {:error, :provider_stream_overflow} = SSE.feed(state, @delta <> @delta <> @delta)
    assert {:ok, events, _} = SSE.feed(state, @delta <> @usage <> @delta <> @stop <> @done)

    assert [
             %{kind: :delta, payload: "CaffèCaffè", usage: %{total_tokens: 6}},
             %{kind: :usage, usage: %{total_tokens: 6}},
             %{kind: :completed, payload: %{text: "CaffèCaffè"}}
           ] = events
  end

  test "refuses unsupported output, malformed usage and premature completion without leaking raw data" do
    {:ok, state} = SSE.new([])
    assert {:error, :invalid_provider_stream} = SSE.feed(state, "data: private\n\n")
    assert {:error, :incomplete_provider_stream} = SSE.feed(state, @delta <> @done)

    assert {:error, :invalid_provider_usage} =
             SSE.feed(state, String.replace(@usage, ":6", ":-1"))

    assert {:error, :unsupported_stream_tool} =
             SSE.feed(state, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{}]}}]}\n\n")

    assert {:error, :incomplete_provider_stream} =
             SSE.feed(state, String.replace(@stop, "stop", "length"))
  end

  test "conformance fixtures enforce transport and parser limits independently" do
    for {kind, key} <- [
          transport_chunk: :max_transport_chunk_bytes,
          parser_residual: :max_parser_residual_bytes
        ] do
      opts = [spectre_bounds: [{key, 8}]]
      {:ok, msg, state} = StreamAdapter.conformance_fixture(kind, "123456789", nil, opts)

      assert {:error, :provider_stream_overflow, ^state} =
               StreamAdapter.handle_transport(msg, state)

      assert {:ignore, ^state} = StreamAdapter.handle_transport(:unrelated, state)

      assert {:error, :incomplete_provider_stream, ^state} =
               StreamAdapter.handle_transport(
                 {Spectre.Prism.Adapter.StreamTransport, state.id, {:data, "", true}},
                 state
               )
    end
  end

  test "endpoint and credentials are validated before dispatch" do
    assert {:error, :invalid_stream_endpoint} =
             StreamAdapter.open(nil, model: "chat", base_url: "http://example.org")

    assert {:error, :invalid_http_url} =
             StreamAdapter.open(nil, model: "chat", base_url: "https://key@example.org")

    assert {:error, :missing_stream_api_key} =
             StreamAdapter.open(nil,
               model: "chat",
               base_url: "https://example.org",
               api_key_env: "PRISM_TEST_UNUSED_KEY_1337"
             )
  end

  test "Server receives a preview before the final HTTP chunk, followed by a metered completion" do
    {url, endpoint} = endpoint(:ok)
    server = start_server(url)
    assert {:ok, id} = Server.input(server, "go")
    assert_receive {:request, headers, body}, 5000
    assert headers =~ "POST /v1/chat/completions "
    refute String.contains?(String.downcase(headers), "authorization:")

    assert %{
             "stream" => true,
             "model" => "test-chat",
             "stream_options" => %{"include_usage" => true}
           } = Jason.decode!(body)

    assert_receive {Server, ^server, {:preview, ^id, _, "Caffè"}}, 5000
    refute_received {:result, _}
    send(endpoint.pid, :finish)
    assert_receive {:result, {:generated, %{inference: response}}}, 5000
    assert response.text == "Caffè"
    assert response.usage == %{input_tokens: 4, output_tokens: 2, total_tokens: 6}
    # Older supported cores return the adapter payload unchanged. The wire
    # assertion above verifies profile selection on every version.
    if Version.match?(Spectre.version(), ">= 0.5.3") do
      assert response.selection.level == :fast
      assert is_integer(response.latency_ms)
      assert %{total_tokens: 6} = Server.status(server).inference_usage
    end

    assert_receive {Server, ^server, {:response, ^id, "done", _}}, 5000
    assert :ok = Task.await(endpoint)
  end

  if Version.match?(Spectre.version(), ">= 0.5.3") do
    test "a batch already over budget cannot expose a preview" do
      {url, endpoint} = endpoint(:over_budget)
      server = start_server(url)
      assert {:ok, id} = Server.input(server, "go")
      assert_receive {:result, {:error, {:inference_budget_exceeded, :tokens}}}, 5000
      assert_receive {Server, ^server, {:response, ^id, "done", _}}, 5000
      refute_received {Server, ^server, {:preview, ^id, _, _}}
      assert %{total_tokens: 7} = Server.status(server).inference_usage
      assert :ok = Task.await(endpoint)
    end
  end

  test "the compact cancellation handle releases a stalled HTTP read" do
    {url, endpoint} = endpoint(:stall)

    descriptor = %Spectre.Inference.Descriptor{
      id: "request",
      purpose: :response_generation,
      modalities: [:text],
      constraints: %Spectre.Inference.Constraints{},
      plan: %Spectre.Prompt.Plan{}
    }

    assert {:ok, transport, %{}} =
             StreamAdapter.open(descriptor, model: "test-chat", base_url: url)

    pid = StreamAdapter.cleanup_state(transport)
    assert is_pid(pid)
    assert {:ok, _} = StreamAdapter.request_transport_item(transport)
    assert_receive {:request, _, _}, 5000
    assert :ok = StreamAdapter.cancel(pid, :interrupted)
    assert_receive {:DOWN, _, :process, ^pid, :killed}, 5000
    assert :ok = StreamAdapter.close(pid, :completed)
    assert :ok = Task.await(endpoint)
  end

  test "HTTP errors expose status only" do
    {url, endpoint} = endpoint(:error)
    server = start_server(url)
    assert {:ok, _} = Server.input(server, "go")
    assert_receive {:result, {:error, {:provider_http_status, 401}}}, 5000
    assert :ok = Task.await(endpoint)
  end

  defp start_server(url) do
    start_supervised!(
      {Server,
       agent: Agent,
       consumer: self(),
       init_arg: self(),
       stream_adapter: StreamAdapter,
       stream_adapter_opts: [base_url: url],
       inference_budget: [max_tokens: 6]}
    )
  end

  defp endpoint(mode) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    owner = self()

    task =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 10_000)
        :ok = :gen_tcp.close(listener)
        {headers, body} = read_request(socket, "")
        send(owner, {:request, headers, body})
        reply(socket, mode)
        :gen_tcp.close(socket)
      end)

    {"http://127.0.0.1:#{port}/v1", task}
  end

  defp read_request(socket, bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [headers, body] ->
        [_, size] = Regex.run(~r/content-length: *(\d+)/i, headers)
        remaining = String.to_integer(size) - byte_size(body)

        {:ok, tail} =
          if remaining > 0, do: :gen_tcp.recv(socket, remaining, 5000), else: {:ok, ""}

        {headers, body <> tail}

      [_] ->
        {:ok, chunk} = :gen_tcp.recv(socket, 0, 5000)
        read_request(socket, bytes <> chunk)
    end
  end

  defp reply(socket, :stall) do
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5000)
  end

  defp reply(socket, :error),
    do: :gen_tcp.send(socket, "HTTP/1.1 401 Unauthorized\r\nContent-Length: 7\r\n\r\nprivate")

  defp reply(socket, :over_budget) do
    data = String.replace(@usage, ":6", ":7") <> @delta <> @stop <> @usage <> @done

    :gen_tcp.send(socket, [
      "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ",
      Integer.to_string(byte_size(data)),
      "\r\n\r\n",
      data
    ])
  end

  defp reply(socket, :ok) do
    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
      )

    :ok = send_chunk(socket, @delta)

    receive do
      :finish ->
        :ok = send_chunk(socket, @stop <> @usage <> @done)
        :gen_tcp.send(socket, "0\r\n\r\n")
    after
      10_000 -> :timeout
    end
  end

  defp send_chunk(socket, chunk),
    do: :gen_tcp.send(socket, [Integer.to_string(byte_size(chunk), 16), "\r\n", chunk, "\r\n"])
end
