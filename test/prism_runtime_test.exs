defmodule Spectre.Prism.RuntimeTest.Model do
  def complete(_prompt, opts) do
    model = Keyword.get(opts, :model, "unknown")
    if pid = Keyword.get(opts, :test_pid), do: send(pid, {:model_called, model, opts[:purpose]})

    cond do
      opts[:purpose] == :classifier and model == "small" -> {:ok, "CLASSIFIED"}
      opts[:purpose] == :classifier -> {:error, :unexpected_classifier_model}
      model == "reasoning-fails" -> {:error, :model_unavailable}
      true -> {:ok, "reply from #{model}"}
    end
  end
end

defmodule Spectre.Prism.RuntimeTest.Callbacks do
  use Spectre.Server, prompt_root: "test/fixtures/prompts"

  def init(test_pid, ctx), do: {:ok, put_private(ctx, :test_pid, test_pid)}

  def handle_flow({_flow, label}, _input, ctx) do
    send(get_private(ctx, :test_pid), {:route, label})
    generate(ctx, :answer, on_result: :answer)
  end

  def handle_flow(route, input, ctx), do: super(route, input, ctx)

  def handle_result(:answer, {:generated, response}, ctx) do
    send(get_private(ctx, :test_pid), {:selection, response.inference.selection})
    respond(ctx, response.text)
  end

  def handle_result(:answer, {:error, reason}, ctx) do
    send(get_private(ctx, :test_pid), {:generation_error, reason})
    ctx
  end

  def handle_result(tag, result, ctx), do: super(tag, result, ctx)
end

defmodule Spectre.Prism.RuntimeTest.Agent do
  use Spectre.Agent, server: Spectre.Prism.RuntimeTest.Callbacks

  model(Spectre.Prism.RuntimeTest.Model, model: "balanced")

  classifier(Spectre.Prism.RuntimeTest.Model,
    model: "legacy-classifier",
    llm_opts: [temperature: 0.0]
  )

  router(via: [:regex, :llm_classifier])

  use Spectre.Prism, max_attempts: 2

  prism do
    level(:fast,
      model: {Spectre.Prism.RuntimeTest.Model, :complete, model: "small"}
    )

    level(:balanced,
      model: :agent_default
    )

    level(:deep,
      model: {Spectre.Prism.RuntimeTest.Model, :complete, model: "reasoning"}
    )

    purpose(:route_classification, prefer: :fast)
    default(:balanced)
    selector(Spectre.Prism.Selector.Adaptive)
  end

  flow :fast, prism: [prefer: :fast] do
    on(:fast_question, regex: ~r/^fast$/)
  end

  flow :deep, prism: [prefer: :deep] do
    on(:deep_question, regex: ~r/^deep$/)
  end

  flow :classified do
    on(:CLASSIFIED)
  end
end

defmodule Spectre.Prism.RuntimeTest.FallbackAgent do
  use Spectre.Agent, server: Spectre.Prism.RuntimeTest.Callbacks
  model(Spectre.Prism.RuntimeTest.Model, model: "balanced")
  use Spectre.Prism, max_attempts: 2

  prism do
    level(:fast,
      model: {Spectre.Prism.RuntimeTest.Model, :complete, model: "small"}
    )

    level(:balanced,
      model: :agent_default
    )

    level(:deep,
      model: {Spectre.Prism.RuntimeTest.Model, :complete, model: "reasoning-fails"}
    )

    default(:balanced)
  end

  flow :fallback, prism: [prefer: :deep] do
    on(:fallback_question, regex: ~r/^fallback$/)
  end

  flow :strict_minimum, prism: [minimum: :deep] do
    on(:strict_question, regex: ~r/^strict$/)
  end
end

defmodule Spectre.Prism.RuntimeTest do
  use ExUnit.Case, async: true

  alias Spectre.Context
  alias Spectre.Inference.Request
  alias Spectre.Input
  alias Spectre.Prism.RuntimeTest.Agent
  alias Spectre.Prism.RuntimeTest.FallbackAgent
  alias Spectre.Prism.RuntimeTest.Model
  alias Spectre.Prism.Selector.Rules
  alias Spectre.Prompt.Plan
  alias Spectre.Server
  alias Spectre.State

  @callback_timeout 2_000

  test "each route selects its preferred inference level" do
    server = start_agent(Agent)

    assert {:ok, first} = Server.input(server, "fast")
    assert_receive {:selection, %{level: :fast, reason: :adaptive_preference}}, @callback_timeout
    assert_receive {:model_called, "small", _purpose}, @callback_timeout

    assert_receive {Server, ^server, {:response, ^first, "reply from small", _}},
                   @callback_timeout

    assert {:ok, second} = Server.input(server, "deep")
    assert_receive {:selection, %{level: :deep}}, @callback_timeout
    assert_receive {:model_called, "reasoning", _purpose}, @callback_timeout

    assert_receive {Server, ^server, {:response, ^second, "reply from reasoning", _}},
                   @callback_timeout
  end

  test "route classification and response generation receive separate selections" do
    assert {:ok, config} = Spectre.Prism.config(Agent)

    assert Enum.find(config.profiles, &(&1.id == :balanced)).model ==
             {Model, :complete, model: "balanced"}

    server = start_agent(Agent)
    assert {:ok, id} = Server.input(server, "not a regex")
    assert_receive {:route, :CLASSIFIED}, @callback_timeout
    assert_receive {:model_called, "balanced", _purpose}, @callback_timeout
    assert_receive {:selection, %{level: :balanced}}, @callback_timeout

    assert_receive {Server, ^server, {:response, ^id, "reply from balanced", _}},
                   @callback_timeout
  end

  test "a compatible provider failure falls back with a bounded second selection" do
    server = start_agent(FallbackAgent)
    assert {:ok, id} = Server.input(server, "fallback")
    assert_receive {:model_called, "reasoning-fails", _purpose}, @callback_timeout
    assert_receive {:model_called, "balanced", _purpose}, @callback_timeout
    assert_receive {:selection, %{level: :balanced, attempt: 2}}, @callback_timeout

    assert_receive {Server, ^server, {:response, ^id, "reply from balanced", _}},
                   @callback_timeout
  end

  test "intelligence minimum is never downgraded during fallback" do
    server = start_agent(FallbackAgent)
    assert {:ok, _id} = Server.input(server, "strict")
    assert_receive {:model_called, "reasoning-fails", _purpose}, @callback_timeout

    assert_receive {:generation_error, {:no_compatible_inference_profile, _constraints}},
                   @callback_timeout

    refute_receive {:model_called, "balanced", _purpose}, 50
  end

  defp start_agent(agent) do
    start_supervised!(
      {Server, agent: agent, consumer: self(), test_pid: self(), init_arg: self()}
    )
  end

  test "hard modality and privacy constraints fail clearly" do
    {:ok, config} = Spectre.Prism.config(Agent)
    {:ok, plan} = Plan.compose("audio", [], [:agent])

    request =
      Request.new(%{
        purpose: :multimodal_understanding,
        plan: plan,
        modalities: [:audio],
        constraints: [privacy: :local_only],
        metadata: %{agent_model: {Model, :complete, []}}
      })

    ctx = %Context{
      agent: Agent,
      input: Input.new(""),
      state: %State{}
    }

    assert {:error, {:no_compatible_inference_profile, constraints}} =
             Rules.select(
               request,
               config.profiles,
               ctx,
               config: config
             )

    assert constraints.privacy == :local_only
  end

  test "unknown flow levels fail at Agent compilation" do
    module = Module.concat(__MODULE__, "Unknown#{System.unique_integer([:positive])}")

    source = """
    defmodule #{inspect(module)} do
      use Spectre.Agent
      model Spectre.Prism.RuntimeTest.Model
      use Spectre.Prism

      prism do
        level :balanced, model: :agent_default
      end

      flow :invalid, prism: [minimum: :missing] do
        on :question, regex: ~r/question/ do
          ask "answer"
        end
      end
    end
    """

    assert_raise ArgumentError, ~r/unknown_level/, fn ->
      Code.compile_string(source)
    end
  end
end
