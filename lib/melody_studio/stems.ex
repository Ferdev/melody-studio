defmodule MelodyStudio.Stems do
  @moduledoc """
  Generates audio stems with a hosted AI music model. The provider is a module
  that implements this behaviour, so it can be swapped:

      config :melody_studio, MelodyStudio.Stems, provider: MelodyStudio.Stems.Replicate
  """

  @type request :: %{
          prompt: String.t(),
          duration: pos_integer(),
          melody_audio: binary() | nil
        }

  @doc "Starts a generation and returns the id of the remote job."
  @callback start(request()) :: {:ok, String.t()} | {:error, term()}

  @doc "Reads the state of a remote job."
  @callback status(String.t()) ::
              :processing | {:succeeded, String.t()} | {:failed, String.t()} | {:error, term()}

  @doc "Downloads the finished audio file."
  @callback download(String.t()) :: {:ok, binary()} | {:error, term()}

  @callback configured?() :: boolean()

  @callback prompt_guidance() :: String.t()
  @doc "Providers with an upload step call the function just before submitting the prompt."
  @callback start(request(), (-> :ok | {:error, term()})) :: {:ok, String.t()} | {:error, term()}
  @optional_callbacks prompt_guidance: 0, start: 2

  def prompt_guidance do
    module = provider()

    if Code.ensure_loaded?(module) and function_exported?(module, :prompt_guidance, 0),
      do: module.prompt_guidance(),
      else: "Write a concise music generation prompt."
  end

  def provider do
    Application.get_env(:melody_studio, __MODULE__, [])
    |> Keyword.get(:provider, MelodyStudio.Stems.Replicate)
  end

  def configured?, do: provider().configured?()
  def start(request), do: provider().start(request)

  def start(request, before_submit) do
    module = provider()

    if Code.ensure_loaded?(module) and function_exported?(module, :start, 2) do
      module.start(request, before_submit)
    else
      with :ok <- before_submit.(), do: module.start(request)
    end
  end

  def status(id), do: provider().status(id)
  def download(url), do: provider().download(url)

  @doc "The longest stem, in seconds, that the provider makes."
  def max_duration do
    Application.get_env(:melody_studio, __MODULE__, []) |> Keyword.get(:max_duration, 30)
  end
end
