defmodule Spectre.Prism.Adapter.StreamTransport do
  @moduledoc false

  # A passive connection has one socket owner. It waits for a new credit
  # before every read. Closing that process also releases a blocked socket.
  def open(url, headers, body, opts) do
    connect_timeout = Keyword.get(opts, :connect_timeout, 10_000)
    timeout = Keyword.get(opts, :http_timeout, 60_000)
    owner = self()
    id = make_ref()

    if Enum.all?([timeout, connect_timeout], &(is_integer(&1) and &1 > 0)) do
      {pid, monitor} =
        spawn_monitor(fn ->
          ref = Process.monitor(owner)
          run({owner, id, ref}, URI.parse(url), headers, body, connect_timeout, timeout)
        end)

      {:ok, %{pid: pid, monitor: monitor, id: id}}
    else
      {:error, :invalid_stream_timeout}
    end
  end

  defp run(client, url, headers, body, connect_timeout, timeout) do
    scheme = if url.scheme == "https", do: :https, else: :http
    opts = [mode: :passive, protocols: [:http1], transport_opts: [timeout: connect_timeout]]
    headers = [{"content-type", "application/json"} | headers]

    with {:ok, conn} <- Mint.HTTP.connect(scheme, url.host, url.port, opts),
         {:ok, conn, _} <- Mint.HTTP.request(conn, "POST", url.path, headers, body) do
      loop(client, conn, timeout)
    else
      _ -> deliver(client, {:error, :provider_transport_error})
    end
  catch
    _, _ -> deliver(client, {:error, :provider_transport_error})
  end

  defp loop({owner, id, ref} = client, conn, timeout) do
    receive do
      {:DOWN, ^ref, :process, ^owner, _} ->
        :ok

      {:next, ^id} ->
        case Mint.HTTP.recv(conn, 0, timeout) do
          {:ok, next, responses} ->
            result = item(responses)
            deliver(client, result)
            if match?({:data, _, false}, result), do: loop(client, next, timeout)

          {:error, _, _, _} ->
            deliver(client, {:error, :provider_transport_error})
        end
    after
      timeout -> deliver(client, {:error, :provider_stall_timeout})
    end
  end

  defp item(responses) do
    case Enum.find(responses, &match?({:status, _, status} when status != 200, &1)) do
      {:status, _, status} ->
        {:error, {:provider_http_status, status}}

      nil ->
        data = for {:data, _, bytes} <- responses, do: bytes
        done = Enum.any?(responses, &match?({:done, _}, &1))
        {:data, IO.iodata_to_binary(data), done}
    end
  end

  defp deliver({owner, id, _}, result), do: send(owner, {__MODULE__, id, result})
end
