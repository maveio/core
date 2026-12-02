defmodule MaveCore.Mistral do
  @moduledoc "Resolves Mistral API URLs for the configured inference region."

  @hosts %{
    global: "api.mistral.ai",
    eu: "api.eu.mistral.ai",
    us: "api.us.mistral.ai"
  }

  def url(path) do
    region = Application.get_env(:mave_core, :mistral_region, :global)
    "https://#{Map.fetch!(@hosts, region)}/v1/#{path}"
  end
end
