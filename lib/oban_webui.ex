defmodule ObanWebUI do
  @moduledoc """
  Open source LiveView dashboard for inspecting and controlling Oban jobs.

  ## Features

    * Tailwind-based dashboard with job states summary
    * Filter/search by state, queue, worker and payload text
    * Job actions: retry, cancel and delete
    * Queue actions: pause and resume

  ## Router integration

      defmodule MyAppWeb.Router do
        use MyAppWeb, :router
        import ObanWebUI.Router

        scope "/admin" do
          pipe_through :browser
          oban_ui "/jobs", oban: MyApp.Oban
        end
      end
  """
end
