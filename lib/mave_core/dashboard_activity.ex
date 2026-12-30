defmodule MaveCore.DashboardActivity do
  @moduledoc """
  Tells a host application about selected actions in the signed-in dashboard.

  Core stores and sends nothing itself. A host can configure a module that
  implements this behaviour:

      config :mave_core, :dashboard_activity_recorder, MyApp.DashboardActivity

  The user and space come from the authenticated LiveView session, never from
  the browser's message. A deployment that grants dashboard access to people who
  are not members of the space should check membership itself if that matters.
  Without a recorder nothing happens, and a failing recorder never interrupts
  the user's action.
  """

  require Logger

  alias MaveCore.Accounts.User
  alias MaveCore.Spaces.Space

  @type kind :: :embed_code_copied

  @callback record(kind(), %User{}, %Space{}) :: term()

  @kinds [:embed_code_copied]

  def record(kind, %User{} = user, %Space{} = space) when kind in @kinds do
    if recorder = Application.get_env(:mave_core, :dashboard_activity_recorder) do
      recorder.record(kind, user, space)
    end

    :ok
  rescue
    _ -> recorder_failed()
  catch
    _, _ -> recorder_failed()
  end

  def record(_kind, _user, _space), do: :ok

  defp recorder_failed do
    Logger.warning("Dashboard activity recorder failed")
    :ok
  end
end
