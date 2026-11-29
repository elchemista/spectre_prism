defmodule Spectre.Prism do
  @moduledoc """
  Per-inference capability routing for Spectre core 0.4 Agents.

  Install Prism in a `Spectre.Stack` to configure providers and profiles,
  select that Stack on the Agent, and declare
  `use Spectre.Server, tools: MyApp.AI` on its Server. The installation's
  `tools/1` descriptor generates the private `prism/3` helper; it is not
  imported from this module.

  The helper selects a profile and returns a portable summary through
  `handle_result/3`. It does not call a model or pin the next generation.
  Generation independently selects a profile using its actual prompt and
  constraints. Classification and embedding may use different profiles or
  application-provided adapters.

  Stack configuration and the direct adapter APIs remain available. Agent-local
  `use Spectre.Prism` is retained as a compatibility extension. Start with the
  README's Stack/Agent/Server example for the current integration.

  Default profile selection is cognitive work, not a request for end-user
  consent on each computation. The host still declares any governed disclosure
  or resource boundary. See the
  [Governed Act Model](https://spectre.guide/en/governed-act-model).
  """

  alias Spectre.Inference.Selection
  alias Spectre.Stack.DSL

  @version "0.1.1"

  use Spectre.Stack.Installable,
    id: :prism,
    version: @version,
    contract: 1,
    spectre: "~> 0.4.2 or ~> 0.5.0",
    provides: [{:service, :prism}],
    agent_extensions: [Spectre.Prism.Extension],
    dsl: __MODULE__

  @doc """
  Returns the Prism package version.
  """
  @spec version() :: String.t()
  def version, do: @version

  @impl Spectre.Stack.Installable
  def tools(_config) do
    %{
      prism: %{
        contract: 1,
        adapter: Spectre.Prism.ServerTool,
        default: :select,
        operations: %{select: %{path: :cognitive, retry: :safe, max_bytes: 1_048_576}}
      }
    }
  end

  defmacro __using__(opts) do
    quote do
      import Spectre.Prism,
        only: [
          prism: 1,
          provider: 1,
          provider: 2,
          provider: 3,
          level: 2,
          purpose: 2,
          default: 1,
          selector: 1,
          selector: 2
        ]

      Spectre.Extension.register!(
        __MODULE__,
        Spectre.Prism.Extension,
        unquote(opts)
      )
    end
  end

  @doc """
  Groups cognitive profile declarations on an Agent.
  """
  defmacro prism(do: block), do: block

  @doc """
  Declares a bundled provider using its provider identifier.

  For example, `provider :anthropic` resolves to the bundled Claude adapter.
  Aliases such as `:claude`, `:google`, and `:grok` are also accepted.
  """
  defmacro provider(id) do
    id = expand_value(id, __CALLER__)

    case Spectre.Prism.Adapters.fetch(id) do
      {:ok, adapter} ->
        declaration = {id, adapter}

        quote do
          @spectre_prism_providers unquote(Macro.escape(declaration))
        end

      {:error, reason} ->
        raise ArgumentError, "invalid bundled Prism provider: #{inspect(reason)}"
    end
  end

  @doc """
  Declares a provider adapter on an Agent-local Prism configuration.

  The adapter module implements `Spectre.Prism.Adapter`. Optional provider
  parameters are merged into every model, classifier, and embedding call.
  """
  defmacro provider(id, adapter, opts \\ []) do
    id = expand_value(id, __CALLER__)
    adapter = expand_value(adapter, __CALLER__)
    opts = expand_value(opts, __CALLER__)

    declaration =
      if is_list(adapter) and Keyword.keyword?(adapter) and opts == [] do
        case Spectre.Prism.Adapters.fetch(id) do
          {:ok, bundled_adapter} ->
            {id, bundled_adapter, adapter}

          {:error, reason} ->
            raise ArgumentError, "invalid bundled Prism provider: #{inspect(reason)}"
        end
      else
        {id, adapter, opts}
      end

    quote do
      @spectre_prism_providers unquote(Macro.escape(declaration))
    end
  end

  @doc """
  Declares one semantic capability level.
  """
  defmacro level(id, opts) do
    id = expand_value(id, __CALLER__)
    opts = expand_value(opts, __CALLER__)
    declaration = {id, opts}

    quote do
      @spectre_prism_levels unquote(Macro.escape(declaration))
    end
  end

  @doc """
  Associates a purpose with level constraints or preferences.
  """
  defmacro purpose(id, opts) do
    id = expand_value(id, __CALLER__)
    opts = expand_value(opts, __CALLER__)
    declaration = {id, opts}

    quote do
      @spectre_prism_purposes unquote(Macro.escape(declaration))
    end
  end

  @doc """
  Selects the default semantic level.
  """
  defmacro default(level) do
    level = expand_value(level, __CALLER__)

    quote do
      @spectre_prism_default unquote(Macro.escape(level))
    end
  end

  @doc """
  Configures the selector implementation.
  """
  defmacro selector(module, opts \\ []) do
    module = Macro.expand(module, __CALLER__)
    opts = expand_value(opts, __CALLER__)

    quote do
      @spectre_prism_selector {unquote(module), unquote(Macro.escape(opts))}
    end
  end

  @doc """
  Returns an Agent's compiled Prism configuration.
  """
  @spec config(module()) :: {:ok, Spectre.Prism.Config.t()} | {:error, term()}
  def config(agent) when is_atom(agent) do
    with {:ok, mount} <- Spectre.Extension.fetch(agent, :prism),
         %Spectre.Prism.Config{} = config <- mount.compiled do
      {:ok, config}
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_prism_configuration}
    end
  end

  @doc """
  Runs only the configured selection step for introspection or rehearsal.
  """
  @spec select(module(), Spectre.Inference.Request.t(), Spectre.Context.t()) ::
          {:ok, Spectre.Inference.Selection.t()} | {:error, term()}
  def select(agent, request, ctx) do
    with {:ok, config} <- config(agent) do
      {selector, opts} = config.selector

      selector
      |> call_selector(request, config.profiles, ctx, Keyword.put(opts, :config, config))
      |> normalize_selection()
    end
  end

  @spec call_selector(module(), term(), list(), term(), keyword()) :: term()
  defp call_selector(selector, request, profiles, ctx, opts) do
    if Code.ensure_loaded?(selector) and function_exported?(selector, :select, 4) do
      selector.select(request, profiles, ctx, opts)
    else
      {:error, {:invalid_prism_selector, selector}}
    end
  rescue
    exception ->
      {:error, {:prism_selector_failed, exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {:prism_selector_failed, kind, reason}}
  end

  @spec normalize_selection(term()) ::
          {:ok, Spectre.Inference.Selection.t()} | {:error, term()}
  defp normalize_selection({:ok, selection}) do
    {:ok, Selection.new(selection)}
  rescue
    exception ->
      {:error, {:invalid_prism_selection, exception.__struct__, Exception.message(exception)}}
  end

  defp normalize_selection({:error, _reason} = error), do: error
  defp normalize_selection(other), do: {:error, {:invalid_prism_selector_result, other}}

  @impl Spectre.Stack.Installable
  def compile(opts, block, caller) do
    declarations =
      DSL.compile!(block, caller,
        provider: [1, 2, 3],
        model: 2,
        level: 2,
        purpose: 2,
        default: 1,
        selector: [1, 2]
      )

    models = select(declarations, :model)
    levels = select(declarations, :level)
    purposes = select(declarations, :purpose)

    with {:ok, providers} <- select_providers(declarations),
         :ok <- unique_ids(providers, :provider),
         :ok <- unique_ids(models, :model),
         :ok <- unique_ids(levels, :level),
         :ok <- unique_profile_ids(models, levels),
         {:ok, default} <- singleton(declarations, :default),
         {:ok, selector} <- selector_declaration(declarations) do
      {:ok,
       %{
         options: opts,
         providers: providers,
         models: models,
         levels: levels,
         purposes: purposes,
         default: default,
         selector: selector
       }}
    end
  end

  @spec select([{atom(), [term()]}], atom()) :: [{term(), term()}]
  defp select(declarations, kind) do
    for {^kind, [id, configuration]} <- declarations,
        do: {id, configuration}
  end

  @spec select_providers([{atom(), [term()]}]) ::
          {:ok, [{term(), term()}]} | {:error, term()}
  defp select_providers(declarations) do
    declarations
    |> Enum.reduce_while({:ok, []}, fn
      {:provider, args}, {:ok, providers} ->
        case provider_entry(args) do
          {:ok, provider} -> {:cont, {:ok, [provider | providers]}}
          {:error, _reason} = error -> {:halt, error}
        end

      _declaration, accumulator ->
        {:cont, accumulator}
    end)
    |> case do
      {:ok, providers} -> {:ok, Enum.reverse(providers)}
      {:error, _reason} = error -> error
    end
  end

  @spec provider_entry([term()]) :: {:ok, {term(), term()}} | {:error, term()}
  defp provider_entry([id]) do
    with {:ok, adapter} <- Spectre.Prism.Adapters.fetch(id) do
      {:ok, {id, adapter}}
    end
  end

  defp provider_entry([id, configuration]) do
    if is_list(configuration) and Keyword.keyword?(configuration) do
      with {:ok, adapter} <- Spectre.Prism.Adapters.fetch(id) do
        {:ok, {id, {adapter, configuration}}}
      end
    else
      {:ok, {id, configuration}}
    end
  end

  defp provider_entry([id, adapter, provider_opts]),
    do: {:ok, {id, {adapter, provider_opts}}}

  @spec unique_ids([{term(), term()}], atom()) :: :ok | {:error, term()}
  defp unique_ids(entries, kind) do
    case duplicate_id(entries) do
      :none -> :ok
      {:duplicate, id} -> {:error, {duplicate_reason(kind), id}}
    end
  end

  @spec duplicate_reason(atom()) :: atom()
  defp duplicate_reason(:provider), do: :duplicate_prism_provider
  defp duplicate_reason(:model), do: :duplicate_prism_model
  defp duplicate_reason(:level), do: :duplicate_prism_level

  @spec unique_profile_ids([{term(), term()}], [{term(), term()}]) :: :ok | {:error, term()}
  defp unique_profile_ids(models, levels) do
    case MapSet.intersection(
           MapSet.new(models, &elem(&1, 0)),
           MapSet.new(levels, &elem(&1, 0))
         )
         |> MapSet.to_list() do
      [] -> :ok
      [id | _rest] -> {:error, {:duplicate_prism_profile, id}}
    end
  end

  @spec singleton([{atom(), [term()]}], atom()) :: {:ok, term() | nil} | {:error, term()}
  defp singleton(declarations, kind) do
    case for({^kind, [value]} <- declarations, do: value) do
      [] -> {:ok, nil}
      [value] -> {:ok, value}
      _values -> {:error, {:duplicate_prism_declaration, kind}}
    end
  end

  @spec selector_declaration([{atom(), [term()]}]) ::
          {:ok, module() | {module(), keyword()} | nil} | {:error, term()}
  defp selector_declaration(declarations) do
    case for({:selector, args} <- declarations, do: args) do
      [] -> {:ok, nil}
      [[module]] -> {:ok, module}
      [[module, selector_opts]] -> {:ok, {module, selector_opts}}
      _values -> {:error, {:duplicate_prism_declaration, :selector}}
    end
  end

  @spec duplicate_id([{term(), term()}]) :: :none | {:duplicate, term()}
  defp duplicate_id(entries) do
    entries
    |> Enum.reduce_while(MapSet.new(), fn {id, _configuration}, seen ->
      if MapSet.member?(seen, id),
        do: {:halt, id},
        else: {:cont, MapSet.put(seen, id)}
    end)
    |> case do
      %MapSet{} -> :none
      id -> {:duplicate, id}
    end
  end

  @spec expand_value(Macro.t(), Macro.Env.t()) :: term()
  defp expand_value(value, caller) do
    expanded = Macro.prewalk(value, &Macro.expand(&1, caller))
    {value, _binding} = Code.eval_quoted(expanded, [], caller)
    value
  end
end
