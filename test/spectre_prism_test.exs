defmodule Spectre.Prism.StackContractTest.OpenRouter do
  @moduledoc false

  def complete(_prompt, opts) do
    {:ok, "reply from #{Keyword.fetch!(opts, :model)}"}
  end
end

defmodule Spectre.Prism.StackContractTest.Stack do
  @moduledoc false

  use Spectre.Stack, id: :prism_contract

  install Spectre.Prism, max_attempts: 3 do
    provider(:openrouter, Spectre.Prism.StackContractTest.OpenRouter)
    model(:fast, id: "small-model")
    model(:reasoning, id: "reasoning-model")
    purpose(:route_classification, prefer: :fast)
    default(:fast)
    selector(Spectre.Prism.Selector.Rules)
  end
end

defmodule Spectre.Prism.StackContractTest.Callbacks do
  @moduledoc false

  use Spectre.Server,
    tools: Spectre.Prism.StackContractTest.Stack,
    prompt_root: "test/fixtures/prompts"

  def handle_flow({:run_contract, :RUN}, _input, ctx),
    do: generate(ctx, :answer, on_result: :answer)

  def handle_result(:answer, {:generated, response}, ctx),
    do: respond(ctx, response.text)

  def handle_result(tag, result, ctx), do: super(tag, result, ctx)
end

defmodule Spectre.Prism.StackContractTest.Agent do
  @moduledoc false

  use Spectre.Agent,
    stack: Spectre.Prism.StackContractTest.Stack,
    server: Spectre.Prism.StackContractTest.Callbacks

  router(via: [:regex], semantic_cache?: false, classification_log?: false)

  flow :run_contract do
    on(:RUN, regex: ~r/^run$/i)
  end
end

defmodule Spectre.Prism.StackContractTest do
  use ExUnit.Case, async: true

  alias Spectre.Context
  alias Spectre.Inference.Request
  alias Spectre.Input
  alias Spectre.Prism.StackContractTest.Agent
  alias Spectre.Prism.StackContractTest.OpenRouter
  alias Spectre.Prism.StackContractTest.Stack
  alias Spectre.Prompt.Plan
  alias Spectre.Server
  alias Spectre.Stack.Contract.V1
  alias Spectre.Stack.Definition
  alias Spectre.Stack.Runtime

  test "publishes a compatible V1 manifest with the Prism binding" do
    assert {:ok, package} = V1.verify_installable(Spectre.Prism)

    assert package.id == :prism
    assert package.version == "0.1.2"
    assert package.contract == 1
    assert package.spectre == "~> 0.4.2 or ~> 0.5.0"
    assert package.dsl == Spectre.Prism
    assert package.provides == [{:service, :prism}]
    assert package.operations == []
    assert package.actions == []
    assert package.resources == []
    assert package.agent_extensions == [Spectre.Prism.Extension]
  end

  test "compiles providers and models inside a real Stack" do
    assert {:ok, installation} = Definition.installation(Stack, :prism)

    assert installation.config == %{
             options: [max_attempts: 3],
             providers: [
               {:openrouter, Spectre.Prism.StackContractTest.OpenRouter}
             ],
             models: [
               {:fast, [id: "small-model"]},
               {:reasoning, [id: "reasoning-model"]}
             ],
             levels: [],
             purposes: [route_classification: [prefer: :fast]],
             default: :fast,
             selector: Spectre.Prism.Selector.Rules
           }

    assert Stack.__spectre_stack_manifest__() == Definition.manifest(Stack)
  end

  test "selecting the Stack activates executable Prism profiles without use Prism" do
    assert {:ok, mount} = Spectre.Extension.fetch(Agent, :prism)
    assert mount.module == Spectre.Prism.Extension

    assert {:ok, config} = Spectre.Prism.config(Agent)
    assert config.default == :fast
    assert config.max_attempts == 3
    assert config.selector == {Spectre.Prism.Selector.Rules, []}
    assert config.purposes.route_classification == [prefer: :fast]

    assert Enum.map(config.profiles, & &1.id) == [:fast, :reasoning]

    assert Enum.at(config.profiles, 0).model ==
             {OpenRouter, :complete, model: "small-model"}

    assert Agent.__spectre_definition__().config[:prism] == config

    assert {:ok, plan} = Plan.compose("classify", [], [:agent])

    request =
      Request.new(
        purpose: :route_classification,
        plan: plan
      )

    context = %Context{
      agent: Agent,
      input: Input.new("classify"),
      state: %Spectre.State{}
    }

    assert {:ok, selection} = Spectre.Prism.select(Agent, request, context)
    assert selection.level == :fast

    assert selection.model ==
             {Spectre.Prism.StackContractTest.OpenRouter, :complete, model: "small-model"}
  end

  test "rejects duplicate provider and model identifiers independently" do
    duplicate_provider =
      quote do
        provider(:openrouter, FirstProvider)
        provider(:openrouter, SecondProvider)
      end

    duplicate_model =
      quote do
        model(:fast, id: "first")
        model(:fast, id: "second")
      end

    assert {:error, {:duplicate_prism_provider, :openrouter}} =
             Spectre.Prism.compile([], duplicate_provider, __ENV__)

    assert {:error, {:duplicate_prism_model, :fast}} =
             Spectre.Prism.compile([], duplicate_model, __ENV__)
  end

  test "provider accepts an adapter module with optional parameters" do
    declaration =
      quote do
        provider(
          :openai,
          Spectre.Prism.Adapters.OpenAI,
          classifier: false,
          embedding: false,
          base_url: "https://gateway.example/v1"
        )
      end

    assert {:ok, config} = Spectre.Prism.compile([], declaration, __ENV__)

    assert config.providers == [
             openai:
               {Spectre.Prism.Adapters.OpenAI,
                [
                  classifier: false,
                  embedding: false,
                  base_url: "https://gateway.example/v1"
                ]}
           ]
  end

  test "keeps SDK clients caller-owned while resolving the Prism service" do
    assert {:ok, []} = Runtime.child_specs(Stack)

    assert {:ok, ref} = Definition.resolve(Stack, :service, :prism)
    assert ref.package == :prism
  end

  test "one AgentServer answers independent interactions using the installed Prism profile" do
    server = start_supervised!({Server, agent: Agent, consumer: self()})

    assert {:ok, first} = Server.input(server, "run")
    assert {:ok, second} = Server.input(server, "run")
    refute first == second

    assert_receive {Server, ^server, {:response, ^first, "reply from small-model", _}}, 2_000
    assert_receive {Server, ^server, {:response, ^second, "reply from small-model", _}}, 2_000
  end
end
