defmodule ObanWebUI.Router do
  @moduledoc """
  Router helpers to mount the ObanWebUI dashboard with a single macro call.

  ## Example

      defmodule MyAppWeb.Router do
        use MyAppWeb, :router
        import ObanWebUI.Router

        scope "/admin" do
          pipe_through :browser
          oban_ui "/oban", oban: MyApp.Oban
        end
      end
  """

  defmacro __using__(_opts) do
    quote do
      import ObanWebUI.Router,
        only: [oban_ui: 1, oban_ui: 2, oban_webui_dashboard: 1, oban_webui_dashboard: 2]
    end
  end

  @doc """
  Mount the ObanWebUI dashboard with a unique helper name.

  This is intended for side-by-side usage with `Oban.Web.Router`:

      oban_webui_dashboard "/oban-ui", oban: MyApp.Oban
  """
  defmacro oban_webui_dashboard(path, opts \\ []) do
    route_ast(path, opts, :oban_webui_dashboard)
  end

  @doc """
  Mount a LiveView dashboard route.

  ## Options

    * `:oban` - Oban instance name, defaults to `Oban`
    * `:as` - route helper name, defaults to macro name (`:oban_ui` or `:oban_webui_dashboard`)
    * `:live_session` - live session name, defaults to `:oban_web_ui`
    * `:page_size` - jobs per page, defaults to `25`
  """
  defmacro oban_ui(path, opts \\ []) do
    route_ast(path, opts, :oban_ui)
  end

  defp route_ast(path, opts, default_alias) do
    quote bind_quoted: [path: path, opts: opts, default_alias: default_alias] do
      live_session_name = Keyword.get(opts, :live_session, :oban_web_ui)
      route_alias = Keyword.get(opts, :as, default_alias)

      session = %{
        "oban_ui" => %{
          "oban_name" => Keyword.get(opts, :oban, Oban),
          "page_size" => Keyword.get(opts, :page_size, 25)
        }
      }

      scope alias: false do
        live_session live_session_name, session: session do
          live(path, ObanWebUI.Live.DashboardLive, :index, as: route_alias)
        end
      end
    end
  end
end
