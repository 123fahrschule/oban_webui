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
        only: [
          oban_ui: 1,
          oban_ui: 2,
          oban_webui_dashboard: 1,
          oban_webui_dashboard: 2,
          oban_webui_cognit_dashboard: 1,
          oban_webui_cognit_dashboard: 2,
          oban_webui_live_route: 1,
          oban_webui_live_route: 2
        ]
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
  Mount the Cognit-based dashboard in its own LiveView session.

  Use `:root_layout`, `:layout` and `:on_mount` to match the host application's
  authenticated area while keeping this dashboard mounted from the host router:

      oban_webui_cognit_dashboard "/jobs",
        oban: MyApp.Oban,
        root_layout: {MyAppWeb.Layouts, :root},
        layout: {MyAppWeb.Layouts, :app},
        on_mount: MyAppWeb.UserAuth
  """
  defmacro oban_webui_cognit_dashboard(path, opts \\ []) do
    route_ast(path, opts, :oban_webui_cognit_dashboard, ObanWebUI.Live.CognitDashboardLive)
  end

  @doc """
  Define only the Cognit dashboard LiveView route.

  This is intended for use inside an existing `live_session`. In that mode,
  pass the Oban configuration through the surrounding `live_session` session:

      live_session :admin,
        session: %{"oban_ui" => %{"oban_name" => MyApp.Oban, "page_size" => 50}} do
        oban_webui_live_route "/jobs"
      end
  """
  defmacro oban_webui_live_route(path, opts \\ []) do
    quote bind_quoted: [path: path, opts: opts] do
      route_alias = Keyword.get(opts, :as, :oban_webui_cognit_dashboard)

      scope alias: false do
        live(path, ObanWebUI.Live.CognitDashboardLive, :index, as: route_alias)
      end
    end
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

  defp route_ast(path, opts, default_alias, live_view \\ ObanWebUI.Live.DashboardLive) do
    quote bind_quoted: [
            path: path,
            opts: opts,
            default_alias: default_alias,
            live_view: live_view
          ] do
      live_session_name = Keyword.get(opts, :live_session, :oban_web_ui)
      route_alias = Keyword.get(opts, :as, default_alias)

      live_session_opts =
        opts
        |> Keyword.take([:root_layout, :layout, :on_mount])
        |> Keyword.put(:session, %{
          "oban_ui" => %{
            "oban_name" => Keyword.get(opts, :oban, Oban),
            "page_size" => Keyword.get(opts, :page_size, 25)
          }
        })

      scope alias: false do
        live_session live_session_name, live_session_opts do
          live(path, live_view, :index, as: route_alias)
        end
      end
    end
  end
end
